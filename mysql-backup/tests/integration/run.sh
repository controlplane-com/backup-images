#!/usr/bin/env bash
# Integration test of the mysql-backup image against a real server and Silo (S3).
#
#   run.sh IMAGE SERVER_IMAGE [OTHER_VENDOR_IMAGE]
#
# SERVER_IMAGE is the server to back up and restore (mysql:9, mysql:8.4, mariadb:11.8).
# OTHER_VENDOR_IMAGE, when given, is a server of the other vendor: a restore into it
# must be refused.
#
# Proves, with a must-fail control for each: a volume backup and its manifest; a
# restore into a second, empty server with another root password (rows, a view, a
# trigger, a routine and an event come back); refusals (non-empty target, other
# vendor, no verified backup, tampered dump); a failed dump leaves no dump and no
# manifest; inline retention; and one backup and restore through MinIO.
set -euo pipefail

IMAGE="${1:?usage: run.sh IMAGE SERVER_IMAGE [OTHER_VENDOR_IMAGE]}"
SERVER_IMAGE="${2:?usage: run.sh IMAGE SERVER_IMAGE [OTHER_VENDOR_IMAGE]}"
OTHER_IMAGE="${3:-}"
# Silo is the MinIO fork the minio template ships
SILO_IMAGE="${SILO_IMAGE:-pgsty/silo:RELEASE.2026-10-18T00-00-00Z}"
MC_IMAGE="${MC_IMAGE:-pgsty/mc:RELEASE.2026-10-26T00-00-00Z}"

ID="mybackup-itest-$$"
NET="${ID}"
VOL="${ID}-vol"
SRC="${ID}-src"
DST="${ID}-dst"
OTHER="${ID}-other"
MINIO="${ID}-minio"
SRC_PW="src-$(openssl rand -hex 8)"
DST_PW="dst-$(openssl rand -hex 8)"
MINIO_PW="minio-$(openssl rand -hex 8)"
BUCKET="backups"
WORK="$(mktemp -d)"
PASSED=0

cleanup() {
  docker rm -f "${SRC}" "${DST}" "${OTHER}" "${MINIO}" > /dev/null 2>&1 || true
  docker volume rm -f "${VOL}" > /dev/null 2>&1 || true
  docker network rm "${NET}" > /dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

fail() { echo "FAIL [$1]: $2" >&2; exit 1; }
pass() { echo "PASS [$1]"; PASSED=$((PASSED + 1)); }

case "${SERVER_IMAGE}" in
  mariadb*) CLIENT=mariadb ;;
  *)        CLIENT=mysql ;;
esac

start_server() {  # name image password
  local env_name=MYSQL_ROOT_PASSWORD
  case "$2" in mariadb*) env_name=MARIADB_ROOT_PASSWORD ;; esac
  docker run -d --name "$1" --network "${NET}" -e "${env_name}=$3" "$2" > /dev/null
}

sql_client() { case "$1" in mariadb*) echo mariadb ;; *) echo mysql ;; esac; }

wait_server() {  # name image password
  local client; client="$(sql_client "$2")"
  for _ in $(seq 1 90); do
    if docker exec -e MYSQL_PWD="$3" "$1" "${client}" -h 127.0.0.1 -uroot -e 'SELECT 1' > /dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  docker logs "$1" 2>&1 | tail -n 20
  fail setup "$1 did not accept connections"
}

sql() {  # name password [client args...]; SQL on stdin
  docker exec -i -e MYSQL_PWD="$2" "$1" "${CLIENT}" -h 127.0.0.1 -uroot --batch --skip-column-names "${@:3}"
}

backup() {  # extra docker args...; output in ${WORK}/out
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e MYSQL_HOST="${SRC}" -e MYSQL_PORT=3306 -e MYSQL_ROOT_PASSWORD="${SRC_PW}" -e MYSQL_DATABASE=shop \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-mysql \
    "$@" "${IMAGE}" > "${WORK}/out" 2>&1
}

