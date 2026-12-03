# ysql_dumpall must come from the SAME YugabyteDB release as the server: pg_dump
# does not understand YugabyteDB DDL (tablegroups, SPLIT INTO, colocation), and
# dumps from 2025.2.7+ open with \restrict, which only a matching or newer
# ysqlsh replays. So the image is the server image plus the cloud CLIs, and its
# tag tracks the database release.
ARG YB_VERSION=2025.2.9.1-b3
FROM yugabytedb/yugabyte:${YB_VERSION}

ARG TARGETARCH

# AWS CLI v2 (the bundled s3cmd cannot use Control Plane's workload identity)
# and google-cloud-cli for gsutil, the same CLIs postgres-backup uses.
RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) AWS_ARCH=x86_64 ;; \
      arm64) AWS_ARCH=aarch64 ;; \
      *) echo "unsupported arch ${TARGETARCH}"; exit 1 ;; \
    esac; \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip" -o /tmp/awscliv2.zip; \
    cd /tmp && unzip -q awscliv2.zip; \
    /tmp/aws/install -i /usr/local/aws-cli -b /usr/local/bin; \
    rm -rf /tmp/aws /tmp/awscliv2.zip; \
    aws --version

RUN set -eux; \
    printf '%s\n' '[google-cloud-cli]' 'name=Google Cloud CLI' \
      'baseurl=https://packages.cloud.google.com/yum/repos/cloud-sdk-el8-$basearch' \
      'enabled=1' 'gpgcheck=1' 'repo_gpgcheck=0' \
      'gpgkey=https://packages.cloud.google.com/yum/doc/rpm-package-key.gpg' \
      > /etc/yum.repos.d/google-cloud-sdk.repo; \
    dnf install -y google-cloud-cli; \
    dnf clean all; rm -rf /var/cache/dnf; \
    gcloud --version | head -1; \
    gsutil version

COPY backup.sh /usr/local/bin/backup.sh
RUN chmod +x /usr/local/bin/backup.sh && /home/yugabyte/postgres/bin/ysql_dumpall --version

ENTRYPOINT ["/usr/local/bin/backup.sh"]
