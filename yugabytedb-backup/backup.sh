#!/usr/bin/env bash
# One logical backup of a YugabyteDB cluster's YSQL side: ysql_dumpall (roles
# plus every database), gzipped, streamed to S3 or GCS. Restore with
# `ysqlsh -f` (see the template README). YCQL data is NOT included.
set -euo pipefail

export HOME="${HOME:-/tmp}"

: "${YSQL_HOST:?Missing YSQL_HOST}"
: "${YSQL_PORT:=5433}"
: "${YSQL_USER:=yugabyte}"
: "${PGPASSWORD:?Missing PGPASSWORD}"
: "${BACKUP_PROVIDER:?Missing BACKUP_PROVIDER (aws|gcp)}"
: "${BACKUP_BUCKET:?Missing BACKUP_BUCKET}"
: "${BACKUP_PREFIX:?Missing BACKUP_PREFIX}"
export PGPASSWORD

BACKUP_PROVIDER="$(echo "${BACKUP_PROVIDER}" | tr '[:upper:]' '[:lower:]')"
BACKUP_PREFIX="${BACKUP_PREFIX%/}"
TIMESTAMP="$(date -u +"%Y-%m-%dT%H-%M-%SZ")"
FILENAME="yugabytedb-${TIMESTAMP}.sql.gz"
DUMPALL=/home/yugabyte/postgres/bin/ysql_dumpall

case "${BACKUP_PROVIDER}" in
  aws)
    : "${AWS_REGION:?Missing AWS_REGION}"
    export AWS_REGION
    DEST="s3://${BACKUP_BUCKET}/${BACKUP_PREFIX}/${FILENAME}"
    upload() { aws s3 cp --only-show-errors - "$1"; }
    rename() { aws s3 mv --only-show-errors "$1" "$2"; }
    remove() { aws s3 rm --only-show-errors "$1"; }
    ;;
  gcp)
    DEST="gs://${BACKUP_BUCKET}/${BACKUP_PREFIX}/${FILENAME}"
    upload() { gsutil -q cp - "$1"; }
    rename() { gsutil -q mv "$1" "$2"; }
    remove() { gsutil -q rm "$1"; }
    ;;
  *)
    echo "[ERROR] Unsupported BACKUP_PROVIDER: ${BACKUP_PROVIDER} (aws or gcp)" >&2
    exit 1
    ;;
esac

echo "[INFO] Starting YugabyteDB backup: ysql_dumpall from ${YSQL_HOST}:${YSQL_PORT} as ${YSQL_USER}"

# Stream to a .partial object and rename it only after the whole pipeline
# succeeded: an upload from stdin completes even when the dump dies half-way,
# and a truncated dump under a normal name would look like a good backup.
PARTIAL="${DEST}.partial"
if ! "${DUMPALL}" --host="${YSQL_HOST}" --port="${YSQL_PORT}" --username="${YSQL_USER}" --no-password \
     | gzip | upload "${PARTIAL}"; then
  echo "[ERROR] Backup FAILED; removing the partial upload ${PARTIAL}" >&2
  remove "${PARTIAL}" >/dev/null 2>&1 || true
  exit 1
fi
rename "${PARTIAL}" "${DEST}"

echo "[INFO] Backup completed: ${DEST}"
