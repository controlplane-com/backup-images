#!/usr/bin/env bash
# Verified backup of a Redis or Valkey server: `redis-cli --rdb` through the shared
# backup-stream, which compresses, verifies and stores the dump and writes its
# manifest (see /usr/local/bin/backup-stream for the providers and the volume shape).
#
# The dump is the server's RDB snapshot: every database with its keys and their
# expiry times, and the function libraries. It is a standard RDB file, gzip
# compressed, named redis-<UTC stamp>.rdb.gz. The server at REDIS_HOST may be a
# master or a replica.
#
# Connection: REDIS_HOST [REDIS_PORT] [REDIS_PASSWORD]. The password reaches
# redis-cli in REDISCLI_AUTH, never on a command line.
#
# A Redis Cluster node (cluster_enabled:1) is backed up by the earlier per-master
# path at the end of this file: one redis-<stamp>-node-<i>.rdb.gz per master, to aws
# or gcp, with no verification, manifest or retention.
set -euo pipefail

echo "Starting Redis backup job"

: "${REDIS_HOST:?Missing REDIS_HOST}"
REDIS_PORT="${REDIS_PORT:-6379}"
export REDIS_PORT
if [ -n "${REDIS_PASSWORD:-}" ]; then
  export REDISCLI_AUTH="${REDIS_PASSWORD}"
fi

INFO_DIR="$(mktemp -d)"
trap 'rm -rf "${INFO_DIR}"' EXIT

cluster_backup() {
  local provider timestamp location total_nodes backed_up i node_host role filename
  provider="$(echo "${BACKUP_PROVIDER:-}" | tr '[:upper:]' '[:lower:]')"
  case "${provider}" in
    aws|gcp) ;;
    *) echo "[ERROR] Unsupported BACKUP_PROVIDER for a Redis Cluster: ${BACKUP_PROVIDER:-} (aws|gcp)" >&2; exit 1 ;;
  esac
  : "${BACKUP_BUCKET:?Missing BACKUP_BUCKET}"
  : "${BACKUP_PREFIX:?Missing BACKUP_PREFIX}"
  if [ -z "${NUM_PRIMARIES:-}" ]; then
    echo "[ERROR] NUM_PRIMARIES must be set for cluster mode" >&2
    exit 1
  fi
  if [ -z "${REDIS_WORKLOAD_NAME:-}" ] || [ -z "${CPLN_GVC:-}" ] || [ -z "${CPLN_LOCATION:-}" ]; then
    echo "[ERROR] REDIS_WORKLOAD_NAME, CPLN_GVC, and CPLN_LOCATION must be set for cluster mode" >&2
    exit 1
  fi

  upload() {  # file name
    if [ "${provider}" = "gcp" ]; then
      gsutil cp "$1" "gs://${BACKUP_BUCKET}/${BACKUP_PREFIX}/$2"
    else
      aws s3 cp "$1" "s3://${BACKUP_BUCKET}/${BACKUP_PREFIX}/$2"
    fi
  }

  timestamp="$(date -u +"%Y-%m-%dT%H-%M-%SZ")"
  location="${CPLN_LOCATION##*/}"
  total_nodes=$(( NUM_PRIMARIES * 2 ))
  backed_up=0

  echo "[INFO] Cluster mode detected — backing up all master nodes (${timestamp})"
  echo "[INFO] Scanning ${total_nodes} nodes for masters (pattern: replica-{0..$(( total_nodes - 1 ))}.${REDIS_WORKLOAD_NAME}.${location}.${CPLN_GVC}.cpln.local)"

  for i in $(seq 0 $(( total_nodes - 1 ))); do
    node_host="replica-${i}.${REDIS_WORKLOAD_NAME}.${location}.${CPLN_GVC}.cpln.local"

    role=$(redis-cli -h "${node_host}" -p "${REDIS_PORT}" INFO replication 2>/dev/null \
      | grep "^role:" | tr -d '[:space:]' | cut -d: -f2 || echo "unknown")

    if [ "${role}" != "master" ]; then
      echo "[INFO] Node ${i} is ${role}, skipping"
      continue
    fi

    filename="redis-${timestamp}-node-${i}.rdb.gz"
    echo "[INFO] Dumping master node ${i}: ${node_host}:${REDIS_PORT}"

    redis-cli -h "${node_host}" -p "${REDIS_PORT}" --rdb "${INFO_DIR}/dump-${i}.rdb"
    gzip "${INFO_DIR}/dump-${i}.rdb"
    upload "${INFO_DIR}/dump-${i}.rdb.gz" "${filename}"
    rm -f "${INFO_DIR}/dump-${i}.rdb.gz"
    echo "[INFO] Backup completed: ${filename}"
    backed_up=$(( backed_up + 1 ))
  done

  echo "[INFO] Cluster backup complete — ${backed_up}/${NUM_PRIMARIES} master nodes backed up"
}

# `standalone`, or `cluster` for a Redis Cluster node; writes what the manifest
# records about the source (its kind, version and key count)
MODE="$(redis-source --dump-info "${INFO_DIR}/dump-info.json")"

if [ "${MODE}" = "cluster" ]; then
  cluster_backup
  exit 0
fi

backup-stream --tool redis-cli --source "${REDIS_HOST}" \
  --secret-env REDIS_PASSWORD --secret-env REDISCLI_AUTH \
  --dump-info "${INFO_DIR}/dump-info.json" -- \
  redis-rdb-dump -h "${REDIS_HOST}" -p "${REDIS_PORT}"
