#!/usr/bin/env bash
# Integration test for the postgres-backup image (CI only: needs docker).
#
#   run.sh IMAGE PG_IMAGE_TAG
#
# Starts Postgres (same major as the image) and Silo (the MinIO fork the minio
# template ships) on a private docker network, creates least-privilege writer and
# cleanup users from policies/*.json, then proves:
#   backup        backup.sh (minio) writes dump + manifest; sha256/size/marker match
#   aws-crc64     the aws provider path streams with CRC64NVME and verifies it
#   truncated     a dump cut short (exit 0) is uploaded but gets no manifest
#   bad-password  a failed pg_dumpall gets no manifest
#   policies      writer cannot list/delete; cleaner cannot write
#   gfs-dry       cleanup dry run lists exactly the GFS delete set, deletes nothing
#   gfs-real      cleanup deletes exactly that set (dump + manifest), keeps the rest
#   stale         newest verified backup 48h old: exit 1, REFUSING: STALE, nothing deleted
#   short         3 days of history: exit 0, nothing deleted
# and for BACKUP_PROVIDER=volume (a docker volume mounted at /backup):
#   volume-backup     dump + manifest in the folder, sha256 read back, cleanup in the same run
#   volume-truncated  a dump cut short leaves nothing in the folder
#   volume-gfs        cleanup on the folder deletes exactly the GFS set; a backup run prunes in the same job
#   restore           an empty folder is refused; RESTORE_FROM restores another folder's dump into a
#                     second server whose password differs: data equal, the target keeps its password,
#                     other roles keep theirs
#   restore-nonempty  a target that holds tables is refused
#   restore-corrupt   a dump changed after its manifest was written is refused, target untouched
#   restore-bucket    from the bucket with the writer credentials: by name works, "newest" cannot list
set -uo pipefail

IMAGE="${1:?usage: run.sh IMAGE PG_IMAGE_TAG}"
PG_TAG="${2:?usage: run.sh IMAGE PG_IMAGE_TAG}"
SILO_IMAGE="${SILO_IMAGE:-pgsty/silo:RELEASE.2026-10-18T00-00-00Z}"
MC_IMAGE="${MC_IMAGE:-pgsty/mc:RELEASE.2026-10-26T00-00-00Z}"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
NET="pgbackup-itest-$$"
PG="itest-pg-$$"
PG2="itest-pg2-$$"
PG3="itest-pg3-$$"
VOL="pgbackup-itest-vol-$$"
S3="itest-s3-$$"
BUCKET="itest"
SOURCE="${PG}"
ENDPOINT="http://${S3}:9000"

secret() { openssl rand -hex "$1"; }
PG_PASSWORD="$(secret 16)"
PG2_PASSWORD="$(secret 16)"
APP_PASSWORD="$(secret 16)"
ROOT_USER="itroot$(secret 3)"
ROOT_PASSWORD="$(secret 20)"
WRITER_PASSWORD="$(secret 20)"
CLEANER_PASSWORD="$(secret 20)"
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  for s in "${PG_PASSWORD}" "${PG2_PASSWORD}" "${APP_PASSWORD}" "${ROOT_PASSWORD}" "${WRITER_PASSWORD}" "${CLEANER_PASSWORD}"; do
    echo "::add-mask::${s}"
  done
fi

printf '[default]\ns3 =\n    addressing_style = path\n' > "${WORK}/aws.cfg"

# shellcheck disable=SC2329  # invoked by the EXIT trap
teardown() {
  docker rm -f "${PG}" "${PG2}" "${PG3}" "${S3}" >/dev/null 2>&1
  docker volume rm "${VOL}" >/dev/null 2>&1
  docker network rm "${NET}" >/dev/null 2>&1
  rm -rf "${WORK}"
}
trap teardown EXIT

declare -a RESULTS=()
FAILED=0
pass() { RESULTS+=("| $1 | PASS | $2 |"); echo "PASS $1: $2"; }
fail() { RESULTS+=("| $1 | FAIL | $2 |"); echo "FAIL $1: $2"; FAILED=1; }
section() { echo; echo "=== $1 ==="; }

# --- helpers -----------------------------------------------------------------
# aws CLI from the image as root/writer/cleaner against Silo
aws_as() {
  local user="$1" pw="$2"; shift 2
  docker run --rm --network "${NET}" \
    -e AWS_ACCESS_KEY_ID="${user}" -e AWS_SECRET_ACCESS_KEY="${pw}" -e AWS_DEFAULT_REGION=us-east-1 \
    -e AWS_CONFIG_FILE=/work/aws.cfg -v "${WORK}:/work" \
    --entrypoint aws "${IMAGE}" --endpoint-url "${ENDPOINT}" "$@"
}
aws_root() { aws_as "${ROOT_USER}" "${ROOT_PASSWORD}" "$@"; }

mc() {
  docker run --rm --network "${NET}" \
    -e "MC_HOST_it=http://${ROOT_USER}:${ROOT_PASSWORD}@${S3}:9000" \
    -v "${WORK}:/work:ro" "${MC_IMAGE}" "$@"
}