restore() {  # host password extra docker args...; output in ${WORK}/out
  local host="$1" pw="$2"; shift 2
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e MYSQL_HOST="${host}" -e MYSQL_PORT=3306 -e MYSQL_ROOT_PASSWORD="${pw}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-mysql \
    "$@" --entrypoint /usr/local/bin/restore "${IMAGE}" > "${WORK}/out" 2>&1
}

on_volume() { docker run --rm -v "${VOL}:/backup" --entrypoint sh "${IMAGE}" -c "$1"; }

echo "== setup: ${SERVER_IMAGE}"
docker network create "${NET}" > /dev/null
docker volume create "${VOL}" > /dev/null
start_server "${SRC}" "${SERVER_IMAGE}" "${SRC_PW}"
start_server "${DST}" "${SERVER_IMAGE}" "${DST_PW}"
[ -z "${OTHER_IMAGE}" ] || start_server "${OTHER}" "${OTHER_IMAGE}" "${DST_PW}"
docker run -d --name "${MINIO}" --network "${NET}" -e MINIO_ROOT_USER=itest -e MINIO_ROOT_PASSWORD="${MINIO_PW}" \
  "${SILO_IMAGE}" server /data > /dev/null
wait_server "${SRC}" "${SERVER_IMAGE}" "${SRC_PW}"
wait_server "${DST}" "${SERVER_IMAGE}" "${DST_PW}"
[ -z "${OTHER_IMAGE}" ] || wait_server "${OTHER}" "${OTHER_IMAGE}" "${DST_PW}"

sql "${SRC}" "${SRC_PW}" <<'SQL'
CREATE DATABASE shop;
CREATE DATABASE other;
USE shop;
CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(64), payload VARBINARY(64));
CREATE TABLE audit (id INT AUTO_INCREMENT PRIMARY KEY, item INT);
INSERT INTO items VALUES (1, 'plain', 0x00FF10), (2, 'quote''s "and" \\ slash', 0x0A0D27), (3, 'ünïcode ✓', NULL);
CREATE VIEW item_names AS SELECT id, name FROM items;
CREATE TRIGGER items_ai AFTER INSERT ON items FOR EACH ROW INSERT INTO audit (item) VALUES (NEW.id);
DELIMITER //
CREATE PROCEDURE count_items() BEGIN SELECT COUNT(*) FROM items; END//
DELIMITER ;
CREATE EVENT purge_audit ON SCHEDULE EVERY 1 DAY DO DELETE FROM audit WHERE id < 0;
INSERT INTO items VALUES (4, 'after trigger', NULL);
CREATE TABLE other.untouched (id INT);
SQL
CHECKSUM_SQL="SELECT COUNT(*), SHA2(GROUP_CONCAT(CONCAT_WS('|', id, name, IFNULL(HEX(payload), 'null')) ORDER BY id), 256) FROM shop.items"
WANT="$(echo "${CHECKSUM_SQL}" | sql "${SRC}" "${SRC_PW}")"
[ "$(echo "${WANT}" | cut -f1)" = 4 ] || fail setup "source rows: ${WANT}"

echo "== failed dumps leave nothing behind"
if backup -e MYSQL_DATABASE=missing_db; then cat "${WORK}/out"; fail dump-fails "a dump of a missing database succeeded"; fi
grep -q 'VERIFY FAILED' "${WORK}/out" || { cat "${WORK}/out"; fail dump-fails "no VERIFY FAILED line"; }
[ -z "$(on_volume 'ls -A /backup/rel-mysql 2>/dev/null')" ] || fail dump-fails "files left: $(on_volume 'ls -A /backup/rel-mysql')"
pass "missing database: exit 1, nothing stored"
if backup -e MYSQL_ROOT_PASSWORD=wrong; then cat "${WORK}/out"; fail wrong-password "a backup with a wrong password succeeded"; fi
grep -q 'cannot connect' "${WORK}/out" || { cat "${WORK}/out"; fail wrong-password "no connection error"; }
pass "wrong password: refused"

