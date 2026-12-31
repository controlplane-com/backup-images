#!/usr/bin/env bash
# Verified Postgres backup: pg_dumpall through the shared backup-stream, which
# compresses, verifies and stores the dump and writes its manifest (see
# /usr/local/bin/backup-stream for the providers and the volume shape).
set -euo pipefail

echo "Starting Postgres backup job"

# Validate required Postgres variables
: "${PG_HOST:?Missing PG_HOST}"
: "${PG_PORT:?Missing PG_PORT}"
: "${PG_USER:=root}"
: "${PG_PASSWORD:?Missing PG_PASSWORD}"

export PGPASSWORD="${PG_PASSWORD}"

exec backup-stream --tool pg_dumpall --source "${PG_HOST}" --secret-env PGPASSWORD --secret-env PG_PASSWORD -- \
  pg_dumpall \
    --host="${PG_HOST}" \
    --port="${PG_PORT}" \
    --username="${PG_USER}"
