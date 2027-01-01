#!/usr/bin/env bash
# Integration test of the mongo-backup image against real servers and Silo (S3).
#
#   run.sh IMAGE SERVER_IMAGE
#
# SERVER_IMAGE is the server to back up and restore (mongo:9.0.9, mongo:8.3.18, ...).
# OLDER_IMAGE (environment), when set, is a server of an older release series: a
# restore into it must be refused. NEWER_IMAGE, when set, is a newer series: the
# dump must restore into it.
#
# Proves, with a must-fail control for each: a volume backup and its manifest, with
# a password that a connection string would need escaped; a restore into a second,
# empty server with another root user and password (documents and indexes come back,
# users do not, the target's login is kept); refusals (non-empty target, older
# series, no verified backup, changed dump); RESTORE_ALLOW_NONEMPTY replaces the
# dumped collections; a failed dump leaves no dump and no manifest; inline retention;
# MONGO_URI and MONGO_DB; a replica set reached by MONGO_RS; and one backup and
# restore through MinIO.
set -euo pipefail

IMAGE="${1:?usage: run.sh IMAGE SERVER_IMAGE}"
SERVER_IMAGE="${2:?usage: run.sh IMAGE SERVER_IMAGE}"
OLDER_IMAGE="${OLDER_IMAGE:-}"
NEWER_IMAGE="${NEWER_IMAGE:-}"
# Silo is the MinIO fork the minio template ships
SILO_IMAGE="${SILO_IMAGE:-pgsty/silo:RELEASE.2026-10-18T00-00-00Z}"
MC_IMAGE="${MC_IMAGE:-pgsty/mc:RELEASE.2026-10-26T00-00-00Z}"

ID="mongobackup-itest-$$"
NET="${ID}"
VOL="${ID}-vol"
SRC="${ID}-src"
DST="${ID}-dst"
OLDER="${ID}-older"
NEWER="${ID}-newer"
MINIO="${ID}-minio"
RS="${ID}-rs"
SRC_USER="root"
DST_USER="owner"
HEX="$(openssl rand -hex 6)"
# characters a connection string would need percent-encoded, and YAML would need quoted
SRC_PW="s@r:c/#?%\"'{ ${HEX}"
SRC_PW_URI="s%40r%3Ac%2F%23%3F%25%22%27%7B%20${HEX}"
DST_PW="dst-$(openssl rand -hex 8)"
MINIO_PW="minio-$(openssl rand -hex 8)"
BUCKET="backups"
WORK="$(mktemp -d)"
PASSED=0

cleanup() {
  docker rm -f "${SRC}" "${DST}" "${OLDER}" "${NEWER}" "${MINIO}" "${RS}" > /dev/null 2>&1 || true
  docker volume rm -f "${VOL}" > /dev/null 2>&1 || true
  docker network rm "${NET}" > /dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

fail() { echo "FAIL [$1]: $2" >&2; exit 1; }
pass() { echo "PASS [$1]"; PASSED=$((PASSED + 1)); }

start_server() {  # name image user password
  docker run -d --name "$1" --network "${NET}" \
    -e MONGO_INITDB_ROOT_USERNAME="$3" -e MONGO_INITDB_ROOT_PASSWORD="$4" "$2" > /dev/null
}

js() {  # name user password script; prints the script's output
  docker exec "$1" mongosh --quiet --host 127.0.0.1 -u "$2" -p "$3" --authenticationDatabase admin --eval "$4"
}

wait_server() {  # name user password
  for _ in $(seq 1 90); do
    if js "$1" "$2" "$3" 'db.runCommand({ping: 1}).ok' > /dev/null 2>&1; then return 0; fi
    sleep 2
  done
  docker logs "$1" 2>&1 | tail -n 20
  fail setup "$1 did not accept connections"
}

backup() {  # extra docker args...; output in ${WORK}/out
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e MONGO_HOST="${SRC}" -e MONGO_USER="${SRC_USER}" -e MONGO_PASSWORD="${SRC_PW}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-mongo \
    "$@" "${IMAGE}" > "${WORK}/out" 2>&1
}

restore() {  # host user password extra docker args...; output in ${WORK}/out
  local host="$1" user="$2" pw="$3"; shift 3
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e MONGO_HOST="${host}" -e MONGO_PORT=27017 -e MONGO_USER="${user}" -e MONGO_PASSWORD="${pw}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-mongo \
    "$@" --entrypoint /usr/local/bin/restore "${IMAGE}" > "${WORK}/out" 2>&1
}

on_volume() { docker run --rm -v "${VOL}:/backup" --entrypoint sh "${IMAGE}" -c "$1"; }

# count and a hash of every document of shop.items in _id order
CHECKSUM_JS='const c = db.getSiblingDB("shop").items; const h = require("crypto").createHash("sha256");
c.find().sort({_id: 1}).forEach(d => h.update(EJSON.stringify(d))); print(c.countDocuments() + " " + h.digest("hex"))'
# what a restore must leave: databases with their collections, and the users
SHAPE_JS='const out = []; db.adminCommand({listDatabases: 1}).databases.map(d => d.name).sort().forEach(n => {
  if (["admin", "config", "local"].includes(n)) return;
  out.push(n + ":" + db.getSiblingDB(n).getCollectionNames().sort().join("+")); });
