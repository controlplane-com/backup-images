#!/usr/bin/env bash
# Verified Postgres backup:
#   pg_dumpall | gzip -c | backup-verify | upload   (one pass, nothing on local disk)
# then backup-finalize reads the stored object's metadata, compares it with the
# stream's digests and writes <dump>.manifest.json. A dump without a manifest is
# not a backup: every failure exits non-zero and writes no manifest.
set -euo pipefail

export HOME="${HOME:-/tmp}"

echo "Starting Postgres backup job"

# Validate required Postgres variables
: "${PG_HOST:?Missing PG_HOST}"
: "${PG_PORT:?Missing PG_PORT}"
: "${PG_USER:=root}"
: "${PG_PASSWORD:?Missing PG_PASSWORD}"

# Validate backup variables
: "${BACKUP_PROVIDER:?Missing BACKUP_PROVIDER (aws|gcp|minio)}"
: "${BACKUP_BUCKET:?Missing BACKUP_BUCKET}"
: "${BACKUP_PREFIX:?Missing BACKUP_PREFIX}"

# Normalize provider
BACKUP_PROVIDER="$(echo "${BACKUP_PROVIDER}" | tr '[:upper:]' '[:lower:]')"
export BACKUP_PROVIDER

# Sanitize BACKUP_PREFIX (remove trailing slash)
BACKUP_PREFIX="${BACKUP_PREFIX%/}"

# One clock read: the filename stamp and the manifest timestamp are the same instant
STARTED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
FILENAME="postgres-${STARTED_AT//:/-}.sql.gz"
KEY="${BACKUP_PREFIX}/${FILENAME}"

WORKDIR="$(mktemp -d)"
DIGEST="${WORKDIR}/digest.json"
cleanup() {
  unset PGPASSWORD
  rm -rf "${WORKDIR}"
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
  *)
    echo "Unsupported BACKUP_PROVIDER: ${BACKUP_PROVIDER}" >&2
    exit 1
    ;;
esac

export PGPASSWORD="${PG_PASSWORD}"

echo "Running pg_dumpall against ${PG_HOST}:${PG_PORT}" >&2
echo "Uploading to ${BACKUP_PROVIDER}://${BACKUP_BUCKET}/${KEY}"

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

backup-finalize \
  --digest "${DIGEST}" \
  --key "${KEY}" \
  --timestamp "${STARTED_AT}" \
  --source "${PG_HOST}" \
  --pg-dumpall-exit "${rc[0]}" \
|| { echo "Backup FAILED: no manifest written; ${KEY} is not a backup" >&2; exit 1; }

echo "Backup completed successfully"
echo "Stored at ${BACKUP_PROVIDER}://${BACKUP_BUCKET}/${KEY}"