# "key etag" lines under a prefix, sorted
listing() {
  aws_root s3api list-objects-v2 --bucket "${BUCKET}" --prefix "$1/" \
    --query 'Contents[].[Key,ETag]' --output text | grep -v '^None$' | sort
}
keys() { listing "$1" | awk '{print $1}'; }

backup_run() {  # backup_run PREFIX [extra docker args...]; output in $WORK/out
  local prefix="$1"; shift
  docker run --rm --network "${NET}" \
    -e PG_HOST="${PG}" -e PG_PORT=5432 -e PG_USER=postgres -e PG_PASSWORD="${PG_PASSWORD}" \
    -e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX="${prefix}" \
    -e MINIO_ENDPOINT="${ENDPOINT}" -e MINIO_ACCESS_KEY=pg-backup-writer -e MINIO_SECRET_KEY="${WRITER_PASSWORD}" \
    "$@" "${IMAGE}" > "${WORK}/out" 2>&1
}

cleanup_run() {  # cleanup_run PREFIX DRY_RUN; output in $WORK/out
  docker run --rm --network "${NET}" \
    -e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX="$1" -e BACKUP_SOURCE="${SOURCE}" \
    -e MINIO_ENDPOINT="${ENDPOINT}" -e MINIO_ACCESS_KEY=pg-backup-cleanup -e MINIO_SECRET_KEY="${CLEANER_PASSWORD}" \
    -e RETENTION_KEEP_DAILY=7 -e RETENTION_KEEP_WEEKLY=4 -e RETENTION_MAX_AGE_HOURS=36 -e RETENTION_DRY_RUN="$2" \
    --entrypoint /usr/local/bin/backup-cleanup "${IMAGE}" > "${WORK}/out" 2>&1
}

seed() {  # seed PREFIX SCENARIO > lines
  docker run --rm --network "${NET}" \
    -e AWS_ACCESS_KEY_ID="${ROOT_USER}" -e AWS_SECRET_ACCESS_KEY="${ROOT_PASSWORD}" -e AWS_DEFAULT_REGION=us-east-1 \
    -e AWS_ENDPOINT_URL="${ENDPOINT}" -e AWS_CONFIG_FILE=/work/aws.cfg -v "${WORK}:/work" -v "${HERE}:/it:ro" \
    --entrypoint python3 "${IMAGE}" /it/seed.py --bucket "${BUCKET}" --prefix "$1" --source "${SOURCE}" --scenario "$2"
}

# volume provider: the docker volume stands in for the shared volume set
vol_backup_run() {  # vol_backup_run PREFIX [extra docker args...]; output in $WORK/out
  local prefix="$1"; shift
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e PG_HOST="${PG}" -e PG_PORT=5432 -e PG_USER=postgres -e PG_PASSWORD="${PG_PASSWORD}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX="${prefix}" \
    -e RETENTION_INLINE=true -e RETENTION_DRY_RUN=false -e BACKUP_VOLUME_CAPACITY_GIB=10 \
    "$@" "${IMAGE}" > "${WORK}/out" 2>&1
}

vol_cleanup_run() {  # vol_cleanup_run PREFIX DRY_RUN; output in $WORK/out
  docker run --rm -v "${VOL}:/backup" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX="$1" -e BACKUP_SOURCE="${SOURCE}" \
    -e RETENTION_KEEP_DAILY=7 -e RETENTION_KEEP_WEEKLY=4 -e RETENTION_MAX_AGE_HOURS=36 -e RETENTION_DRY_RUN="$2" \
    --entrypoint /usr/local/bin/backup-cleanup "${IMAGE}" > "${WORK}/out" 2>&1
}

vol_sh() {  # a shell command in the image with the volume and $WORK mounted
  docker run --rm -v "${VOL}:/backup" -v "${WORK}:/work" --entrypoint bash "${IMAGE}" -c "$1"
}
vol_files() { vol_sh "ls -A /backup/$1 2>/dev/null" | sort; }

restore_run() {  # restore_run TARGET_HOST TARGET_PASSWORD [extra docker args...]; output in $WORK/out
  local host="$1" pw="$2"; shift 2
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e PG_HOST="${host}" -e PG_PORT=5432 -e PG_USER=postgres -e PG_PASSWORD="${pw}" \
    "$@" --entrypoint /usr/local/bin/restore "${IMAGE}" > "${WORK}/out" 2>&1
}

# psql over the network (password auth; 127.0.0.1 inside the server container is trust)
net_psql() {  # net_psql HOST USER PASSWORD DB SQL
  docker run --rm --network "${NET}" -e PGPASSWORD="$3" -e PGCONNECT_TIMEOUT=10 --entrypoint psql "${IMAGE}" \
    -h "$1" -U "$2" -d "$4" -Atc "$5" 2>&1
}