print(out.join(",") + " users=" + db.getSiblingDB("admin").system.users.find().toArray().map(u => u._id).sort().join("+"))'
wipe() { js "$1" "$2" "$3" 'db.getSiblingDB("shop").dropDatabase(); db.getSiblingDB("other").dropDatabase()' > /dev/null; }

echo "== setup: ${SERVER_IMAGE}"
docker network create "${NET}" > /dev/null
docker volume create "${VOL}" > /dev/null
start_server "${SRC}" "${SERVER_IMAGE}" "${SRC_USER}" "${SRC_PW}"
start_server "${DST}" "${SERVER_IMAGE}" "${DST_USER}" "${DST_PW}"
[ -z "${OLDER_IMAGE}" ] || start_server "${OLDER}" "${OLDER_IMAGE}" "${DST_USER}" "${DST_PW}"
[ -z "${NEWER_IMAGE}" ] || start_server "${NEWER}" "${NEWER_IMAGE}" "${DST_USER}" "${DST_PW}"
docker run -d --name "${MINIO}" --network "${NET}" -e MINIO_ROOT_USER=itest -e MINIO_ROOT_PASSWORD="${MINIO_PW}" \
  "${SILO_IMAGE}" server /data > /dev/null
wait_server "${SRC}" "${SRC_USER}" "${SRC_PW}"
wait_server "${DST}" "${DST_USER}" "${DST_PW}"
[ -z "${OLDER_IMAGE}" ] || wait_server "${OLDER}" "${DST_USER}" "${DST_PW}"
[ -z "${NEWER_IMAGE}" ] || wait_server "${NEWER}" "${DST_USER}" "${DST_PW}"

js "${SRC}" "${SRC_USER}" "${SRC_PW}" '
const shop = db.getSiblingDB("shop");
shop.items.insertMany(Array.from({length: 2000}, (_, i) => ({
  _id: i, name: "item-" + i, text: "quote\u0027s \"and\" \\ slash ünïcode ✓", n: NumberLong(i * 1000003),
  at: new Date(1700000000000 + i), bin: BinData(0, "AP8QJw=="), nested: {tags: ["a", "b"], none: null}})));
shop.items.createIndex({name: 1}, {unique: true});
shop.audit.insertOne({item: 1});
shop.createUser({user: "app", pwd: "app-password", roles: [{role: "readWrite", db: "shop"}]});
db.getSiblingDB("other").t.insertOne({a: 1});' > /dev/null
WANT="$(js "${SRC}" "${SRC_USER}" "${SRC_PW}" "${CHECKSUM_JS}")"
[ "${WANT%% *}" = 2000 ] || fail setup "source documents: ${WANT}"
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${SHAPE_JS}")" = " users=admin.${DST_USER}" ] \
  || fail setup "the target is not empty: $(js "${DST}" "${DST_USER}" "${DST_PW}" "${SHAPE_JS}")"

echo "== failed dumps leave nothing behind"
if backup -e MONGO_PASSWORD=wrong; then cat "${WORK}/out"; fail wrong-password "a backup with a wrong password succeeded"; fi
grep -q 'VERIFY FAILED: mongodump: exited' "${WORK}/out" || { cat "${WORK}/out"; fail wrong-password "no VERIFY FAILED line"; }
grep -q 'Backup FAILED' "${WORK}/out" || { cat "${WORK}/out"; fail wrong-password "no Backup FAILED line"; }
[ -z "$(on_volume 'ls -A /backup/rel-mongo 2>/dev/null')" ] || fail wrong-password "files left: $(on_volume 'ls -A /backup/rel-mongo')"
pass "wrong password: exit 1, nothing stored"
if backup -e MONGO_HOST=; then cat "${WORK}/out"; fail no-host "a backup with no host succeeded"; fi
grep -q 'Missing MONGO_HOST' "${WORK}/out" || { cat "${WORK}/out"; fail no-host "wrong message"; }
pass "no host: refused"

