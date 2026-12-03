# Control Plane Backup Images

This repository contains the source code for the database backup Docker images used in the [Control Plane Templates Catalog](https://docs.controlplane.com/template-catalog).

Built images are published to the GitHub Container Registry under `ghcr.io/controlplane-com/backup-images`.

---

## Images

| Image | Base | Tool |
|---|---|---|
| `mysql-backup` | `mysql:8-debian` | `mysqldump` |
| `mongo-backup` | `mongo:7-jammy` | `mongodump` |
| `postgres-backup` | `postgres:18` | `pg_dumpall` |
| `redis-backup` | `redis:7-bookworm` | `redis-cli --rdb` |
| `tidb-backup` | `debian:bookworm-slim` | TiDB BR |
| `yugabytedb-backup` | `yugabytedb/yugabyte` | `ysql_dumpall` |

> **Manticore Search:** The backup source code for Manticore Search is maintained in a separate repository at [github.com/controlplane-com/manticore-orchestrator](https://github.com/controlplane-com/manticore-orchestrator).

Each image runs a single backup on container start and exits. They are intended to be run as cron jobs or one-shot workloads within Control Plane.

### Image Versioning

- **MySQL, MongoDB, Redis** — versioned independently of the database version, starting at `1.0` and incremented sequentially (e.g., `1.0`, `1.1`, `1.2`).
- **PostgreSQL** — image versions are tied to the major PostgreSQL version. The minor version increments independently. For example, `17.1.0` targets `postgres:17` and `18.1.0` targets `postgres:18`.
- **TiDB** — image versions match the TiDB release. For example, `8.5.3` corresponds to `pingcap/tidb:8.5.3`.
- **YugabyteDB** — image versions match the YugabyteDB release without the build suffix. For example, `2025.2.9.1` is built `FROM yugabytedb/yugabyte:2025.2.9.1-b3` (`ysql_dumpall` must match the server release).

---

## Cloud Storage Providers

All images support backing up to either AWS S3 or Google Cloud Storage. The target is controlled by the `BACKUP_PROVIDER` environment variable.

Cloud credentials must be available at runtime — either via workload identity (recommended) or by injecting the appropriate environment variables (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` for AWS, or `GOOGLE_APPLICATION_CREDENTIALS` for GCP).

`postgres-backup` additionally supports `BACKUP_PROVIDER=minio` for self-hosted, S3-compatible MinIO targets. See the PostgreSQL section below.

---

## Environment Variables

### Common (all images)

| Variable | Description |
|---|---|
| `BACKUP_PROVIDER` | `aws` or `gcp` |
| `BACKUP_BUCKET` | Bucket name |
| `BACKUP_PREFIX` | Path prefix within the bucket |

### MySQL

| Variable | Description |
|---|---|
| `MYSQL_HOST` | Database host |
| `MYSQL_PORT` | Database port |
| `MYSQL_ROOT_PASSWORD` | Root password |

### MongoDB

| Variable | Description |
|---|---|
| `MONGO_URI` | Full connection URI (takes precedence if set) |
| `MONGO_HOST` | Database host (used if `MONGO_URI` is not set) |
| `MONGO_PORT` | Database port (default: `27017`) |
| `MONGO_USER` | Username |
| `MONGO_PASSWORD` | Password |
| `MONGO_DB` | Specific database to back up (optional — backs up all if omitted) |

### PostgreSQL

| Variable | Description |
|---|---|
| `PG_HOST` | Database host |
| `PG_PORT` | Database port |
| `PG_USER` | Username (default: `root`) |
| `PG_PASSWORD` | Password |
| `AWS_REGION` | Required when `BACKUP_PROVIDER=aws` |
| `MINIO_ENDPOINT` | Required when `BACKUP_PROVIDER=minio` — e.g. `http://my-minio:9000` |
| `MINIO_ACCESS_KEY` | Required when `BACKUP_PROVIDER=minio` |
| `MINIO_SECRET_KEY` | Required when `BACKUP_PROVIDER=minio` |

### Redis

| Variable | Description |
|---|---|
| `REDIS_HOST` | Redis host |
| `REDIS_PORT` | Redis port (default: `6379`) |
| `REDIS_PASSWORD` | Password (optional) |

For Redis **cluster mode**, the following are also required:

| Variable | Description |
|---|---|
| `NUM_PRIMARIES` | Number of primary nodes in the cluster |
| `REDIS_WORKLOAD_NAME` | Control Plane workload name for the Redis statefulset |
| `CPLN_GVC` | Control Plane GVC name |
| `CPLN_LOCATION` | Control Plane location |

### TiDB

| Variable | Description |
|---|---|
| `TIDB_PD_ADDR` | PD server address |
| `AWS_REGION` | Required when `BACKUP_PROVIDER=aws` |

### YugabyteDB

| Variable | Description |
|---|---|
| `YSQL_HOST` | yb-tserver service address |
| `YSQL_PORT` | YSQL port (default `5433`) |
| `YSQL_USER` | Superuser (default `yugabyte`) |
| `PGPASSWORD` | The superuser's password |
| `BACKUP_PROVIDER` | `aws` or `gcp` |
| `BACKUP_BUCKET` | Bucket name |
| `BACKUP_PREFIX` | Folder prefix inside the bucket |
| `AWS_REGION` | Required when `BACKUP_PROVIDER=aws` |

---

## Repository Structure

```
backups/
├── mongo-backup/
│   ├── Dockerfile
│   └── backup.sh
├── mysql-backup/
│   ├── Dockerfile
│   └── backup.sh
├── postgres-backup/
│   ├── Dockerfile
│   └── backup.sh
├── redis-backup/
│   ├── Dockerfile
│   └── backup.sh
├── tidb-backup/
│   ├── Dockerfile
│   └── backup.sh
└── yugabytedb-backup/
    ├── Dockerfile
    └── backup.sh
```

---

## Local Development

Use the Makefile to build and push images locally. Set `REGISTRY`, `IMAGE`, and `TAG` as needed:

```bash
# Build a single image
make build IMAGE=cockroach-backup

# Build and push
make build-push IMAGE=postgres-backup REGISTRY=ghcr.io/your-org TAG=v1.0.0

# Build or push all images
make build-all
make build-push-all REGISTRY=ghcr.io/your-org TAG=v1.0.0
```

Valid `IMAGE` values: `cockroach-backup`, `postgres-backup`, `redis-backup`, `mongo-backup`, `mysql-backup`, `tidb-backup`, `yugabytedb-backup`.

---

## Publishing a Production Image

To publish an image to GHCR, run the **Publish Image** workflow manually from the Actions tab:

1. Go to **Actions → Publish Image → Run workflow**
2. Enter the image name (e.g. `cockroach-backup`) and the tag (e.g. `1.0.0`)
3. Click **Run workflow**

The image will be pushed to `ghcr.io/controlplane-com/backup-images/<image>:<tag>`.

---

## Contributing

Pull requests are welcome. If you are fixing a bug or adding support for a new provider, please:

1. Fork the repo and create a branch from `main`.
2. Test your changes by building the image locally:
   ```bash
   make build IMAGE=<db>-backup
   ```
3. Open a pull request with a clear description of the change.

---

## Documentation

Full documentation for template backups, including how to configure cron jobs and cloud credentials in Control Plane, can be found at [docs.controlplane.com/template-catalog](https://docs.controlplane.com/template-catalog).