wait_pg() {
  for _ in $(seq 1 90); do
    docker exec "$1" psql -h 127.0.0.1 -U postgres -Atc 'select 1' >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

# Independent GFS expectation from a seed listing: GNU date for the UTC day and
# ISO week, newest first. Fills the keep array and $WORK/expect-delete (keys).
declare -A seen_day=() seen_week=() keep=()
gfs_expect() {  # gfs_expect KEY_PREFIX
  local ts d w nd=0 nw=0
  seen_day=(); seen_week=(); keep=()
  while read -r ts; do
    d="$(date -u -d "${ts}" +%F)"; w="$(date -u -d "${ts}" +%G-W%V)"
    if [ -z "${seen_day[$d]:-}" ]; then seen_day[$d]=1; nd=$((nd + 1)); [ "${nd}" -le 7 ] && keep[$ts]=1; fi
    if [ -z "${seen_week[$w]:-}" ]; then seen_week[$w]=1; nw=$((nw + 1)); [ "${nw}" -le 4 ] && keep[$ts]=1; fi
  done < <(awk '$1 == "VERIFIED" {print $2}' "${WORK}/seed" | sort -r)
  : > "${WORK}/expect-delete"
  while read -r ts; do
    [ -n "${keep[$ts]:-}" ] || echo "$1/postgres-${ts//:/-}.sql.gz" >> "${WORK}/expect-delete"
  done < <(awk '$1 == "VERIFIED" {print $2}' "${WORK}/seed")
  sort -o "${WORK}/expect-delete" "${WORK}/expect-delete"
}

# --- environment ---------------------------------------------------------------
section "setup"
docker network create "${NET}" >/dev/null
docker run -d --name "${PG}" --network "${NET}" -e POSTGRES_PASSWORD="${PG_PASSWORD}" "postgres:${PG_TAG}" >/dev/null
docker run -d --name "${S3}" --network "${NET}" \
  -e MINIO_ROOT_USER="${ROOT_USER}" -e MINIO_ROOT_PASSWORD="${ROOT_PASSWORD}" \
  "${SILO_IMAGE}" server /data >/dev/null

# TCP readiness only: the image's init server listens on the unix socket only
for _ in $(seq 1 90); do
  docker exec "${PG}" psql -h 127.0.0.1 -U postgres -Atc 'select 1' >/dev/null 2>&1 && break
  sleep 1
done
docker exec "${PG}" psql -h 127.0.0.1 -U postgres -Atc 'select version()' || { echo "postgres not ready"; docker logs "${PG}" | tail -30; exit 1; }
for _ in $(seq 1 60); do
  docker run --rm --network "${NET}" --entrypoint curl "${IMAGE}" -sf "${ENDPOINT}/minio/health/live" >/dev/null 2>&1 && break
  sleep 1
done

# ~40 MB of SQL (~20 MB gzip): forces a multipart upload
docker exec "${PG}" psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -qc 'CREATE DATABASE app'
docker exec "${PG}" psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -qc \
  "CREATE ROLE appuser LOGIN PASSWORD '${APP_PASSWORD}'"
docker exec "${PG}" psql -h 127.0.0.1 -U postgres -d app -v ON_ERROR_STOP=1 -qc \
  "CREATE TABLE big AS SELECT i, md5(i::text || random()::text) AS a, md5(random()::text) AS b,
          md5(random()::text) AS c FROM generate_series(1, 400000) AS i"

aws_root s3 mb "s3://${BUCKET}" || { echo "cannot create bucket"; docker logs "${S3}" | tail -30; exit 1; }
for p in writer cleanup; do
  sed -e "s/BUCKET_NAME/${BUCKET}/g" -e "s#PREFIX#pg#g" "${HERE}/policies/${p}.json" > "${WORK}/${p}.json"
done
# The commands the template README gives (mc admin, root alias)
if ! { mc admin policy create it postgres-backup-writer /work/writer.json \
  && mc admin user add it pg-backup-writer "${WRITER_PASSWORD}" \
  && mc admin policy attach it postgres-backup-writer --user pg-backup-writer \
  && mc admin policy create it postgres-backup-cleanup /work/cleanup.json \
  && mc admin user add it pg-backup-cleanup "${CLEANER_PASSWORD}" \
  && mc admin policy attach it postgres-backup-cleanup --user pg-backup-cleanup; }; then
  echo "mc admin setup failed"; exit 1
fi

# --- backup ----------------------------------------------------------------------
section "backup (minio, writer credentials)"
if backup_run pg/backup; then
  cat "${WORK}/out"
  mapfile -t ks < <(keys pg/backup)
  dump="$(printf '%s\n' "${ks[@]}" | grep '\.sql\.gz$')"
  man="$(printf '%s\n' "${ks[@]}" | grep '\.manifest\.json$')"
  if [ "${#ks[@]}" -ne 2 ] || [ -z "${dump}" ] || [ "${man}" != "${dump}.manifest.json" ]; then
    fail backup "expected one dump + its manifest, got: ${ks[*]}"
  else
    aws_root s3 cp "s3://${BUCKET}/${dump}" /work/dump.sql.gz --only-show-errors
    aws_root s3 cp "s3://${BUCKET}/${man}" /work/manifest.json --only-show-errors
    echo "manifest:"; cat "${WORK}/manifest.json"; echo
    etag="$(listing pg/backup | grep '\.sql\.gz ' | awk '{print $2}')"
    got_sha="$(sha256sum "${WORK}/dump.sql.gz" | awk '{print $1}')"
    got_size="$(stat -c %s "${WORK}/dump.sql.gz")"
    tail_ok="$(gunzip -c "${WORK}/dump.sql.gz" | tail -c 300 | grep -c 'PostgreSQL database cluster dump complete')"
    has_app="$(gunzip -c "${WORK}/dump.sql.gz" | grep -c '^CREATE DATABASE app ')"
    if jq -e --arg sha "${got_sha}" --argjson size "${got_size}" --arg src "${SOURCE}" \
         --arg dump "${dump##*/}" '
          .manifestVersion == 1 and .complete == true and .sha256 == $sha and .size == $size
          and .stored.size == $size and .source == $src and .dump == $dump
          and .checks.gzipTest == "ok" and .checks.endMarker == true and .checks.pgDumpallExit == 0
          and (.timestamp | test("^[0-9-]{10}T[0-9:]{8}Z$"))
          and ($dump == ("postgres-" + (.timestamp | gsub(":"; "-")) + ".sql.gz"))' \
         "${WORK}/manifest.json" >/dev/null \
       && [ "${tail_ok}" -ge 1 ] && [ "${has_app}" -ge 1 ]; then
      pass backup "dump ${got_size} B (ETag ${etag}), manifest sha256/size/source/timestamp match, end marker present"
    else
      fail backup "manifest/dump mismatch (sha ${got_sha}, size ${got_size}, marker ${tail_ok}, app ${has_app})"
    fi
  fi
else
  cat "${WORK}/out"; fail backup "backup.sh exited non-zero"
fi

# --- aws provider path: CRC64NVME, streamed multipart ----------------------------
section "aws provider path (CRC64NVME) against Silo"
if docker run --rm --network "${NET}" \
     -e PG_HOST="${PG}" -e PG_PORT=5432 -e PG_USER=postgres -e PG_PASSWORD="${PG_PASSWORD}" \
     -e BACKUP_PROVIDER=aws -e AWS_REGION=us-east-1 -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=pg/aws \
     -e AWS_ENDPOINT_URL="${ENDPOINT}" -e AWS_CONFIG_FILE=/work/aws.cfg -v "${WORK}:/work" \
     -e AWS_ACCESS_KEY_ID=pg-backup-writer -e AWS_SECRET_ACCESS_KEY="${WRITER_PASSWORD}" \
     "${IMAGE}" > "${WORK}/out" 2>&1; then
  cat "${WORK}/out"
  dump="$(keys pg/aws | grep '\.sql\.gz$')"
  aws_root s3 cp "s3://${BUCKET}/${dump}" /work/aws.sql.gz --only-show-errors
  aws_root s3 cp "s3://${BUCKET}/${dump}.manifest.json" /work/aws-manifest.json --only-show-errors
  aws_root s3api head-object --bucket "${BUCKET}" --key "${dump}" --checksum-mode ENABLED > "${WORK}/head.json"
  echo "head-object:"; jq '{ContentLength, ETag, ChecksumCRC64NVME, ChecksumType}' "${WORK}/head.json"
  # independent CRC64NVME over the downloaded bytes
  crc="$(docker run --rm -v "${WORK}:/work" --entrypoint python3 "${IMAGE}" -c '
import base64
from awscrt import checksums
c = 0
with open("/work/aws.sql.gz", "rb") as f:
    for b in iter(lambda: f.read(1 << 20), b""):
        c = checksums.crc64nvme(b, c)
print(base64.b64encode(c.to_bytes(8, "big")).decode())')"
  if jq -e --arg crc "${crc}" '.stored.checksumAlgorithm == "CRC64NVME" and .stored.checksum == $crc' \
       "${WORK}/aws-manifest.json" >/dev/null \
     && jq -e --arg crc "${crc}" '.ChecksumCRC64NVME == $crc' "${WORK}/head.json" >/dev/null; then
    pass aws-crc64 "streamed upload ETag $(jq -r .ETag "${WORK}/head.json"), ChecksumType $(jq -r .ChecksumType "${WORK}/head.json"), CRC64NVME ${crc} == recomputed"
  else
    fail aws-crc64 "CRC64NVME mismatch (recomputed ${crc})"
  fi
else
  cat "${WORK}/out"; fail aws-crc64 "backup.sh (aws provider) exited non-zero"
fi

# --- truncated stream ----------------------------------------------------------------
section "truncated dump (pg_dumpall stub exits 0 after 2 MB)"
if backup_run pg/trunc -v "${HERE}/fake-pg_dumpall:/usr/local/bin/pg_dumpall:ro"; then
  cat "${WORK}/out"; fail truncated "backup.sh exited 0 on a truncated dump"
else
  cat "${WORK}/out"
  n_dump="$(keys pg/trunc | grep -c '\.sql\.gz$')"
  n_man="$(keys pg/trunc | grep -c '\.manifest\.json$')"
  if [ "${n_man}" -eq 0 ] && [ "${n_dump}" -eq 1 ] && grep -q 'VERIFY FAILED: end-marker' "${WORK}/out" \
     && ! grep -q 'VERIFY FAILED: pg_dumpall' "${WORK}/out"; then
    pass truncated "exit non-zero, 'VERIFY FAILED: end-marker', truncated object uploaded, no manifest"
  else
    fail truncated "dumps=${n_dump} manifests=${n_man}"
  fi
fi

section "failed pg_dumpall (wrong password)"
if backup_run pg/badpw -e PG_PASSWORD=wrong-password; then
  cat "${WORK}/out"; fail bad-password "backup.sh exited 0"
else
  cat "${WORK}/out"
  n_man="$(keys pg/badpw | grep -c '\.manifest\.json$')"
  if [ "${n_man}" -eq 0 ] && grep -q 'VERIFY FAILED: pg_dumpall' "${WORK}/out"; then
    pass bad-password "exit non-zero, 'VERIFY FAILED: pg_dumpall', no manifest"
  else
    fail bad-password "manifests=${n_man}"
  fi
fi

# --- least privilege -------------------------------------------------------------------
section "policies"
probe() {  # probe LABEL EXPECT(ok|denied) CMD...
  local label="$1" want="$2"; shift 2
  if "$@" > "${WORK}/probe" 2>&1; then got=ok; else got=denied; fi
  if [ "${got}" = denied ] && ! grep -q 'AccessDenied' "${WORK}/probe"; then got="error: $(tail -1 "${WORK}/probe")"; fi
  echo "  ${label}: ${got} (want ${want})"
  [ "${got}" = "${want}" ]
}
echo probe > "${WORK}/probe.txt"
pol_ok=1
probe "writer put"          ok     aws_as pg-backup-writer "${WRITER_PASSWORD}" s3api put-object --bucket "${BUCKET}" --key pg/probe/w.txt --body /work/probe.txt || pol_ok=0
probe "writer delete"       denied aws_as pg-backup-writer "${WRITER_PASSWORD}" s3api delete-object --bucket "${BUCKET}" --key pg/probe/w.txt || pol_ok=0
probe "writer list"         denied aws_as pg-backup-writer "${WRITER_PASSWORD}" s3api list-objects-v2 --bucket "${BUCKET}" --prefix pg/ || pol_ok=0
probe "cleaner put"         denied aws_as pg-backup-cleanup "${CLEANER_PASSWORD}" s3api put-object --bucket "${BUCKET}" --key pg/probe/c.txt --body /work/probe.txt || pol_ok=0
probe "cleaner list prefix" ok     aws_as pg-backup-cleanup "${CLEANER_PASSWORD}" s3api list-objects-v2 --bucket "${BUCKET}" --prefix pg/ || pol_ok=0
probe "cleaner list other"  denied aws_as pg-backup-cleanup "${CLEANER_PASSWORD}" s3api list-objects-v2 --bucket "${BUCKET}" --prefix other/ || pol_ok=0
probe "cleaner delete"      ok     aws_as pg-backup-cleanup "${CLEANER_PASSWORD}" s3api delete-object --bucket "${BUCKET}" --key pg/probe/w.txt || pol_ok=0
if [ "${pol_ok}" -eq 1 ]; then pass policies "writer: put ok, delete+list denied; cleaner: put denied, list prefix ok, list other denied, delete ok"
else fail policies "a probe gave the wrong answer"; fi

# --- retention: GFS ----------------------------------------------------------------------
section "retention GFS: seed"
seed pg/gfs gfs > "${WORK}/seed" || { fail gfs-dry "seeding failed"; cat "${WORK}/seed"; }
cat "${WORK}/seed"

gfs_expect pg/gfs
orphan_old="$(awk '$1 == "ORPHAN_OLD" {print $2}' "${WORK}/seed")"
echo "expected keep: ${#keep[@]}, expected delete: $(wc -l < "${WORK}/expect-delete"), orphan: ${orphan_old}"

section "retention GFS: dry run"
listing pg/gfs > "${WORK}/before"
if cleanup_run pg/gfs true; then
  cat "${WORK}/out"
  grep '^WOULD DELETE pg/' "${WORK}/out" | awk '{print $3}' | sort > "${WORK}/would"
  listing pg/gfs > "${WORK}/after"
  if diff -u "${WORK}/expect-delete" "${WORK}/would" \
     && grep -qx "WOULD DELETE ORPHAN MANIFEST ${orphan_old}" "${WORK}/out" \
     && diff -q "${WORK}/before" "${WORK}/after" >/dev/null \
     && grep -q "^RESULT dryRun=true keep=${#keep[@]} delete=$(wc -l < "${WORK}/expect-delete") orphanManifests=1 unverified=4$" "${WORK}/out"; then
    pass gfs-dry "WOULD DELETE == independent GFS set ($(wc -l < "${WORK}/would") dumps + 1 orphan), bucket unchanged ($(wc -l < "${WORK}/before") objects)"
  else
    fail gfs-dry "dry-run set differs or bucket changed"
  fi
else
  cat "${WORK}/out"; fail gfs-dry "backup-cleanup exited non-zero"
fi

section "retention GFS: real run (cleanup credentials)"
if cleanup_run pg/gfs false; then
  cat "${WORK}/out"
  awk '{print $1}' "${WORK}/before" > "${WORK}/before-keys"
  { cat "${WORK}/expect-delete"; sed 's/$/.manifest.json/' "${WORK}/expect-delete"; echo "${orphan_old}"; } | sort > "${WORK}/gone"
  comm -23 "${WORK}/before-keys" "${WORK}/gone" > "${WORK}/expect-after"
  keys pg/gfs > "${WORK}/after-keys"
  if diff -u "${WORK}/expect-after" "${WORK}/after-keys" \
     && grep -q "^RESULT dryRun=false kept=${#keep[@]} deleted=$(wc -l < "${WORK}/expect-delete") orphanManifests=1 unverified=4$" "${WORK}/out"; then
    # every unverified dump and the young orphan are still there
    miss=0
    while read -r k; do
      grep -qx "${k}" "${WORK}/after-keys" || { echo "missing ${k}"; miss=1; }
    done < <(awk '$1 == "UNVERIFIED" || $1 == "ORPHAN_YOUNG" {print $2}' "${WORK}/seed")
    cleanup_run pg/gfs false; rc2=$?
    keys pg/gfs > "${WORK}/after2-keys"
    if [ "${miss}" -eq 0 ] && [ "${rc2}" -eq 0 ] && diff -q "${WORK}/after-keys" "${WORK}/after2-keys" >/dev/null; then
      pass gfs-real "remaining objects == expected exactly ($(wc -l < "${WORK}/after-keys")); unverified + young orphan kept; second run deletes nothing"
    else
      cat "${WORK}/out"; fail gfs-real "unverified missing or second run changed the bucket (rc ${rc2})"
    fi
  else
    fail gfs-real "remaining set differs"
  fi
else
  cat "${WORK}/out"; fail gfs-real "backup-cleanup exited non-zero"
fi

# --- retention: guards ---------------------------------------------------------------------
section "retention: stale history (newest 48h old), real run"
seed pg/stale stale > /dev/null
listing pg/stale > "${WORK}/before"
cleanup_run pg/stale false; rc=$?
cat "${WORK}/out"
listing pg/stale > "${WORK}/after"
if [ "${rc}" -eq 1 ] && grep -q '^REFUSING: STALE' "${WORK}/out" && diff -q "${WORK}/before" "${WORK}/after" >/dev/null; then
  pass stale "exit 1, REFUSING: STALE, $(wc -l < "${WORK}/after") objects unchanged"
else
  fail stale "rc ${rc} or bucket changed"
fi

section "retention: short history (3 days), real run"
seed pg/short short > /dev/null
listing pg/short > "${WORK}/before"
cleanup_run pg/short false; rc=$?
cat "${WORK}/out"
listing pg/short > "${WORK}/after"
if [ "${rc}" -eq 0 ] && grep -q 'history shorter than policy, nothing to delete' "${WORK}/out" \
   && diff -q "${WORK}/before" "${WORK}/after" >/dev/null; then
  pass short "exit 0, 'history shorter than policy', $(wc -l < "${WORK}/after") objects unchanged"
else
  fail short "rc ${rc} or bucket changed"
fi

# --- volume provider -------------------------------------------------------------------------
section "volume: backup with cleanup in the same run"
docker volume create "${VOL}" >/dev/null
if vol_backup_run main; then
  cat "${WORK}/out"
  mapfile -t fs < <(vol_files main)
  vdump="$(printf '%s\n' "${fs[@]}" | grep '\.sql\.gz$')"
  if [ "${#fs[@]}" -ne 2 ] || [ -z "${vdump}" ] || [ "${fs[1]}" != "${vdump}.manifest.json" ]; then
    fail volume-backup "expected one dump + its manifest and nothing else, got: ${fs[*]}"
  else
    vol_sh "cp /backup/main/${vdump}.manifest.json /work/vol-manifest.json"
    got_sha="$(vol_sh "sha256sum /backup/main/${vdump}" | awk '{print $1}')"
    got_size="$(vol_sh "stat -c %s /backup/main/${vdump}")"
    if jq -e --arg sha "${got_sha}" --argjson size "${got_size}" --arg src "${SOURCE}" --arg dump "${vdump}" '
          .manifestVersion == 1 and .complete == true and .provider == "volume" and .sha256 == $sha
          and .size == $size and .stored.size == $size and .stored.checksumAlgorithm == "SHA256"
          and .stored.checksum == $sha and .source == $src and .dump == $dump
          and .checks.endMarker == true and .checks.pgDumpallExit == 0' "${WORK}/vol-manifest.json" >/dev/null \
       && grep -q 'history shorter than policy, nothing to delete' "${WORK}/out" \
       && grep -q '^Volume usage: [0-9]* MiB of [0-9]* GiB' "${WORK}/out"; then
      pass volume-backup "dump ${got_size} B + manifest only, manifest sha256 == file sha256, cleanup ran in the same job, usage line printed"
    else
      cat "${WORK}/vol-manifest.json"; fail volume-backup "manifest/file mismatch or cleanup/usage line missing (sha ${got_sha}, size ${got_size})"
    fi
  fi
else
  cat "${WORK}/out"; fail volume-backup "backup.sh exited non-zero"
fi

section "volume: truncated dump"
if vol_backup_run trunc -v "${HERE}/fake-pg_dumpall:/usr/local/bin/pg_dumpall:ro"; then
  cat "${WORK}/out"; fail volume-truncated "backup.sh exited 0 on a truncated dump"
else
  cat "${WORK}/out"
  left="$(vol_files trunc | wc -l)"
  if [ "${left}" -eq 0 ] && grep -q 'VERIFY FAILED: end-marker' "${WORK}/out"; then
    pass volume-truncated "exit non-zero, 'VERIFY FAILED: end-marker', nothing left in the folder"
  else
    fail volume-truncated "files left in the folder: ${left}"
  fi
fi

section "volume: retention GFS"
docker run --rm -v "${VOL}:/backup" -v "${HERE}:/it:ro" --entrypoint python3 "${IMAGE}" \
  /it/seed.py --dir /backup --prefix gfs --source "${SOURCE}" --scenario gfs > "${WORK}/seed" \
  || { fail volume-gfs "seeding failed"; cat "${WORK}/seed"; }
gfs_expect gfs
orphan_old="$(awk '$1 == "ORPHAN_OLD" {print $2}' "${WORK}/seed")"
vol_files gfs > "${WORK}/before-keys"
vol_cleanup_run gfs true; rc_dry=$?
grep '^WOULD DELETE gfs/' "${WORK}/out" | awk '{print $3}' | sort > "${WORK}/would"
vol_files gfs > "${WORK}/after-dry"
vol_cleanup_run gfs false; rc_real=$?
cat "${WORK}/out"
{ sed 's#^gfs/##' "${WORK}/expect-delete"; sed -e 's#^gfs/##' -e 's/$/.manifest.json/' "${WORK}/expect-delete"; echo "${orphan_old#gfs/}"; } | sort > "${WORK}/gone"
comm -23 "${WORK}/before-keys" "${WORK}/gone" > "${WORK}/expect-after"
vol_files gfs > "${WORK}/after-keys"
if [ "${rc_dry}" -eq 0 ] && [ "${rc_real}" -eq 0 ] && [ -s "${WORK}/expect-delete" ] \
   && diff -u "${WORK}/expect-delete" "${WORK}/would" \
   && diff -q "${WORK}/before-keys" "${WORK}/after-dry" >/dev/null \
   && diff -u "${WORK}/expect-after" "${WORK}/after-keys" \
   && grep -q "^RESULT dryRun=false kept=${#keep[@]} deleted=$(wc -l < "${WORK}/expect-delete") orphanManifests=1 unverified=4$" "${WORK}/out"; then
  # a backup run into the same folder prunes in the same job and keeps its own dump
  if vol_backup_run gfs && grep -q '^RESULT dryRun=false ' "${WORK}/out"; then
    newest="$(sed -n 's#^Stored at /backup/gfs/##p' "${WORK}/out")"
    if [ -n "${newest}" ] && grep -q "^KEEP gfs/${newest} " "${WORK}/out"; then
      pass volume-gfs "dry run == independent GFS set ($(wc -l < "${WORK}/would") dumps), folder unchanged; real run leaves exactly the expected $(wc -l < "${WORK}/after-keys") files; a backup run pruned in the same job and kept ${newest}"
    else
      cat "${WORK}/out"; fail volume-gfs "the new dump is not in the keep set"
    fi
  else
    cat "${WORK}/out"; fail volume-gfs "backup with inline cleanup failed"
  fi
else
  fail volume-gfs "dry ${rc_dry} / real ${rc_real}: delete set or remaining files differ"
fi

# --- restore -----------------------------------------------------------------------------------
section "restore: targets"
docker run -d --name "${PG2}" --network "${NET}" -e POSTGRES_PASSWORD="${PG2_PASSWORD}" "postgres:${PG_TAG}" >/dev/null
docker run -d --name "${PG3}" --network "${NET}" -e POSTGRES_PASSWORD="${PG2_PASSWORD}" "postgres:${PG_TAG}" >/dev/null
if ! { wait_pg "${PG2}" && wait_pg "${PG3}"; }; then echo "restore targets not ready"; exit 1; fi
src_rows="$(docker exec "${PG}" psql -h 127.0.0.1 -U postgres -d app -Atc 'select count(*), md5(string_agg(a, chr(44) order by i)) from big')"
echo "source rows|md5: ${src_rows}"

section "restore: volume, another folder's dump, target with a different password"
restore_run "${PG2}" "${PG2_PASSWORD}" -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=newrel; rc_empty=$?
cat "${WORK}/out"
empty_ok=0
if [ "${rc_empty}" -eq 1 ] && grep -q '^RESTORE FAILED: no verified backup in /backup/newrel' "${WORK}/out" \
   && grep -q 'Other folders on the volume: .*main' "${WORK}/out"; then empty_ok=1; fi
if restore_run "${PG2}" "${PG2_PASSWORD}" -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=newrel -e RESTORE_FROM=main; then
  cat "${WORK}/out"
  dst_rows="$(net_psql "${PG2}" postgres "${PG2_PASSWORD}" app 'select count(*), md5(string_agg(a, chr(44) order by i)) from big')"
  old_pw="$(net_psql "${PG2}" postgres "${PG_PASSWORD}" postgres 'select 1')"
  app_pw="$(net_psql "${PG2}" appuser "${APP_PASSWORD}" app 'select current_user')"
  echo "target rows|md5: ${dst_rows}; source password on target: ${old_pw##*FATAL:}; appuser: ${app_pw}"
  if [ "${empty_ok}" -eq 1 ] && [ "${dst_rows}" = "${src_rows}" ] && [ "${app_pw}" = "appuser" ] \
     && echo "${old_pw}" | grep -q 'password authentication failed' \
     && grep -q '^RESTORE COMPLETE dump=postgres-.*databases=.*app' "${WORK}/out"; then
    pass restore "empty folder refused with a pointer to 'main'; RESTORE_FROM=main: ${dst_rows%%|*} rows, md5 equal to the source; target keeps its own password (source password refused); appuser logs in with its restored password"
  else
    fail restore "empty_ok=${empty_ok} rows '${dst_rows}' vs '${src_rows}', appuser '${app_pw}'"
  fi
else
  cat "${WORK}/out"; fail restore "restore exited non-zero"
fi

section "restore: target that already holds tables"
restore_run "${PG2}" "${PG2_PASSWORD}" -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=main; rc=$?
cat "${WORK}/out"
again="$(net_psql "${PG2}" postgres "${PG2_PASSWORD}" app 'select count(*) from big')"
if [ "${rc}" -eq 1 ] && grep -q '^RESTORE FAILED: the target already holds tables in app' "${WORK}/out" \
   && [ "${again}" = "${src_rows%%|*}" ]; then
  pass restore-nonempty "exit 1, 'the target already holds tables in app', row count unchanged (${again})"
else
  fail restore-nonempty "rc ${rc}, rows ${again}"
fi

section "restore: dump changed after its manifest was written"
vol_sh "mkdir -p /backup/bad && cp /backup/main/* /backup/bad/ && f=/backup/bad/${vdump} \
  && printf 'X' | dd of=\"\$f\" bs=1 seek=\$(( \$(stat -c %s \"\$f\") / 2 )) conv=notrunc status=none"
restore_run "${PG3}" "${PG2_PASSWORD}" -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=bad; rc=$?
cat "${WORK}/out"
has_app="$(net_psql "${PG3}" postgres "${PG2_PASSWORD}" postgres "select count(*) from pg_database where datname = 'app'")"
if [ "${rc}" -eq 1 ] && grep -Eq '^RESTORE FAILED: (sha256 of .* differs|.* is not a complete gzip stream)' "${WORK}/out" \
   && [ "${has_app}" = "0" ]; then
  pass restore-corrupt "exit 1, '$(grep '^RESTORE FAILED' "${WORK}/out" | cut -c1-70)...', target untouched"
else
  fail restore-corrupt "rc ${rc}, app database on target: ${has_app}"
fi

section "restore: from the bucket with the writer credentials"
bdump="$(keys pg/backup | grep '\.sql\.gz$')"
minio_args=(-e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=pg/backup
  -e MINIO_ENDPOINT="${ENDPOINT}" -e MINIO_ACCESS_KEY=pg-backup-writer -e MINIO_SECRET_KEY="${WRITER_PASSWORD}")
restore_run "${PG3}" "${PG2_PASSWORD}" "${minio_args[@]}"; rc_list=$?
cat "${WORK}/out"
list_ok=0
if [ "${rc_list}" -eq 1 ] && grep -q '^RESTORE FAILED: cannot list .* Name the dump with RESTORE_DUMP' "${WORK}/out"; then list_ok=1; fi
if restore_run "${PG3}" "${PG2_PASSWORD}" "${minio_args[@]}" -e RESTORE_DUMP="${bdump##*/}"; then
  cat "${WORK}/out"
  dst_rows="$(net_psql "${PG3}" postgres "${PG2_PASSWORD}" app 'select count(*), md5(string_agg(a, chr(44) order by i)) from big')"
  if [ "${list_ok}" -eq 1 ] && [ "${dst_rows}" = "${src_rows}" ]; then
    pass restore-bucket "without RESTORE_DUMP: refused (the writer cannot list); RESTORE_DUMP=${bdump##*/}: ${dst_rows%%|*} rows, md5 equal to the source"
  else
    fail restore-bucket "list_ok=${list_ok}, rows '${dst_rows}' vs '${src_rows}'"
  fi
else
  cat "${WORK}/out"; fail restore-bucket "restore exited non-zero"
fi

# --- summary --------------------------------------------------------------------------------
{
  echo "### postgres-backup integration (postgres:${PG_TAG})"
  echo
  echo "| Check | Result | Evidence |"
  echo "|---|---|---|"
  printf '%s\n' "${RESULTS[@]}"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
exit "${FAILED}"