echo "== restore with no backup"
if restore "${DST}" "${DST_USER}" "${DST_PW}"; then cat "${WORK}/out"; fail no-backup "restore succeeded with no backup"; fi
grep -q 'RESTORE FAILED: no verified backup' "${WORK}/out" || { cat "${WORK}/out"; fail no-backup "wrong message"; }
pass "no verified backup: refused"

echo "== volume backup"
backup || { cat "${WORK}/out"; fail backup "backup exited non-zero"; }
grep -q 'Backup completed successfully' "${WORK}/out" || { cat "${WORK}/out"; fail backup "no completion line"; }
if grep -qF "${HEX}" "${WORK}/out"; then fail backup "the password is in the job's output"; fi
DUMP="$(on_volume 'cd /backup/rel-mongo && ls mongo-*.archive.gz')"
[ "$(echo "${DUMP}" | wc -l | tr -d ' ')" = 1 ] || fail backup "dumps: ${DUMP}"
on_volume "cat /backup/rel-mongo/${DUMP}.manifest.json" > "${WORK}/manifest.json"
python3 - "${WORK}/manifest.json" "${DUMP}" "${SRC}" <<'PY' || fail backup "manifest content"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["complete"] is True and m["dump"] == sys.argv[2] and m["source"] == sys.argv[3], m
assert m["provider"] == "volume" and m["checks"] == {"dumpExit": 0, "gzipTest": "ok", "endMarker": True}, m
assert m["stored"]["checksumAlgorithm"] == "SHA256" and m["stored"]["checksum"] == m["sha256"], m
PY
[ "$(on_volume "zcat /backup/rel-mongo/${DUMP} | head -c 4 | od -An -tx1 | tr -d ' \n'")" = 6de29981 ] \
  || fail backup "the dump is not a mongodump archive"
[ -z "$(on_volume 'ls -A /backup/rel-mongo | grep partial || true')" ] || fail backup "a partial file was left"
pass "volume backup: archive, manifest, no secret in the log"

echo "== restore into a second server"
restore "${DST}" "${DST_USER}" "${DST_PW}" || { cat "${WORK}/out"; fail restore "restore exited non-zero"; }
tail -n 1 "${WORK}/out" | grep -q "^RESTORE COMPLETE dump=${DUMP} databases=other,shop collections=3 documents=2002$" \
  || { cat "${WORK}/out"; fail restore "last line: $(tail -n 1 "${WORK}/out")"; }
GOT="$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")"
[ "${GOT}" = "${WANT}" ] || fail restore "documents differ: want ${WANT}, got ${GOT}"
SHAPE="$(js "${DST}" "${DST_USER}" "${DST_PW}" "${SHAPE_JS}")"
[ "${SHAPE}" = "other:t,shop:audit+items users=admin.${DST_USER}" ] || fail restore "databases and users: ${SHAPE}"
DUP="$(js "${DST}" "${DST_USER}" "${DST_PW}" \
  'try { db.getSiblingDB("shop").items.insertOne({_id: 9999, name: "item-1"}); print("inserted") } catch (e) { print(e.code) }')"
[ "${DUP}" = 11000 ] || fail restore "the unique index was not restored (${DUP})"
pass "restore: documents and indexes equal; users and the target's login left alone"

echo "== refusals"
if restore "${DST}" "${DST_USER}" "${DST_PW}"; then cat "${WORK}/out"; fail nonempty "restore over a non-empty server succeeded"; fi
grep -q 'RESTORE FAILED: the target already holds collections in other (1), shop (2)' "${WORK}/out" \
  || { cat "${WORK}/out"; fail nonempty "wrong message"; }
