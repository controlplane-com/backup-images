# Redis and Valkey backup and restore on the shared backup library.
#
# The base image is the Redis server release this image can restore into: it carries
# redis-cli (which takes the dump), redis-server and its bundled modules (which load
# the dump for a restore) and redis-check-rdb. valkey-server comes from the Valkey
# image, for a restore into a Valkey server. Both are Debian trixie.
ARG REDIS_IMAGE_TAG=8.12.2
ARG VALKEY_IMAGE_TAG=8.1.13

FROM valkey/valkey:${VALKEY_IMAGE_TAG} AS valkey

FROM redis:${REDIS_IMAGE_TAG}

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
 && rm -rf /var/lib/apt/lists/*

COPY --from=valkey /usr/local/bin/valkey-server /usr/local/bin/valkey-server
RUN ln -s valkey-server /usr/local/bin/valkey-check-rdb \
 && redis-cli --version \
 && redis-server --version \
 && redis-check-rdb --version \
 && valkey-server --version \
 && valkey-check-rdb --version

# The shared backup library and its entrypoints come from the repo's lib/ folder,
# passed as the named build context `lib` (--build-context lib=lib).
ENV BACKUP_ENGINE=redis
COPY --from=lib dbbackup /usr/local/lib/dbbackup/dbbackup
COPY --from=lib bin/ /usr/local/bin/
COPY lib/redisbackup /usr/local/lib/redisbackup/redisbackup
COPY backup.sh /usr/local/bin/backup.sh
COPY bin/ /usr/local/bin/
RUN chmod 0755 /usr/local/bin/backup.sh /usr/local/bin/backup-stream /usr/local/bin/backup-verify \
      /usr/local/bin/backup-finalize /usr/local/bin/backup-cleanup /usr/local/bin/restore \
      /usr/local/bin/redis-source /usr/local/bin/redis-rdb-dump \
 && chmod -R a+rX /usr/local/lib/redisbackup /usr/local/lib/dbbackup \
 && python3 -c 'from awscrt import checksums; checksums.crc64nvme(b"x")'

WORKDIR /
ENTRYPOINT ["/usr/local/bin/backup.sh"]
CMD []