echo "== restore with no backup"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail no-backup "restore succeeded with no backup"; fi
grep -q 'RESTORE FAILED: no verified backup' "${WORK}/out" || { cat "${WORK}/out"; fail no-backup "wrong message"; }
pass "no verified backup: refused"

echo "== volume backup"
backup || { cat "${WORK}/out"; fail backup "backup exited non-zero"; }
grep -q 'Backup completed successfully' "${WORK}/out" || { cat "${WORK}/out"; fail backup "no completion line"; }
DUMP="$(on_volume 'cd /backup/rel-mysql && ls mysql-*.sql.gz')"
[ "$(echo "${DUMP}" | wc -l | tr -d ' ')" = 1 ] || fail backup "dumps: ${DUMP}"
on_volume "cat /backup/rel-mysql/${DUMP}.manifest.json" > "${WORK}/manifest.json"
python3 - "${WORK}/manifest.json" "${DUMP}" "${SRC}" <<'PY' || fail backup "manifest content"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["complete"] is True and m["dump"] == sys.argv[2] and m["source"] == sys.argv[3], m
assert m["provider"] == "volume" and m["checks"] == {"dumpExit": 0, "gzipTest": "ok", "endMarker": True}, m
assert m["stored"]["checksumAlgorithm"] == "SHA256" and m["stored"]["checksum"] == m["sha256"], m
PY
on_volume "zcat /backup/rel-mysql/${DUMP}" > "${WORK}/dump.sql"
# shellcheck disable=SC2016
grep -q 'CREATE TABLE `items`' "${WORK}/dump.sql" || fail backup "the dump has no items table"
grep -q 'count_items' "${WORK}/dump.sql" || fail backup "the dump has no routine"
grep -q 'purge_audit' "${WORK}/dump.sql" || fail backup "the dump has no event"
if grep -q 'untouched' "${WORK}/dump.sql"; then fail backup "the dump holds another database"; fi
[ -z "$(on_volume 'ls -A /backup/rel-mysql | grep partial || true')" ] || fail backup "a partial file was left"
pass "volume backup: dump, manifest, routine and event, one database"

echo "== restore into a second server"
restore "${DST}" "${DST_PW}" || { cat "${WORK}/out"; fail restore "restore exited non-zero"; }
tail -n 1 "${WORK}/out" | grep -q "^RESTORE COMPLETE dump=${DUMP} database=shop tables=3$" \
  || { cat "${WORK}/out"; fail restore "last line: $(tail -n 1 "${WORK}/out")"; }
GOT="$(echo "${CHECKSUM_SQL}" | sql "${DST}" "${DST_PW}")"
[ "${GOT}" = "${WANT}" ] || fail restore "rows differ: want ${WANT}, got ${GOT}"
OBJECTS="$(sql "${DST}" "${DST_PW}" <<'SQL'
SELECT CONCAT_WS(',',
  (SELECT COUNT(*) FROM information_schema.views WHERE table_schema = 'shop'),
  (SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema = 'shop'),
  (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema = 'shop'),
  (SELECT COUNT(*) FROM information_schema.events WHERE event_schema = 'shop'),
  (SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = 'other'));
SQL
)"
[ "${OBJECTS}" = "1,1,1,1,0" ] || fail restore "view,trigger,routine,event,other-db = ${OBJECTS}"
echo "INSERT INTO shop.items VALUES (5, 'trigger works', NULL)" | sql "${DST}" "${DST_PW}"
[ "$(echo 'SELECT COUNT(*) FROM shop.audit' | sql "${DST}" "${DST_PW}")" = 2 ] || fail restore "the trigger did not fire"
echo "SELECT 1" | sql "${DST}" "${DST_PW}" > /dev/null || fail restore "the target's root password changed"
pass "restore: rows, view, trigger, routine and event equal; target password kept"

