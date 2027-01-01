#!/usr/bin/env bash
# Verified backup of a MongoDB server: `mongodump --archive` through the shared
# backup-stream, which compresses, verifies and stores the dump and writes its
# manifest (see /usr/local/bin/backup-stream for the providers and the volume shape).
#
# The dump holds every database (or the one named by MONGO_DB), their indexes, and
# the users and roles of the server. It is a standard mongodump archive, gzip
# compressed, named mongo-<UTC stamp>.archive.gz.
#
# Connection: MONGO_HOST [MONGO_PORT] [MONGO_USER MONGO_PASSWORD] [MONGO_RS], or
# MONGO_URI (takes precedence). The password reaches mongodump in a private options
# file, never on a command line.
set -euo pipefail

echo "Starting MongoDB backup job"

CONN_DIR="$(mktemp -d)"
chmod 700 "${CONN_DIR}"
trap 'rm -rf "${CONN_DIR}"' EXIT

# line 1: the host the manifest records; the rest: mongodump's connection options
CONN_TEXT="$(mongo-conn --config "${CONN_DIR}/tool.yaml")"
mapfile -t CONN <<< "${CONN_TEXT}"
SOURCE="${CONN[0]}"
CONN=("${CONN[@]:1}")

DB=()
if [ -n "${MONGO_DB:-}" ]; then DB=(--db "${MONGO_DB}"); fi

backup-stream --tool mongodump --source "${SOURCE}" \
  --secret-env MONGO_PASSWORD --secret-env MONGO_URI -- \
  mongodump --config "${CONN_DIR}/tool.yaml" "${CONN[@]}" \
    --readPreference secondaryPreferred "${DB[@]}" --archive
