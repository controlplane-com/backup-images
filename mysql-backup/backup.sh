#!/usr/bin/env bash
# Verified backup of one MySQL or MariaDB database: the server's own dump client
# through the shared backup-stream, which compresses, verifies and stores the dump
# and writes its manifest (see /usr/local/bin/backup-stream for the providers and
# the volume shape).
#
# The dump holds the database named by MYSQL_DATABASE: its tables, views, triggers,
# stored routines and events, in one consistent snapshot (InnoDB). It holds no user
# accounts and no grants.
set -euo pipefail

echo "Starting MySQL backup job"

: "${MYSQL_HOST:?Missing MYSQL_HOST}"
: "${MYSQL_PORT:=3306}"
: "${MYSQL_ROOT_PASSWORD:?Missing MYSQL_ROOT_PASSWORD}"
# Dump the CONFIGURED database, not a hardcoded name
: "${MYSQL_DATABASE:?MYSQL_DATABASE must be set (the database to back up)}"

export MYSQL_PWD="${MYSQL_ROOT_PASSWORD}"

# Which server is it? Ask with MySQL's client, then with MariaDB's: MySQL's cannot log
# in to MariaDB (it no longer carries mysql_native_password).
probe() {
  "$1" --host="${MYSQL_HOST}" --port="${MYSQL_PORT}" --user=root \
    --connect-timeout=15 --batch --skip-column-names -e 'SELECT VERSION()'
}
if ! version="$(probe /opt/mysql/usr/bin/mysql 2>/tmp/probe-mysql.err)" \
  && ! version="$(probe mariadb 2>/tmp/probe-mariadb.err)"; then
  echo "Backup FAILED: cannot connect to ${MYSQL_HOST}:${MYSQL_PORT} as root" >&2
  echo "  mysql client: $(tail -n 1 /tmp/probe-mysql.err)" >&2
  echo "  mariadb client: $(tail -n 1 /tmp/probe-mariadb.err)" >&2
  exit 1
fi
echo "Server version: ${version}"

case "${version}" in
  *MariaDB*)
    tool=mariadb-dump
    dump=(mariadb-dump)
    ;;
  *)
    tool=mysqldump
    # GTIDs and column statistics belong to the source server, not to a restore
    dump=(/opt/mysql/usr/bin/mysqldump --set-gtid-purged=OFF --column-statistics=0)
    ;;
esac

exec backup-stream --tool "${tool}" --source "${MYSQL_HOST}" \
  --secret-env MYSQL_PWD --secret-env MYSQL_ROOT_PASSWORD --secret-env MYSQL_PASSWORD -- \
  "${dump[@]}" \
    --host="${MYSQL_HOST}" \
    --port="${MYSQL_PORT}" \
    --user=root \
    --single-transaction \
    --routines \
    --events \
    --hex-blob \
    --databases "${MYSQL_DATABASE}"
