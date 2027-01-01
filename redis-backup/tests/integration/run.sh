#!/usr/bin/env bash
# Integration test of the redis-backup image against real servers and Silo (S3).
#
#   run.sh IMAGE SERVER_IMAGE
#
# SERVER_IMAGE is the server to back up and restore (redis:8.12.2, valkey/valkey:8.1.13).
# OTHER_IMAGE (environment), when set, is a server of the other kind: the dump is
# restored into it, and OTHER_EXPECT says what must happen (`restored` or `refused`).
# OLDER_IMAGE, when set, is a server of the same kind whose format is older than the
# image's own server: a restore into it must be refused.
#
# Proves, with a must-fail control for each: a volume backup and its manifest, with a
# password that holds spaces and quotes; a dump that is a standard RDB file; a restore
# into a second, empty server with another password (every data type, two databases,
# times to live, a function library, binary keys and values); refusals (non-empty
# target, replica, Redis Cluster node, wrong password, no verified backup, changed and
# truncated dump); RESTORE_ALLOW_NONEMPTY replaces the dumped keys and keeps the
# others; the master found through Sentinel; a failed or cut dump leaves no dump and
# no manifest; inline retention; one backup and restore through MinIO; and the
# per-master backup of a Redis Cluster.
set -euo pipefail

IMAGE="${1:?usage: run.sh IMAGE SERVER_IMAGE}"
SERVER_IMAGE="${2:?usage: run.sh IMAGE SERVER_IMAGE}"
OTHER_IMAGE="${OTHER_IMAGE:-}"
OTHER_EXPECT="${OTHER_EXPECT:-}"
OLDER_IMAGE="${OLDER_IMAGE:-}"
# Silo is the MinIO fork the minio template ships
SILO_IMAGE="${SILO_IMAGE:-pgsty/silo:RELEASE.2026-10-18T00-00-00Z}"
MC_IMAGE="${MC_IMAGE:-pgsty/mc:RELEASE.2026-10-26T00-00-00Z}"

ID="redisbackup-itest-$$"
NET="${ID}"
VOL="${ID}-vol"
SRC="${ID}-src"
DST="${ID}-dst"
REPLICA="${ID}-replica"
SENTINEL="${ID}-sentinel"
OTHER="${ID}-other"
OLDER="${ID}-older"
MINIO="${ID}-minio"
# the names the cluster path derives: replica-<i>.<workload>.<location>.<gvc>.cpln.local
CLUSTER_WORKLOAD="${ID}-cluster"
CLUSTER_SUFFIX="${CLUSTER_WORKLOAD}.aws-us-east-1.itest.cpln.local"
HEX="$(openssl rand -hex 6)"
# spaces, quotes and characters a shell or a URL would need escaped
SRC_PW="s@r:c/#?%\"'{ ${HEX}"
DST_PW="dst-$(openssl rand -hex 8)"
SENTINEL_PW="sentinel-$(openssl rand -hex 8)"
MINIO_PW="minio-$(openssl rand -hex 8)"
BUCKET="backups"
WORK="$(mktemp -d)"
PASSED=0

cluster_nodes() { for i in 0 1 2 3 4 5; do echo "replica-${i}.${CLUSTER_SUFFIX}"; done; }

