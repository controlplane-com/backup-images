#!/usr/bin/env bash
# Verified Postgres backup:
#   pg_dumpall | gzip -c | backup-verify | upload   (one pass, nothing on local disk)
# then backup-finalize reads the stored object's metadata, compares it with the
# stream's digests and writes <dump>.manifest.json. A dump without a manifest is
# not a backup: every failure exits non-zero and writes no manifest.
#
# BACKUP_PROVIDER=volume writes to the folder BACKUP_DIR/BACKUP_PREFIX instead of a
# bucket: the dump is written as .<name>.partial and renamed once the stream
# passed, backup-finalize reads the file back, and a failed dump is removed.
# RETENTION_INLINE=true runs backup-cleanup after a verified backup (the volume
# shape: one job, one mount).
set -euo pipefail

export HOME="${HOME:-/tmp}"

echo "Starting Postgres backup job"

# Validate required Postgres variables
: "${PG_HOST:?Missing PG_HOST}"
: "${PG_PORT:?Missing PG_PORT}"
: "${PG_USER:=root}"
: "${PG_PASSWORD:?Missing PG_PASSWORD}"

# Validate backup variables
: "${BACKUP_PROVIDER:?Missing BACKUP_PROVIDER (aws|gcp|minio|volume)}"
: "${BACKUP_PREFIX:?Missing BACKUP_PREFIX}"

# Normalize provider
BACKUP_PROVIDER="$(echo "${BACKUP_PROVIDER}" | tr '[:upper:]' '[:lower:]')"
export BACKUP_PROVIDER

if [ "${BACKUP_PROVIDER}" != "volume" ]; then
  : "${BACKUP_BUCKET:?Missing BACKUP_BUCKET}"
fi

# Sanitize BACKUP_PREFIX (remove trailing slash)
BACKUP_PREFIX="${BACKUP_PREFIX%/}"

# One clock read: the filename stamp and the manifest timestamp are the same instant
STARTED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
FILENAME="postgres-${STARTED_AT//:/-}.sql.gz"
KEY="${BACKUP_PREFIX}/${FILENAME}"

WORKDIR="$(mktemp -d)"
DIGEST="${WORKDIR}/digest.json"
PARTIAL=""
cleanup() {
  unset PGPASSWORD
  rm -rf "${WORKDIR}"
  # volume: a dump that did not finish is not left on the volume
  if [ -n "${PARTIAL}" ]; then rm -f "${PARTIAL}"; fi
}
trap cleanup EXIT

case "${BACKUP_PROVIDER}" in
  aws)
    : "${AWS_REGION:?Missing AWS_REGION}"
    export AWS_REGION
    upload() {
      # CRC64NVME is a full-object checksum even for multipart uploads, so the
      # stored value is comparable with the one computed over the stream
      aws s3 cp - "s3://${BACKUP_BUCKET}/${KEY}" --checksum-algorithm CRC64NVME
    }
    ;;
  gcp)
    upload() {
      gsutil cp - "gs://${BACKUP_BUCKET}/${KEY}"
    }
    ;;
  minio)
    : "${MINIO_ENDPOINT:?Missing MINIO_ENDPOINT}"
    : "${MINIO_ACCESS_KEY:?Missing MINIO_ACCESS_KEY}"
    : "${MINIO_SECRET_KEY:?Missing MINIO_SECRET_KEY}"

    # MinIO buckets generally aren't reachable via virtual-hosted-style DNS, so force path-style addressing.
    aws configure set default.s3.addressing_style path

    export AWS_DEFAULT_REGION="us-east-1"
    export AWS_ACCESS_KEY_ID="${MINIO_ACCESS_KEY}"
    export AWS_SECRET_ACCESS_KEY="${MINIO_SECRET_KEY}"
    upload() {
      # CLI-default checksum: --endpoint-url may be any S3-compatible store
      aws s3 cp - "s3://${BACKUP_BUCKET}/${KEY}" --endpoint-url "${MINIO_ENDPOINT}"
    }
    ;;
  volume)
    : "${BACKUP_DIR:?Missing BACKUP_DIR}"
    if [ ! -d "${BACKUP_DIR}" ]; then
      echo "BACKUP_DIR ${BACKUP_DIR} is not a directory (is the volume mounted?)" >&2
      exit 1
    fi
    BACKUP_DIR="${BACKUP_DIR%/}"
    export BACKUP_DIR
    BACKUP_PREFIX="${BACKUP_PREFIX#/}"
    KEY="${BACKUP_PREFIX}/${FILENAME}"
    DEST_DIR="${BACKUP_DIR}/${BACKUP_PREFIX}"
    mkdir -p "${DEST_DIR}"
    # One job writes this folder: any partial file is from a run that died
    find "${DEST_DIR}" -maxdepth 1 -type f -name '.*.partial' -delete
    PARTIAL="${DEST_DIR}/.${FILENAME}.partial"
    upload() {
      cat > "${PARTIAL}"
    }
    ;;
  *)
    echo "Unsupported BACKUP_PROVIDER: ${BACKUP_PROVIDER}" >&2
    exit 1
    ;;
