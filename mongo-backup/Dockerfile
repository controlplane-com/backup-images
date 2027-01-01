# MongoDB backup and restore: MongoDB Database Tools (mongodump, mongorestore) on the
# shared backup library. The tools are versioned apart from the server; one release
# serves every supported server series (100.20.x: MongoDB 4.4 through 9.0). They are
# the same package in each of MongoDB's apt repositories, and the 8.0 repository is
# the newest whose signing key MongoDB publishes at pgp.mongodb.com.
FROM debian:trixie-slim

ARG MONGO_TOOLS_VERSION=100.20.1

RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends \
    awscli \
    ca-certificates \
    curl \
    gnupg \
    python3-awscrt \
    python3-pymongo \
 && curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
    | gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
    > /etc/apt/sources.list.d/google-cloud-sdk.list \
 && curl -fsSL https://pgp.mongodb.com/server-8.0.asc \
    | gpg --dearmor -o /usr/share/keyrings/mongodb-server-8.0.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg] https://repo.mongodb.org/apt/debian trixie/mongodb-org/8.0 main" \
    > /etc/apt/sources.list.d/mongodb-org.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
    google-cloud-cli \
    "mongodb-database-tools=${MONGO_TOOLS_VERSION}" \
 && rm -rf /etc/apt/sources.list.d/mongodb-org.list /var/lib/apt/lists/* \
 && mongodump --version \
 && mongorestore --version

# The shared backup library and its entrypoints come from the repo's lib/ folder,
# passed as the named build context `lib` (--build-context lib=lib).
ENV BACKUP_ENGINE=mongo
COPY --from=lib dbbackup /usr/local/lib/dbbackup/dbbackup
COPY --from=lib bin/ /usr/local/bin/
COPY lib/mongobackup /usr/local/lib/mongobackup/mongobackup
COPY backup.sh /usr/local/bin/backup.sh
COPY bin/ /usr/local/bin/
RUN chmod 0755 /usr/local/bin/backup.sh /usr/local/bin/backup-stream /usr/local/bin/backup-verify \
      /usr/local/bin/backup-finalize /usr/local/bin/backup-cleanup /usr/local/bin/restore \
      /usr/local/bin/mongo-conn \
 && chmod -R a+rX /usr/local/lib/mongobackup /usr/local/lib/dbbackup \
 && python3 -c 'from awscrt import checksums; checksums.crc64nvme(b"x"); import pymongo'

ENTRYPOINT ["/usr/local/bin/backup.sh"]