pass "non-empty target: refused"
if restore "${DST}" "${DST_USER}" wrong-password; then cat "${WORK}/out"; fail target-login "restore with a wrong password succeeded"; fi
grep -q 'RESTORE FAILED: cannot connect to the target server' "${WORK}/out" || { cat "${WORK}/out"; fail target-login "wrong message"; }
pass "wrong target password: refused"
if [ -n "${OLDER_IMAGE}" ]; then
  if restore "${OLDER}" "${DST_USER}" "${DST_PW}"; then cat "${WORK}/out"; fail older "restore into an older series succeeded"; fi
  grep -Eq 'RESTORE FAILED: the dump is from MongoDB [0-9.]+ and the target is MongoDB [0-9.]+' "${WORK}/out" \
    || { cat "${WORK}/out"; fail older "wrong message"; }
  [ "$(js "${OLDER}" "${DST_USER}" "${DST_PW}" "${SHAPE_JS}")" = " users=admin.${DST_USER}" ] || fail older "the older server was written to"
  pass "older release series: refused, untouched"
fi
if [ -n "${NEWER_IMAGE}" ]; then
  restore "${NEWER}" "${DST_USER}" "${DST_PW}" || { cat "${WORK}/out"; fail newer "restore into a newer series failed"; }
  [ "$(js "${NEWER}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" = "${WANT}" ] || fail newer "documents differ in the newer server"
  pass "newer release series: restored, documents equal"
fi
on_volume "cp /backup/rel-mongo/${DUMP} /backup/keep.gz && printf x >> /backup/rel-mongo/${DUMP}"
wipe "${DST}" "${DST_USER}" "${DST_PW}"
if restore "${DST}" "${DST_USER}" "${DST_PW}"; then cat "${WORK}/out"; fail changed "a changed dump was restored"; fi
grep -Eq 'RESTORE FAILED: .*(manifest records|differs from its manifest|not a complete gzip)' "${WORK}/out" \
  || { cat "${WORK}/out"; fail changed "wrong message"; }
on_volume "mv /backup/keep.gz /backup/rel-mongo/${DUMP}"
pass "changed dump: refused"

echo "== RESTORE_FROM, RESTORE_ALLOW_NONEMPTY and inline retention"
if restore "${DST}" "${DST_USER}" "${DST_PW}" -e BACKUP_PREFIX=new-release; then cat "${WORK}/out"; fail from "restore found a backup in an empty folder"; fi
grep -q 'Other folders on the volume: rel-mongo' "${WORK}/out" || { cat "${WORK}/out"; fail from "no folder hint"; }
restore "${DST}" "${DST_USER}" "${DST_PW}" -e BACKUP_PREFIX=new-release -e RESTORE_FROM=rel-mongo || { cat "${WORK}/out"; fail from "RESTORE_FROM failed"; }
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" = "${WANT}" ] || fail from "documents differ after RESTORE_FROM"
pass "RESTORE_FROM: another folder's backup restored"
# shellcheck disable=SC2016
js "${DST}" "${DST_USER}" "${DST_PW}" 'const s = db.getSiblingDB("shop"); s.items.updateOne({_id: 1}, {$set: {text: "changed"}});
  s.items.insertOne({_id: 5000, name: "extra"}); s.mine.insertOne({kept: true})' > /dev/null
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" != "${WANT}" ] || fail allow-nonempty "the control change did not change the checksum"
restore "${DST}" "${DST_USER}" "${DST_PW}" -e RESTORE_ALLOW_NONEMPTY=true || { cat "${WORK}/out"; fail allow-nonempty "restore failed"; }
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" = "${WANT}" ] || fail allow-nonempty "documents differ after the replacing restore"
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" 'print(db.getSiblingDB("shop").mine.countDocuments())')" = 1 ] \
  || fail allow-nonempty "a collection that is not in the dump was removed"
pass "RESTORE_ALLOW_NONEMPTY: dumped collections replaced, others kept"
sleep 1
backup -e RETENTION_INLINE=true -e RETENTION_DRY_RUN=false -e RETENTION_KEEP_DAILY=1 -e RETENTION_KEEP_WEEKLY=0 \
  || { cat "${WORK}/out"; fail retention "backup with inline retention failed"; }
grep -q 'RESULT dryRun=false kept=1 deleted=1' "${WORK}/out" || { cat "${WORK}/out"; fail retention "wrong result line"; }
[ "$(on_volume 'ls /backup/rel-mongo | grep -c "archive.gz$"')" = 1 ] || fail retention "dumps left: $(on_volume 'ls /backup/rel-mongo')"
grep -q 'Volume usage:' "${WORK}/out" || fail retention "no volume usage line"
pass "inline retention: older backup of the day deleted"