esac

export PGPASSWORD="${PG_PASSWORD}"

echo "Running pg_dumpall against ${PG_HOST}:${PG_PORT}" >&2
if [ "${BACKUP_PROVIDER}" = "volume" ]; then
  LOCATION="${BACKUP_DIR}/${KEY}"
  echo "Writing to ${LOCATION}"
else
  LOCATION="${BACKUP_PROVIDER}://${BACKUP_BUCKET}/${KEY}"
  echo "Uploading to ${LOCATION}"
fi

set +e
pg_dumpall \
  --host="${PG_HOST}" \
  --port="${PG_PORT}" \
  --username="${PG_USER}" \
| gzip -c \
| backup-verify --out "${DIGEST}" \
| upload
rc=("${PIPESTATUS[@]}")
set -e

unset PGPASSWORD

failed=0
[ "${rc[0]}" -eq 0 ] || { echo "VERIFY FAILED: pg_dumpall: exited ${rc[0]}" >&2; failed=1; }
[ "${rc[1]}" -eq 0 ] || { echo "VERIFY FAILED: gzip: exited ${rc[1]}" >&2; failed=1; }
[ "${rc[2]}" -eq 0 ] || { echo "VERIFY FAILED: stream: backup-verify exited ${rc[2]}" >&2; failed=1; }
[ "${rc[3]}" -eq 0 ] || { echo "VERIFY FAILED: upload: exited ${rc[3]}" >&2; failed=1; }
if [ "${failed}" -ne 0 ]; then
  echo "Backup FAILED: no manifest written; ${KEY} (if present) is not a backup" >&2
  exit 1
fi

if [ "${BACKUP_PROVIDER}" = "volume" ]; then
  sync "${PARTIAL}"
  mv "${PARTIAL}" "${DEST_DIR}/${FILENAME}"
  PARTIAL=""
fi

backup-finalize \
  --digest "${DIGEST}" \
  --key "${KEY}" \
  --timestamp "${STARTED_AT}" \
  --source "${PG_HOST}" \
  --pg-dumpall-exit "${rc[0]}" \
|| { echo "Backup FAILED: no manifest written; ${KEY} is not a backup" >&2; exit 1; }

echo "Backup completed successfully"
echo "Stored at ${LOCATION}"

if [ "${RETENTION_INLINE:-false}" = "true" ]; then
  echo "Running retention cleanup"
  BACKUP_SOURCE="${PG_HOST}" backup-cleanup \
  || { echo "The backup is stored and verified, but retention cleanup FAILED" >&2; exit 1; }
fi

if [ "${BACKUP_PROVIDER}" = "volume" ]; then
  # Report how full the volume is. A mount that enforces the volume set's size reports
  # it; some report a placeholder (1 PiB), and then the size the template passes in
  # (BACKUP_VOLUME_CAPACITY_GIB) is used.
  used_kb="$(du -sk "${BACKUP_DIR}" 2>/dev/null | cut -f1 || true)"
  cap_kb="$(df -Pk "${BACKUP_DIR}" 2>/dev/null | awk 'NR == 2 {print $2}' || true)"
  if ! [ "${cap_kb:-0}" -gt 0 ] 2>/dev/null || [ "${cap_kb}" -ge 1099511627776 ]; then
    cap_kb=0
    if [ "${BACKUP_VOLUME_CAPACITY_GIB:-0}" -gt 0 ] 2>/dev/null; then
      cap_kb=$((BACKUP_VOLUME_CAPACITY_GIB * 1024 * 1024))
    fi
  fi
  if [ -n "${used_kb}" ]; then
    used_mib=$((used_kb / 1024))
    if [ "${cap_kb}" -gt 0 ]; then
      pct=$((used_kb * 100 / cap_kb))
      echo "Volume usage: ${used_mib} MiB of $((cap_kb / 1048576)) GiB (${pct}%)"
      if [ "${pct}" -ge 80 ]; then
        echo "WARNING: the dump volume is ${pct}% full; expand it or keep fewer backups" >&2
      fi
    else
      echo "Volume usage: ${used_mib} MiB"
    fi
  fi
fi
