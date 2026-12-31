# Major version per tag: 18.x.y image tags build the default; other majors pass the
# server image through the publish workflow's build_args input, e.g.
#   17.x.y: PG_IMAGE_TAG=17.12-trixie
#   19.x.y: PG_IMAGE_TAG=19.0-trixie
# variants.json lists the base tag per major for the PR test workflow; keep its
# pg18 entry equal to the default below.
ARG PG_IMAGE_TAG=18.7-trixie
FROM postgres:${PG_IMAGE_TAG}

RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends \
    awscli \
    ca-certificates \
    curl \
    gnupg \
    python3-awscrt \
 && curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
    | gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
    > /etc/apt/sources.list.d/google-cloud-sdk.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends google-cloud-cli \
 && rm -rf /var/lib/apt/lists/* \
 # gosu is only used by the upstream server entrypoint, which this image replaces
 && rm -f /usr/local/bin/gosu

# The shared backup library and its entrypoints come from the repo's lib/ folder,
# passed as the named build context `lib` (--build-context lib=lib):
#   backup-stream: dump | gzip | verify | store; backup-verify: stream filter;
#   backup-finalize: stored-object check + manifest; backup-cleanup: retention
#   entrypoint (the cleanup cron sets it as `command`)
# restore replays a verified dump (the restore cron sets it as `command`).
ENV BACKUP_ENGINE=postgres
COPY --from=lib dbbackup /usr/local/lib/dbbackup/dbbackup
COPY --from=lib bin/ /usr/local/bin/
COPY lib/pgbackup /usr/local/lib/pgbackup/pgbackup
COPY backup.sh /usr/local/bin/backup.sh
COPY bin/restore /usr/local/bin/
RUN chmod 0755 /usr/local/bin/backup.sh /usr/local/bin/backup-stream /usr/local/bin/backup-verify \
      /usr/local/bin/backup-finalize /usr/local/bin/backup-cleanup /usr/local/bin/restore \
 && chmod -R a+rX /usr/local/lib/pgbackup /usr/local/lib/dbbackup \
 && python3 -c 'from awscrt import checksums; checksums.crc64nvme(b"x")'

ENTRYPOINT ["/usr/local/bin/backup.sh"]