echo "== MONGO_URI and MONGO_DB"
backup -e MONGO_HOST= -e MONGO_USER= -e MONGO_PASSWORD= -e BACKUP_PREFIX=by-uri -e MONGO_DB=shop \
  -e MONGO_URI="mongodb://${SRC_USER}:${SRC_PW_URI}@${SRC}:27017/?authSource=admin" \
  || { cat "${WORK}/out"; fail uri "backup by MONGO_URI failed"; }
if grep -qF "${HEX}" "${WORK}/out"; then fail uri "the connection string is in the job's output"; fi
wipe "${DST}" "${DST_USER}" "${DST_PW}"
js "${DST}" "${DST_USER}" "${DST_PW}" 'db.getSiblingDB("shop").mine.drop()' > /dev/null
restore "${DST}" "${DST_USER}" "${DST_PW}" -e BACKUP_PREFIX=by-uri || { cat "${WORK}/out"; fail uri "restore failed"; }
tail -n 1 "${WORK}/out" | grep -q 'databases=shop collections=2 documents=2001$' || { cat "${WORK}/out"; fail uri "last line: $(tail -n 1 "${WORK}/out")"; }
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" = "${WANT}" ] || fail uri "documents differ"
pass "MONGO_URI and MONGO_DB: one database dumped and restored"

echo "== replica set (MONGO_RS)"
docker run -d --name "${RS}" --network "${NET}" "${SERVER_IMAGE}" --replSet rs0 --bind_ip_all > /dev/null
for _ in $(seq 1 60); do
  if docker exec "${RS}" mongosh --quiet --eval 'db.runCommand({ping: 1}).ok' > /dev/null 2>&1; then break; fi
  sleep 2
done
docker exec "${RS}" mongosh --quiet --eval "rs.initiate({_id: 'rs0', members: [{_id: 0, host: '${RS}:27017'}]}).ok" > /dev/null \
  || fail replica-set "cannot initiate the replica set"
for _ in $(seq 1 30); do
  if [ "$(docker exec "${RS}" mongosh --quiet --eval 'db.hello().isWritablePrimary')" = true ]; then break; fi
  sleep 2
done
docker exec "${RS}" mongosh --quiet --eval 'db.getSiblingDB("shop").items.insertOne({_id: 1})' > /dev/null
if backup -e MONGO_HOST="${RS}" -e MONGO_USER= -e MONGO_PASSWORD= -e MONGO_RS=wrong-name -e BACKUP_PREFIX=by-rs; then
  cat "${WORK}/out"; fail replica-set "a backup with a wrong replica set name succeeded"
fi
backup -e MONGO_HOST="${RS}" -e MONGO_USER= -e MONGO_PASSWORD= -e MONGO_RS=rs0 -e BACKUP_PREFIX=by-rs \
  || { cat "${WORK}/out"; fail replica-set "backup failed"; }
[ "$(on_volume 'ls /backup/by-rs | grep -c "manifest.json$"')" = 1 ] || fail replica-set "no manifest"
pass "replica set: backed up through MONGO_RS; a wrong set name fails"

echo "== MinIO"
docker run --rm --network "${NET}" --entrypoint sh "${MC_IMAGE}" -c \
  "mc alias set it http://${MINIO}:9000 itest '${MINIO_PW}' > /dev/null && mc mb it/${BUCKET} > /dev/null" \
  || fail minio "cannot create the bucket"
S3=(-e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=mongodb/backups
    -e MINIO_ENDPOINT="http://${MINIO}:9000" -e MINIO_ACCESS_KEY=itest -e MINIO_SECRET_KEY="${MINIO_PW}")
backup "${S3[@]}" || { cat "${WORK}/out"; fail minio "backup exited non-zero"; }
grep -q 'Manifest written to s3://' "${WORK}/out" || { cat "${WORK}/out"; fail minio "no manifest line"; }
wipe "${DST}" "${DST_USER}" "${DST_PW}"
restore "${DST}" "${DST_USER}" "${DST_PW}" "${S3[@]}" || { cat "${WORK}/out"; fail minio "restore exited non-zero"; }
[ "$(js "${DST}" "${DST_USER}" "${DST_PW}" "${CHECKSUM_JS}")" = "${WANT}" ] || fail minio "documents differ after the MinIO restore"
pass "MinIO: backup, manifest and restore"

echo "ALL PASSED (${PASSED}) for ${SERVER_IMAGE}"