echo "== refusals"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail nonempty "restore over a non-empty database succeeded"; fi
grep -q 'RESTORE FAILED: the target already holds tables in shop' "${WORK}/out" || { cat "${WORK}/out"; fail nonempty "wrong message"; }
pass "non-empty target: refused"
if [ -n "${OTHER_IMAGE}" ]; then
  if restore "${OTHER}" "${DST_PW}"; then cat "${WORK}/out"; fail vendor "restore into the other vendor succeeded"; fi
  grep -Eq 'RESTORE FAILED: the dump is from (MySQL|MariaDB) [0-9.]+ and the target is (MySQL|MariaDB)' "${WORK}/out" \
    || { cat "${WORK}/out"; fail vendor "wrong message"; }
  pass "other vendor: refused"
fi
on_volume "cp /backup/rel-mysql/${DUMP} /backup/keep.gz && printf x >> /backup/rel-mysql/${DUMP}"
echo 'DROP DATABASE shop' | sql "${DST}" "${DST_PW}"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail tampered "a changed dump was restored"; fi
grep -Eq 'RESTORE FAILED: .*(manifest records|differs from its manifest|not a complete gzip)' "${WORK}/out" \
  || { cat "${WORK}/out"; fail tampered "wrong message"; }
on_volume "mv /backup/keep.gz /backup/rel-mysql/${DUMP}"
pass "changed dump: refused"

echo "== RESTORE_FROM and inline retention"
if restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=new-release; then cat "${WORK}/out"; fail from "restore found a backup in an empty folder"; fi
grep -q 'Other folders on the volume: rel-mysql' "${WORK}/out" || { cat "${WORK}/out"; fail from "no folder hint"; }
restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=new-release -e RESTORE_FROM=rel-mysql || { cat "${WORK}/out"; fail from "RESTORE_FROM failed"; }
[ "$(echo "${CHECKSUM_SQL}" | sql "${DST}" "${DST_PW}")" = "${WANT}" ] || fail from "rows differ after RESTORE_FROM"
pass "RESTORE_FROM: another folder's backup restored"
sleep 1
backup -e RETENTION_INLINE=true -e RETENTION_DRY_RUN=false -e RETENTION_KEEP_DAILY=1 -e RETENTION_KEEP_WEEKLY=0 \
  || { cat "${WORK}/out"; fail retention "backup with inline retention failed"; }
grep -q 'RESULT dryRun=false kept=1 deleted=1' "${WORK}/out" || { cat "${WORK}/out"; fail retention "wrong result line"; }
[ "$(on_volume 'ls /backup/rel-mysql | grep -c "sql.gz$"')" = 1 ] || fail retention "dumps left: $(on_volume 'ls /backup/rel-mysql')"
grep -q 'Volume usage:' "${WORK}/out" || fail retention "no volume usage line"
pass "inline retention: older backup of the day deleted"

echo "== MinIO"
docker run --rm --network "${NET}" --entrypoint sh "${MC_IMAGE}" -c \
  "mc alias set it http://${MINIO}:9000 itest '${MINIO_PW}' > /dev/null && mc mb it/${BUCKET} > /dev/null" \
  || fail minio "cannot create the bucket"
S3=(-e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=mysql/backups
    -e MINIO_ENDPOINT="http://${MINIO}:9000" -e MINIO_ACCESS_KEY=itest -e MINIO_SECRET_KEY="${MINIO_PW}")
backup "${S3[@]}" || { cat "${WORK}/out"; fail minio "backup exited non-zero"; }
grep -q 'Manifest written to s3://' "${WORK}/out" || { cat "${WORK}/out"; fail minio "no manifest line"; }
echo 'DROP DATABASE shop' | sql "${DST}" "${DST_PW}"
restore "${DST}" "${DST_PW}" "${S3[@]}" || { cat "${WORK}/out"; fail minio "restore exited non-zero"; }
[ "$(echo "${CHECKSUM_SQL}" | sql "${DST}" "${DST_PW}")" = "${WANT}" ] || fail minio "rows differ after the MinIO restore"
pass "MinIO: backup, manifest and restore"

echo "ALL PASSED (${PASSED}) for ${SERVER_IMAGE}"
