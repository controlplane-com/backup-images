# One image for MySQL and MariaDB servers. It carries both dump clients, because
# each vendor's client is the one that dumps its own server correctly:
#   MySQL's mysqldump / mysql (from MySQL's apt repository, series MYSQL_SERIES),
#     unpacked under /opt/mysql so it does not conflict with the MariaDB packages;
#   Debian's mariadb-dump / mariadb.
# backup.sh and restore ask the server which it is and pick the client.
FROM debian:trixie-slim

ARG MYSQL_SERIES=mysql-9.7-lts

RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends \
    awscli \
    ca-certificates \
    curl \
    gnupg \
    mariadb-client \
    python3-awscrt \
 && curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
    | gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
    > /etc/apt/sources.list.d/google-cloud-sdk.list \
 && for key in RPM-GPG-KEY-mysql-2025 RPM-GPG-KEY-mysql-2023; do \
      curl -fsSL "https://repo.mysql.com/${key}" | gpg --dearmor >> /usr/share/keyrings/mysql.gpg; \
    done \
 && echo "deb [signed-by=/usr/share/keyrings/mysql.gpg] https://repo.mysql.com/apt/debian trixie ${MYSQL_SERIES}" \
    > /etc/apt/sources.list.d/mysql.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends google-cloud-cli \
 && mkdir -p /tmp/mysql-debs /opt/mysql \
 && cd /tmp/mysql-debs \
 && apt-get download mysql-community-client-core mysql-community-client \
 && for deb in *.deb; do dpkg-deb -x "${deb}" /opt/mysql; done \
 && cd / \
 && rm -rf /tmp/mysql-debs /etc/apt/sources.list.d/mysql.list /var/lib/apt/lists/* \
 && /opt/mysql/usr/bin/mysqldump --version \
 && /opt/mysql/usr/bin/mysql --version \
 && mariadb-dump --version

# The shared backup library and its entrypoints come from the repo's lib/ folder,
# passed as the named build context `lib` (--build-context lib=lib).
ENV BACKUP_ENGINE=mysql
COPY --from=lib dbbackup /usr/local/lib/dbbackup/dbbackup
COPY --from=lib bin/ /usr/local/bin/
COPY lib/mybackup /usr/local/lib/mybackup/mybackup
COPY backup.sh /usr/local/bin/backup.sh
COPY bin/restore /usr/local/bin/
RUN chmod 0755 /usr/local/bin/backup.sh /usr/local/bin/backup-stream /usr/local/bin/backup-verify \
      /usr/local/bin/backup-finalize /usr/local/bin/backup-cleanup /usr/local/bin/restore \
 && chmod -R a+rX /usr/local/lib/mybackup /usr/local/lib/dbbackup \
 && python3 -c 'from awscrt import checksums; checksums.crc64nvme(b"x")'

ENTRYPOINT ["/usr/local/bin/backup.sh"]