cleanup() {
  # shellcheck disable=SC2046
  docker rm -f "${SRC}" "${DST}" "${REPLICA}" "${SENTINEL}" "${OTHER}" "${OLDER}" "${MINIO}" $(cluster_nodes) \
    > /dev/null 2>&1 || true
  docker volume rm -f "${VOL}" > /dev/null 2>&1 || true
  docker network rm "${NET}" > /dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

fail() { echo "FAIL [$1]: $2" >&2; exit 1; }
pass() { echo "PASS [$1]"; PASSED=$((PASSED + 1)); }

# Both images have redis-server and redis-cli (Valkey's are links to its own).
start_server() {  # name image password [server options...]
  local name="$1" image="$2" pw="$3"; shift 3
  docker run -d --name "${name}" --network "${NET}" "${image}" \
    redis-server --requirepass "${pw}" --repl-diskless-sync-delay 0 "$@" > /dev/null
}

cli() {  # name password redis-cli arguments...
  local name="$1" pw="$2"; shift 2
  docker exec -e REDISCLI_AUTH="${pw}" "${name}" redis-cli "$@"
}

wait_server() {  # name password
  for _ in $(seq 1 60); do
    if [ "$(cli "$1" "$2" PING 2> /dev/null)" = PONG ]; then return 0; fi
    sleep 1
  done
  docker logs "$1" 2>&1 | tail -n 20
  fail setup "$1 did not accept connections"
}

backup() {  # extra docker args...; output in ${WORK}/out
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e REDIS_HOST="${SRC}" -e REDIS_PASSWORD="${SRC_PW}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-redis \
    "$@" "${IMAGE}" > "${WORK}/out" 2>&1
}

restore() {  # host password extra docker args...; output in ${WORK}/out
  local host="$1" pw="$2"; shift 2
  docker run --rm --network "${NET}" -v "${VOL}:/backup" \
    -e REDIS_HOST="${host}" -e REDIS_PORT=6379 -e REDIS_PASSWORD="${pw}" \
    -e BACKUP_PROVIDER=volume -e BACKUP_DIR=/backup -e BACKUP_PREFIX=rel-redis \
    "$@" --entrypoint /usr/local/bin/restore "${IMAGE}" > "${WORK}/out" 2>&1
}

on_volume() { docker run --rm -v "${VOL}:/backup" --entrypoint sh "${IMAGE}" -c "$1"; }

# count and a hash of every key of one database, in key order: name, type and value
FINGERPRINT_LUA='
local keys = redis.call("KEYS", "*")
table.sort(keys)
local acc = ""
for _, k in ipairs(keys) do
  local t = redis.call("TYPE", k).ok
  local v
  if t == "string" then v = redis.call("GET", k)
  elseif t == "hash" then
    local h, p = redis.call("HGETALL", k), {}
    for i = 1, #h, 2 do p[#p + 1] = h[i] .. "=" .. h[i + 1] end
    table.sort(p)
    v = table.concat(p, "|")
  elseif t == "list" then v = table.concat(redis.call("LRANGE", k, 0, -1), "|")
  elseif t == "set" then
    local s = redis.call("SMEMBERS", k)
    table.sort(s)
    v = table.concat(s, "|")
  elseif t == "zset" then v = table.concat(redis.call("ZRANGE", k, 0, -1, "WITHSCORES"), "|")
  elseif t == "stream" then v = cjson.encode(redis.call("XRANGE", k, "-", "+"))
  elseif t == "ReJSON-RL" then v = redis.call("JSON.GET", k)
  else v = "?" .. t end
  acc = redis.sha1hex(acc .. k .. "\0" .. t .. "\0" .. v)
end
return #keys .. ":" .. acc'
fingerprint() {  # name password; prints "db0=<count>:<hash> db3=<count>:<hash>"
  echo "db0=$(cli "$1" "$2" -n 0 EVAL "${FINGERPRINT_LUA}" 0) db3=$(cli "$1" "$2" -n 3 EVAL "${FINGERPRINT_LUA}" 0)"
}
total_keys() {  # name password: keys in every database
  cli "$1" "$2" INFO keyspace | tr -d '\r' | sed -n 's/^db[0-9]*:keys=\([0-9]*\),.*/\1/p' | awk '{n += $1} END {print n + 0}'
}
wipe() { cli "$1" "$2" FLUSHALL > /dev/null; cli "$1" "$2" FUNCTION FLUSH > /dev/null; }
EMPTY="db0=0: db3=0:"

echo "== setup: ${SERVER_IMAGE}"
docker network create "${NET}" > /dev/null
docker volume create "${VOL}" > /dev/null
start_server "${SRC}" "${SERVER_IMAGE}" "${SRC_PW}"
start_server "${DST}" "${SERVER_IMAGE}" "${DST_PW}"
[ -z "${OTHER_IMAGE}" ] || start_server "${OTHER}" "${OTHER_IMAGE}" "${DST_PW}"
[ -z "${OLDER_IMAGE}" ] || start_server "${OLDER}" "${OLDER_IMAGE}" "${DST_PW}"
docker run -d --name "${MINIO}" --network "${NET}" -e MINIO_ROOT_USER=itest -e MINIO_ROOT_PASSWORD="${MINIO_PW}" \
  "${SILO_IMAGE}" server /data > /dev/null
wait_server "${SRC}" "${SRC_PW}"
wait_server "${DST}" "${DST_PW}"
[ -z "${OTHER_IMAGE}" ] || wait_server "${OTHER}" "${DST_PW}"
[ -z "${OLDER_IMAGE}" ] || wait_server "${OLDER}" "${DST_PW}"

# every data type, two databases, times to live, binary names and values, a function library
cli "${SRC}" "${SRC_PW}" SET 'str:quote' "quote's \"and\" \\ slash ünïcode ✓" > /dev/null
cli "${SRC}" "${SRC_PW}" EVAL 'for i = 1, 2000 do redis.call("SET", "k:" .. i, string.rep(i, 5)) end' 0 > /dev/null
cli "${SRC}" "${SRC_PW}" EVAL 'redis.call("SET", "bin\0\1\255\r\nkey", "v\0\255\r\n\1")' 0 > /dev/null
head -c 4096 /dev/urandom | docker exec -i -e REDISCLI_AUTH="${SRC_PW}" "${SRC}" redis-cli -x SET bin:blob > /dev/null
cli "${SRC}" "${SRC_PW}" HSET hash:1 name item price 12.5 text "a b" > /dev/null
cli "${SRC}" "${SRC_PW}" RPUSH list:1 a b c a > /dev/null
cli "${SRC}" "${SRC_PW}" SADD set:1 x y z > /dev/null
cli "${SRC}" "${SRC_PW}" ZADD zset:1 1 one 2.5 two -3 three > /dev/null
cli "${SRC}" "${SRC_PW}" XADD stream:1 1700000000000-1 field value n 1 > /dev/null
cli "${SRC}" "${SRC_PW}" XADD stream:1 1700000000000-2 field other > /dev/null
cli "${SRC}" "${SRC_PW}" SET ttl:long keep PX 86400000 > /dev/null
cli "${SRC}" "${SRC_PW}" SET ttl:short gone PX 1500 > /dev/null
cli "${SRC}" "${SRC_PW}" -n 3 SET other:1 three > /dev/null
cli "${SRC}" "${SRC_PW}" -n 3 HSET other:hash a 1 > /dev/null
cli "${SRC}" "${SRC_PW}" -n 3 SET other:ttl keep EX 7200 > /dev/null
HAS_JSON=false
if cli "${SRC}" "${SRC_PW}" MODULE LIST | grep -q ReJSON; then
  HAS_JSON=true
  cli "${SRC}" "${SRC_PW}" JSON.SET json:1 '$' '{"a":[1,2,{"b":"c"}]}' > /dev/null
fi
cli "${SRC}" "${SRC_PW}" FUNCTION LOAD "#!lua name=itestlib
redis.register_function('itest_hello', function(keys, args) return 'hello ' .. args[1] end)" > /dev/null

echo "== failed dumps leave nothing behind"
if backup -e REDIS_PASSWORD=wrong; then cat "${WORK}/out"; fail wrong-password "a backup with a wrong password succeeded"; fi
grep -q 'cannot read the server' "${WORK}/out" || { cat "${WORK}/out"; fail wrong-password "wrong message"; }
[ -z "$(on_volume 'ls -A /backup/rel-redis 2>/dev/null')" ] || fail wrong-password "files left: $(on_volume 'ls -A /backup/rel-redis')"
pass "wrong password: exit 1, nothing stored"
if backup -e REDIS_HOST=; then cat "${WORK}/out"; fail no-host "a backup with no host succeeded"; fi
grep -q 'Missing REDIS_HOST' "${WORK}/out" || { cat "${WORK}/out"; fail no-host "wrong message"; }
pass "no host: refused"
# a redis-cli that stops after the RDB header: the stream is a valid gzip of a cut RDB
# (backup() puts the image name last: here it is only the shell's $0)
# shellcheck disable=SC2016
if backup --entrypoint sh -e SHIM='#!/bin/sh
printf "REDIS0011cut-before-the-end"' "${IMAGE}" -c 'printf "%s\n" "${SHIM}" > /usr/local/bin/redis-cli && exec backup.sh' \
  ; then cat "${WORK}/out"; fail cut-dump "a cut dump was stored as a backup"; fi
grep -q 'VERIFY FAILED: end-marker' "${WORK}/out" || { cat "${WORK}/out"; fail cut-dump "no VERIFY FAILED: end-marker line"; }
grep -q 'Backup FAILED' "${WORK}/out" || { cat "${WORK}/out"; fail cut-dump "no Backup FAILED line"; }
[ -z "$(on_volume 'ls -A /backup/rel-redis 2>/dev/null')" ] || fail cut-dump "files left: $(on_volume 'ls -A /backup/rel-redis')"
pass "cut dump: verification fails, nothing stored"
# a redis-cli that fails after a complete RDB: its exit status alone fails the backup
# shellcheck disable=SC2016
if backup --entrypoint sh -e SHIM='#!/bin/sh
printf "REDIS0011\3770000000A"; exit 1' "${IMAGE}" -c 'printf "%s\n" "${SHIM}" > /usr/local/bin/redis-cli && exec backup.sh' \
  ; then cat "${WORK}/out"; fail failed-dump "a failed dump was stored as a backup"; fi
grep -q 'VERIFY FAILED: redis-cli: exited 1' "${WORK}/out" || { cat "${WORK}/out"; fail failed-dump "no VERIFY FAILED: redis-cli line"; }
[ -z "$(on_volume 'ls -A /backup/rel-redis 2>/dev/null')" ] || fail failed-dump "files left: $(on_volume 'ls -A /backup/rel-redis')"
pass "failed redis-cli: exit 1, nothing stored"

echo "== restore with no backup"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail no-backup "restore succeeded with no backup"; fi
grep -q 'RESTORE FAILED: no verified backup' "${WORK}/out" || { cat "${WORK}/out"; fail no-backup "wrong message"; }
pass "no verified backup: refused"

echo "== volume backup"
sleep 2  # ttl:short ends before the dump is compared
[ "$(cli "${SRC}" "${SRC_PW}" EXISTS ttl:short)" = 0 ] || fail setup "ttl:short did not expire"
WANT="$(fingerprint "${SRC}" "${SRC_PW}")"
KEYS="$(total_keys "${SRC}" "${SRC_PW}")"
[ "${KEYS}" -ge 2012 ] || fail setup "source keys: ${KEYS}"
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${EMPTY}" ] || fail setup "the target is not empty: $(fingerprint "${DST}" "${DST_PW}")"
backup || { cat "${WORK}/out"; fail backup "backup exited non-zero"; }
grep -q 'Backup completed successfully' "${WORK}/out" || { cat "${WORK}/out"; fail backup "no completion line"; }
if grep -qF "${HEX}" "${WORK}/out"; then fail backup "the password is in the job's output"; fi
DUMP="$(on_volume 'cd /backup/rel-redis && ls redis-*.rdb.gz')"
[ "$(echo "${DUMP}" | wc -l | tr -d ' ')" = 1 ] || fail backup "dumps: ${DUMP}"
on_volume "cat /backup/rel-redis/${DUMP}.manifest.json" > "${WORK}/manifest.json"
SERVER_VERSION="$(cli "${SRC}" "${SRC_PW}" INFO server | tr -d '\r' | sed -n 's/^valkey_version://p')"
SERVER_NAME=valkey
if [ -z "${SERVER_VERSION}" ]; then
  SERVER_NAME=redis
  SERVER_VERSION="$(cli "${SRC}" "${SRC_PW}" INFO server | tr -d '\r' | sed -n 's/^redis_version://p')"
fi
python3 - "${WORK}/manifest.json" "${DUMP}" "${SRC}" "${SERVER_NAME}" "${SERVER_VERSION}" "${KEYS}" <<'PY' || fail backup "manifest content"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["complete"] is True and m["dump"] == sys.argv[2] and m["source"] == sys.argv[3], m
assert m["provider"] == "volume" and m["checks"] == {"dumpExit": 0, "gzipTest": "ok", "endMarker": True}, m
assert m["stored"]["checksumAlgorithm"] == "SHA256" and m["stored"]["checksum"] == m["sha256"], m
info = m["dumpInfo"]
assert type(info.pop("rdbVersion")) is int, m
assert info == {"serverName": sys.argv[4], "serverVersion": sys.argv[5], "keys": int(sys.argv[6])}, m
PY
# a standard RDB file: the header, the end-of-file opcode nine bytes from the end, and the server's own check
on_volume "zcat /backup/rel-redis/${DUMP} > /tmp/dump.rdb && [ \"\$(head -c 5 /tmp/dump.rdb)\" = REDIS ] \
  && [ \"\$(tail -c 9 /tmp/dump.rdb | head -c 1 | od -An -tx1 | tr -d ' \n')\" = ff ]" \
  || fail backup "the dump is not an RDB file that ends with its end-of-file opcode and checksum"
CHECKER=redis-check-rdb
[ "${SERVER_NAME}" = redis ] || CHECKER=valkey-check-rdb
on_volume "zcat /backup/rel-redis/${DUMP} > /tmp/dump.rdb && ${CHECKER} /tmp/dump.rdb" > "${WORK}/check" 2>&1 \
  || { cat "${WORK}/check"; fail backup "${CHECKER} refused the dump"; }
grep -q 'RDB looks OK' "${WORK}/check" || { cat "${WORK}/check"; fail backup "${CHECKER} did not say the RDB is OK"; }
[ -z "$(on_volume 'ls -A /backup/rel-redis | grep partial || true')" ] || fail backup "a partial file was left"
pass "volume backup: standard RDB, manifest with the source's version and key count, no secret in the log"

echo "== restore into a second server"
restore "${DST}" "${DST_PW}" || { cat "${WORK}/out"; fail restore "restore exited non-zero"; }
tail -n 1 "${WORK}/out" | grep -q "^RESTORE COMPLETE dump=${DUMP} keys=${KEYS} dbs=0,3 functions=1$" \
  || { cat "${WORK}/out"; fail restore "last line: $(tail -n 1 "${WORK}/out")"; }
grep -q "bytes compressed" "${WORK}/out" || { cat "${WORK}/out"; fail restore "no line with the dump's compressed size"; }
GOT="$(fingerprint "${DST}" "${DST_PW}")"
[ "${GOT}" = "${WANT}" ] || fail restore "keys differ: want ${WANT}, got ${GOT}"
ttl_in_range() {  # name password db key limit-ms
  local ttl; ttl="$(cli "$1" "$2" -n "$3" PTTL "$4")"
  [ "${ttl}" -gt 0 ] && [ "${ttl}" -le "$5" ]
}
ttl_in_range "${DST}" "${DST_PW}" 0 ttl:long 86400000 || fail restore "ttl:long: $(cli "${DST}" "${DST_PW}" PTTL ttl:long) ms"
ttl_in_range "${DST}" "${DST_PW}" 3 other:ttl 7200000 || fail restore "other:ttl: $(cli "${DST}" "${DST_PW}" -n 3 PTTL other:ttl) ms"
SRC_TTL="$(cli "${SRC}" "${SRC_PW}" PTTL ttl:long)"  # read first: the target's, read later, cannot be more
[ "$(cli "${DST}" "${DST_PW}" PTTL ttl:long)" -le "${SRC_TTL}" ] \
  || fail restore "ttl:long lives longer on the target than on the source"
[ "$(cli "${DST}" "${DST_PW}" PTTL str:quote)" = -1 ] || fail restore "a key without a time to live got one"
[ "$(cli "${DST}" "${DST_PW}" EXISTS ttl:short)" = 0 ] || fail restore "an expired key was restored"
[ "$(cli "${DST}" "${DST_PW}" FCALL itest_hello 0 there)" = "hello there" ] || fail restore "the function library was not restored"
if [ "${HAS_JSON}" = true ]; then
  [ "$(cli "${DST}" "${DST_PW}" JSON.GET json:1 '$.a[2].b')" = '["c"]' ] || fail restore "the JSON key was not restored"
fi
pass "restore: ${KEYS} keys of every type equal in both databases, times to live kept, function library restored"

echo "== refusals"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail nonempty "restore over a non-empty server succeeded"; fi
grep -Eq 'RESTORE FAILED: the target already holds keys in db0 \([0-9]+\), db3 \(3\)' "${WORK}/out" \
  || { cat "${WORK}/out"; fail nonempty "wrong message"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail nonempty "the refused restore changed the target"
pass "non-empty target: refused"
if restore "${DST}" wrong-password; then cat "${WORK}/out"; fail target-login "restore with a wrong password succeeded"; fi
grep -q 'RESTORE FAILED: cannot connect to the target server' "${WORK}/out" || { cat "${WORK}/out"; fail target-login "wrong message"; }
pass "wrong target password: refused"
start_server "${REPLICA}" "${SERVER_IMAGE}" "${DST_PW}" --replicaof "${DST}" 6379 --masterauth "${DST_PW}"
wait_server "${REPLICA}" "${DST_PW}"
if restore "${REPLICA}" "${DST_PW}" -e RESTORE_ALLOW_NONEMPTY=true; then cat "${WORK}/out"; fail replica "restore into a replica succeeded"; fi
grep -q "RESTORE FAILED: the target ${REPLICA}:6379 is not a master (role:slave)" "${WORK}/out" \
  || { cat "${WORK}/out"; fail replica "wrong message"; }
pass "replica as the target: refused"
on_volume "cp /backup/rel-redis/${DUMP} /backup/keep.gz && printf x >> /backup/rel-redis/${DUMP}"
wipe "${DST}" "${DST_PW}"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail changed "a changed dump was restored"; fi
grep -Eq 'RESTORE FAILED: .*(manifest records|differs from its manifest|not a complete gzip)' "${WORK}/out" \
  || { cat "${WORK}/out"; fail changed "wrong message"; }
pass "changed dump: refused"
on_volume "head -c \$((\$(wc -c < /backup/keep.gz) - 200)) /backup/keep.gz > /backup/rel-redis/${DUMP}"
if restore "${DST}" "${DST_PW}"; then cat "${WORK}/out"; fail truncated "a truncated dump was restored"; fi
grep -q 'RESTORE FAILED: .* is not a complete gzip stream' "${WORK}/out" || { cat "${WORK}/out"; fail truncated "wrong message"; }
on_volume "mv /backup/keep.gz /backup/rel-redis/${DUMP}"
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${EMPTY}" ] || fail truncated "a refused restore wrote to the target"
pass "truncated dump: refused, target untouched"
# an RDB cut before its end, with no manifest: refused even with RESTORE_ALLOW_UNVERIFIED
on_volume "mkdir -p /backup/cut && zcat /backup/rel-redis/${DUMP} | head -c 300 | gzip -c > /backup/cut/redis-2026-01-01T00-00-00Z.rdb.gz"
if restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=cut -e RESTORE_DUMP=redis-2026-01-01T00-00-00Z.rdb.gz; then
  cat "${WORK}/out"; fail unverified "a dump without a manifest was restored"
fi
grep -q 'RESTORE FAILED: no readable manifest' "${WORK}/out" || { cat "${WORK}/out"; fail unverified "wrong message"; }
if restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=cut -e RESTORE_DUMP=redis-2026-01-01T00-00-00Z.rdb.gz -e RESTORE_ALLOW_UNVERIFIED=true; then
  cat "${WORK}/out"; fail unverified "a cut RDB was restored"
fi
grep -q "RESTORE FAILED: .* does not end with redis-cli's completion marker" "${WORK}/out" || { cat "${WORK}/out"; fail unverified "wrong message"; }
pass "dump without a manifest: refused; a cut RDB: refused with RESTORE_ALLOW_UNVERIFIED too"

echo "== RESTORE_FROM, RESTORE_DUMP with RESTORE_ALLOW_UNVERIFIED, RESTORE_ALLOW_NONEMPTY"
if restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=new-release; then cat "${WORK}/out"; fail from "restore found a backup in an empty folder"; fi
grep -q 'Other folders on the volume: cut, rel-redis' "${WORK}/out" || { cat "${WORK}/out"; fail from "no folder hint"; }
restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=new-release -e RESTORE_FROM=rel-redis || { cat "${WORK}/out"; fail from "RESTORE_FROM failed"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail from "keys differ after RESTORE_FROM"
pass "RESTORE_FROM: another folder's backup restored"
on_volume "mkdir -p /backup/plain && cp /backup/rel-redis/${DUMP} /backup/plain/"
wipe "${DST}" "${DST_PW}"
restore "${DST}" "${DST_PW}" -e BACKUP_PREFIX=plain -e RESTORE_DUMP="${DUMP}" -e RESTORE_ALLOW_UNVERIFIED=true \
  || { cat "${WORK}/out"; fail unverified "a complete dump without a manifest was not restored"; }
grep -q 'complete gzip, end marker present (no manifest)' "${WORK}/out" || { cat "${WORK}/out"; fail unverified "no check line"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail unverified "keys differ"
pass "RESTORE_DUMP with RESTORE_ALLOW_UNVERIFIED: a complete RDB without a manifest restored"
cli "${DST}" "${DST_PW}" SET str:quote changed > /dev/null
cli "${DST}" "${DST_PW}" DEL k:7 hash:1 > /dev/null
cli "${DST}" "${DST_PW}" RPUSH list:1 extra > /dev/null
cli "${DST}" "${DST_PW}" SET mine:kept "not in the dump" > /dev/null
cli "${DST}" "${DST_PW}" -n 5 SET mine:db5 "not in the dump" > /dev/null
[ "$(fingerprint "${DST}" "${DST_PW}")" != "${WANT}" ] || fail allow-nonempty "the control change did not change the fingerprint"
restore "${DST}" "${DST_PW}" -e RESTORE_ALLOW_NONEMPTY=true || { cat "${WORK}/out"; fail allow-nonempty "restore failed"; }
grep -q "RESTORE_ALLOW_NONEMPTY=true: keys in the dump replace the target's keys of the same name" "${WORK}/out" \
  || { cat "${WORK}/out"; fail allow-nonempty "no line that says what is replaced"; }
tail -n 1 "${WORK}/out" | grep -q "^RESTORE COMPLETE dump=${DUMP} keys=${KEYS} dbs=0,3 functions=1$" \
  || { cat "${WORK}/out"; fail allow-nonempty "last line: $(tail -n 1 "${WORK}/out")"; }
[ "$(cli "${DST}" "${DST_PW}" GET mine:kept)" = "not in the dump" ] || fail allow-nonempty "a key that is not in the dump was removed"
[ "$(cli "${DST}" "${DST_PW}" -n 5 GET mine:db5)" = "not in the dump" ] || fail allow-nonempty "a database that is not in the dump was changed"
cli "${DST}" "${DST_PW}" DEL mine:kept > /dev/null
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail allow-nonempty "keys differ after the replacing restore"
pass "RESTORE_ALLOW_NONEMPTY: dumped keys replaced, other keys kept"

echo "== Sentinel"
# DST is the master, REPLICA its replica; REDIS_HOST names the replica, so only Sentinel leads to the master
docker run -d --name "${SENTINEL}" --network "${NET}" --entrypoint sh "${SERVER_IMAGE}" -c \
  "printf 'port 26379\nrequirepass ${SENTINEL_PW}\nsentinel resolve-hostnames yes\nsentinel monitor mymaster ${DST} 6379 1\nsentinel auth-pass mymaster ${DST_PW}\n' > /tmp/sentinel.conf && exec redis-server /tmp/sentinel.conf --sentinel" > /dev/null
for _ in $(seq 1 30); do
  if docker exec -e REDISCLI_AUTH="${SENTINEL_PW}" "${SENTINEL}" redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster 2> /dev/null | grep -q 6379; then break; fi
  sleep 1
done
wipe "${DST}" "${DST_PW}"
cli "${DST}" "${DST_PW}" -n 5 DEL mine:db5 > /dev/null
BY_SENTINEL=(-e REDIS_SENTINEL_HOST="${SENTINEL}" -e REDIS_SENTINEL_PASSWORD="${SENTINEL_PW}")
if restore "${REPLICA}" "${DST_PW}" "${BY_SENTINEL[@]}" -e REDIS_MASTER_NAME=other; then cat "${WORK}/out"; fail sentinel "restore with an unknown master name succeeded"; fi
grep -q "RESTORE FAILED: Sentinel ${SENTINEL}:26379 knows no master named 'other'" "${WORK}/out" || { cat "${WORK}/out"; fail sentinel "wrong message (master name)"; }
if restore "${REPLICA}" "${DST_PW}" -e REDIS_SENTINEL_HOST="${SENTINEL}" -e REDIS_SENTINEL_PASSWORD=wrong; then cat "${WORK}/out"; fail sentinel "restore with a wrong Sentinel password succeeded"; fi
grep -q "RESTORE FAILED: cannot ask Sentinel ${SENTINEL}:26379 for the master" "${WORK}/out" || { cat "${WORK}/out"; fail sentinel "wrong message (password)"; }
restore "${REPLICA}" "${DST_PW}" "${BY_SENTINEL[@]}" || { cat "${WORK}/out"; fail sentinel "restore through Sentinel failed"; }
grep -Eq "^Sentinel ${SENTINEL}:26379 names [^ ]+:6379 as the master of mymaster$" "${WORK}/out" || { cat "${WORK}/out"; fail sentinel "no discovery line"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail sentinel "keys differ on the master"
for _ in $(seq 1 30); do
  if [ "$(fingerprint "${REPLICA}" "${DST_PW}")" = "${WANT}" ]; then break; fi
  sleep 1
done
[ "$(fingerprint "${REPLICA}" "${DST_PW}")" = "${WANT}" ] || fail sentinel "the replica did not receive the keys"
pass "Sentinel: master found and restored; its replica holds the same keys"
docker rm -f "${SENTINEL}" "${REPLICA}" > /dev/null

if [ -n "${OTHER_IMAGE}" ]; then
  echo "== the other kind of server: ${OTHER_IMAGE} (${OTHER_EXPECT})"
  case "${OTHER_EXPECT}" in
    restored)
      restore "${OTHER}" "${DST_PW}" || { cat "${WORK}/out"; fail other "restore into ${OTHER_IMAGE} failed"; }
      [ "$(fingerprint "${OTHER}" "${DST_PW}")" = "${WANT}" ] || fail other "keys differ in ${OTHER_IMAGE}"
      [ "$(cli "${OTHER}" "${DST_PW}" FCALL itest_hello 0 there)" = "hello there" ] || fail other "the function library was not restored"
      echo "evidence: $(tail -n 1 "${WORK}/out")"
      pass "dump of ${SERVER_IMAGE} into ${OTHER_IMAGE}: restored, keys equal"
      ;;
    refused)
      if restore "${OTHER}" "${DST_PW}"; then cat "${WORK}/out"; fail other "restore into ${OTHER_IMAGE} succeeded"; fi
      tail -n 1 "${WORK}/out" | grep -Eq '^RESTORE FAILED: [a-z]+-server [0-9.]+ cannot load the dump: its RDB format version is [0-9]+' \
        || { cat "${WORK}/out"; fail other "wrong message: $(tail -n 1 "${WORK}/out")"; }
      [ "$(total_keys "${OTHER}" "${DST_PW}")" = 0 ] || fail other "the refused restore wrote to ${OTHER_IMAGE}"
      echo "evidence: $(tail -n 1 "${WORK}/out")"
      pass "dump of ${SERVER_IMAGE} into ${OTHER_IMAGE}: refused, untouched"
      ;;
    *) fail other "OTHER_EXPECT must be restored or refused" ;;
  esac
fi

if [ -n "${OLDER_IMAGE}" ]; then
  echo "== a server with an older format: ${OLDER_IMAGE}"
  if restore "${OLDER}" "${DST_PW}"; then cat "${WORK}/out"; fail older "restore into ${OLDER_IMAGE} succeeded"; fi
  tail -n 1 "${WORK}/out" | grep -q "^RESTORE FAILED: the target (.*) does not read the payload format of .*: the target server is older than the dump's format" \
    || { cat "${WORK}/out"; fail older "wrong message: $(tail -n 1 "${WORK}/out")"; }
  [ "$(total_keys "${OLDER}" "${DST_PW}")" = 0 ] || fail older "the refused restore wrote to ${OLDER_IMAGE}"
  echo "evidence: $(tail -n 1 "${WORK}/out")"
  pass "older format: refused, untouched"
fi

echo "== inline retention, and a server that sends its RDB from disk"
sleep 1
cli "${SRC}" "${SRC_PW}" CONFIG SET repl-diskless-sync no > /dev/null
backup -e RETENTION_INLINE=true -e RETENTION_DRY_RUN=false -e RETENTION_KEEP_DAILY=1 -e RETENTION_KEEP_WEEKLY=0 \
  || { cat "${WORK}/out"; fail retention "backup with inline retention failed"; }
cli "${SRC}" "${SRC_PW}" CONFIG SET repl-diskless-sync yes > /dev/null
grep -q 'RESULT dryRun=false kept=1 deleted=1' "${WORK}/out" || { cat "${WORK}/out"; fail retention "wrong result line"; }
[ "$(on_volume 'ls /backup/rel-redis | grep -c "rdb.gz$"')" = 1 ] || fail retention "dumps left: $(on_volume 'ls /backup/rel-redis')"
[ "$(on_volume 'cd /backup/rel-redis && ls redis-*.rdb.gz')" != "${DUMP}" ] || fail retention "the older dump was kept, not the newer"
grep -q 'Volume usage:' "${WORK}/out" || fail retention "no volume usage line"
wipe "${DST}" "${DST_PW}"
restore "${DST}" "${DST_PW}" || { cat "${WORK}/out"; fail retention "restore of the second backup failed"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail retention "keys differ after the restore of the second backup"
pass "inline retention: older backup of the day deleted; the RDB sent from disk restores equal"

echo "== MinIO"
docker run --rm --network "${NET}" --entrypoint sh "${MC_IMAGE}" -c \
  "mc alias set it http://${MINIO}:9000 itest '${MINIO_PW}' > /dev/null && mc mb it/${BUCKET} > /dev/null" \
  || fail minio "cannot create the bucket"
S3=(-e BACKUP_PROVIDER=minio -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=redis/backups
    -e MINIO_ENDPOINT="http://${MINIO}:9000" -e MINIO_ACCESS_KEY=itest -e MINIO_SECRET_KEY="${MINIO_PW}")
backup "${S3[@]}" || { cat "${WORK}/out"; fail minio "backup exited non-zero"; }
grep -q 'Manifest written to s3://' "${WORK}/out" || { cat "${WORK}/out"; fail minio "no manifest line"; }
wipe "${DST}" "${DST_PW}"
restore "${DST}" "${DST_PW}" "${S3[@]}" || { cat "${WORK}/out"; fail minio "restore exited non-zero"; }
[ "$(fingerprint "${DST}" "${DST_PW}")" = "${WANT}" ] || fail minio "keys differ after the MinIO restore"
pass "MinIO: backup, manifest and restore"

echo "== Redis Cluster: per-master backup; restore refused"
# newer Redis servers refuse to start a cluster node with an open bus port until told the network is trusted
BUS_OPTION=""
if [ -n "$(cli "${SRC}" "${SRC_PW}" CONFIG GET cluster-bus-port-protected-mode)" ]; then
  BUS_OPTION="--cluster-bus-port-protected-mode no"
fi
for node in $(cluster_nodes); do
  # shellcheck disable=SC2086
  start_server "${node}" "${SERVER_IMAGE}" "${DST_PW}" --masterauth "${DST_PW}" --cluster-enabled yes ${BUS_OPTION}
done
for node in $(cluster_nodes); do wait_server "${node}" "${DST_PW}"; done
NODE_ADDRS=""
for node in $(cluster_nodes); do
  NODE_ADDRS="${NODE_ADDRS} $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${node}"):6379"
done
# shellcheck disable=SC2086
cli "replica-0.${CLUSTER_SUFFIX}" "${DST_PW}" --cluster create ${NODE_ADDRS} --cluster-replicas 1 --cluster-yes > "${WORK}/cluster" 2>&1 \
  || { cat "${WORK}/cluster"; fail cluster "cannot create the cluster"; }
for _ in $(seq 1 30); do
  if cli "replica-0.${CLUSTER_SUFFIX}" "${DST_PW}" CLUSTER INFO | grep -q 'cluster_state:ok'; then break; fi
  sleep 1
done
for i in $(seq 1 60); do cli "replica-0.${CLUSTER_SUFFIX}" "${DST_PW}" -c SET "ck:${i}" "${i}" > /dev/null; done
CLUSTER=(-e REDIS_HOST="replica-0.${CLUSTER_SUFFIX}" -e REDIS_PASSWORD="${DST_PW}" -e NUM_PRIMARIES=3
         -e REDIS_WORKLOAD_NAME="${CLUSTER_WORKLOAD}" -e CPLN_GVC=itest -e CPLN_LOCATION=//location/aws-us-east-1)
if backup "${CLUSTER[@]}"; then cat "${WORK}/out"; fail cluster "a cluster backup to a volume succeeded"; fi
grep -q 'Unsupported BACKUP_PROVIDER for a Redis Cluster' "${WORK}/out" || { cat "${WORK}/out"; fail cluster "wrong message (provider)"; }
# the aws provider, pointed at Silo
backup "${CLUSTER[@]}" -e BACKUP_PROVIDER=aws -e BACKUP_BUCKET="${BUCKET}" -e BACKUP_PREFIX=cluster/backups \
  -e AWS_ENDPOINT_URL="http://${MINIO}:9000" -e AWS_ACCESS_KEY_ID=itest -e AWS_SECRET_ACCESS_KEY="${MINIO_PW}" -e AWS_REGION=us-east-1 \
  || { cat "${WORK}/out"; fail cluster "cluster backup exited non-zero"; }
grep -q 'Cluster backup complete — 3/3 master nodes backed up' "${WORK}/out" || { cat "${WORK}/out"; fail cluster "no completion line"; }
if grep -qF "${DST_PW}" "${WORK}/out"; then fail cluster "the password is in the job's output"; fi
docker run --rm --network "${NET}" --entrypoint sh -e AWS_ENDPOINT_URL="http://${MINIO}:9000" -e AWS_ACCESS_KEY_ID=itest \
  -e AWS_SECRET_ACCESS_KEY="${MINIO_PW}" -e AWS_REGION=us-east-1 "${IMAGE}" -c "
    set -e; mkdir /tmp/c; aws s3 cp --only-show-errors --recursive s3://${BUCKET}/cluster/backups/ /tmp/c/
    ls /tmp/c | grep -c 'redis-.*-node-[0-5]\.rdb\.gz\$'
    for f in /tmp/c/*.rdb.gz; do zcat \"\${f}\" > /tmp/node.rdb; redis-check-rdb /tmp/node.rdb | sed -n 's/.* \([0-9]*\) keys read/\1/p'; done" \
  > "${WORK}/cluster-files" 2> "${WORK}/cluster-files.err" \
  || { cat "${WORK}/cluster-files" "${WORK}/cluster-files.err"; fail cluster "cannot read the stored files"; }
[ "$(head -n 1 "${WORK}/cluster-files")" = 3 ] || { cat "${WORK}/cluster-files"; fail cluster "not three per-master files"; }
[ "$(tail -n 3 "${WORK}/cluster-files" | awk '{n += $1} END {print n + 0}')" = 60 ] \
  || { cat "${WORK}/cluster-files"; fail cluster "the three files do not hold the cluster's 60 keys"; }
pass "Redis Cluster: one RDB per master (3 files, 60 keys); a volume is refused"
if restore "replica-0.${CLUSTER_SUFFIX}" "${DST_PW}" -e RESTORE_ALLOW_NONEMPTY=true; then cat "${WORK}/out"; fail cluster-restore "restore into a cluster node succeeded"; fi
grep -q "RESTORE FAILED: the target replica-0.${CLUSTER_SUFFIX}:6379 is a Redis Cluster node (cluster_enabled:1)" "${WORK}/out" \
  || { cat "${WORK}/out"; fail cluster-restore "wrong message"; }
pass "Redis Cluster node as the target: refused"

echo "ALL PASSED (${PASSED}) for ${SERVER_IMAGE}"
