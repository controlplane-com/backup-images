# Control Plane Backup Images

This repository contains the source code for the database backup Docker images used in the [Control Plane Templates Catalog](https://docs.controlplane.com/template-catalog).

Built images are published to the GitHub Container Registry under `ghcr.io/controlplane-com/backup-images`.

---

## Images

| Image | Base | Tool |
|---|---|---|
| `mysql-backup` | `debian:trixie-slim` | `mysqldump` (MySQL) and `mariadb-dump` (MariaDB) |
| `mongo-backup` | `debian:trixie-slim` | `mongodump` and `mongorestore` (MongoDB Database Tools) |
| `postgres-backup` | `postgres:18` | `pg_dumpall` |
| `redis-backup` | `redis:8.12.2` | `redis-cli --rdb`; `redis-server` and `valkey-server` (restore) |
| `tidb-backup` | `debian:bookworm-slim` | TiDB BR |
| `yugabytedb-backup` | `yugabytedb/yugabyte` | `ysql_dumpall` |

> **Manticore Search:** The backup source code for Manticore Search is maintained in a separate repository at [github.com/controlplane-com/manticore-orchestrator](https://github.com/controlplane-com/manticore-orchestrator).

Each image runs a single backup on container start and exits. They are intended to be run as cron jobs or one-shot workloads within Control Plane.

### Image Versioning

- **MySQL, MongoDB, Redis** — versioned independently of the database version, starting at `1.0` and incremented sequentially (e.g., `1.0`, `1.1`, `1.2`). `mysql-backup` 2.0.0 is the first on the shared library (new base image, both vendors' clients, verification, `minio` and `volume`, restore). `mongo-backup` 9.0.0 is the first on the shared library too (Database Tools 100.20.1, which serve MongoDB through 9.0; verification, `minio` and `volume`, restore); `8.0.x` is the earlier script. `redis-backup` 8.12.0 is the first on the shared library as well (verification, `minio` and `volume`, restore); its version follows the Redis release it is built on, which is the newest server series it restores into, and earlier versions are the earlier script.
- **PostgreSQL** — image versions are tied to the major PostgreSQL version. The minor version increments independently. For example, `17.1.0` targets `postgres:17` and `18.1.0` targets `postgres:18`.
- **TiDB** — image versions match the TiDB release. For example, `8.5.3` corresponds to `pingcap/tidb:8.5.3`.
- **YugabyteDB** — image versions match the YugabyteDB release without the build suffix. For example, `2025.2.9.1` is built `FROM yugabytedb/yugabyte:2025.2.9.1-b3` (`ysql_dumpall` must match the server release).

---

## Cloud Storage Providers

All images support backing up to either AWS S3 or Google Cloud Storage. The target is controlled by the `BACKUP_PROVIDER` environment variable.

Cloud credentials must be available at runtime — either via workload identity (recommended) or by injecting the appropriate environment variables (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` for AWS, or `GOOGLE_APPLICATION_CREDENTIALS` for GCP).

`postgres-backup`, `mysql-backup`, `mongo-backup` and `redis-backup` additionally support `BACKUP_PROVIDER=minio` for self-hosted, S3-compatible MinIO targets, and `BACKUP_PROVIDER=volume` for a mounted folder (no bucket and no cloud credential). The four are built on the shared library in `lib/`: they verify each dump, write a manifest next to it, prune old backups and carry a `restore` entrypoint. See the PostgreSQL, MySQL, MongoDB and Redis sections below.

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
| `MYSQL_PORT` | Database port (default `3306`) |
| `MYSQL_ROOT_PASSWORD` | Root password |
| `MYSQL_DATABASE` | The database to back up |

`mysql-backup` 2.x serves MySQL (8.0 and later) and MariaDB (10.11 and later) from one image. It asks the server which it is and uses that vendor's client: MySQL's `mysqldump` (the `mysql-9.7-lts` series, under `/opt/mysql`) or Debian's `mariadb-dump`. MySQL's client cannot log in to MariaDB, and neither vendor's dump is replayed into the other.

A backup is one database (`MYSQL_DATABASE`) in one consistent snapshot: tables, views, triggers, stored routines and events. It holds no user accounts and no grants. The dump is named `mysql-<UTC stamp>.sql.gz`.

The providers (`aws`, `gcp`, `minio`, `volume`), the verification, the manifest, the retention variables (`RETENTION_*`, `backup-cleanup`, `RETENTION_INLINE`) and the volume variables (`BACKUP_DIR`, `BACKUP_VOLUME_CAPACITY_GIB`) are the ones described for PostgreSQL below; the manifest records the dump client's exit status as `checks.dumpExit`.

**Restore** — run the image with `/usr/local/bin/restore` as the command and the backup job's variables. It picks the newest dump that has a manifest (or `RESTORE_DUMP`), reads it in full and compares size and sha256 with the manifest, then replays it with the server's own client, which stops at the first error.

| Variable | Description |
|---|---|
| `RESTORE_DUMP` | Dump to restore: a file name in the folder, or `folder/name`. Default: the newest verified dump |
| `RESTORE_FROM` | Read this folder instead of `BACKUP_PREFIX` |
| `RESTORE_ALLOW_UNVERIFIED` | `true` restores a dump that has no manifest; it must still be a complete dump |
| `RESTORE_ALLOW_NONEMPTY` | `true` replays although the dumped database already holds tables on the target |

It refuses a target of the other vendor, a target of an older release series than the dump (`9.7` into `8.4`, `11.8` into `10.11`), and a target whose database of that name already holds tables. The target keeps its own user accounts and passwords. The last log line is `RESTORE COMPLETE ...` or `RESTORE FAILED: ...`.

### MongoDB

| Variable | Description |
|---|---|
| `MONGO_URI` | Full connection URI (takes precedence if set) |
| `MONGO_HOST` | Database host (used if `MONGO_URI` is not set) |
| `MONGO_PORT` | Database port (default: `27017`) |
| `MONGO_USER` | Username (authenticated against the `admin` database) |
| `MONGO_PASSWORD` | Password, used as it is: no escaping is needed |
| `MONGO_RS` | Replica set name (optional); the backup then reads from a secondary when one is available |
| `MONGO_DB` | Specific database to back up (optional — backs up all if omitted) |

`mongo-backup` 9.x carries MongoDB Database Tools 100.20.1 (`MONGO_TOOLS_VERSION` in the Dockerfile), which serve every supported server series through 9.0. The password (or `MONGO_URI`) reaches the tools in a private options file, never on a command line.

A backup is one `mongodump --archive` of the server: every database with its indexes, and the server's users and roles. The dump is a standard mongodump archive, gzip compressed, named `mongo-<UTC stamp>.archive.gz`; `mongorestore --archive --gzip` reads it.

The providers (`aws`, `gcp`, `minio`, `volume`), the verification, the manifest, the retention variables (`RETENTION_*`, `backup-cleanup`, `RETENTION_INLINE`) and the volume variables (`BACKUP_DIR`, `BACKUP_VOLUME_CAPACITY_GIB`) are the ones described for PostgreSQL below. A complete dump ends with the archive's terminator instead of an SQL marker; the manifest records mongodump's exit status as `checks.dumpExit`.

**Restore** — run the image with `/usr/local/bin/restore` as the command and the backup job's variables. It picks the newest dump that has a manifest (or `RESTORE_DUMP`), reads it in full and compares size and sha256 with the manifest, then replays it with `mongorestore`, which stops at the first error.

| Variable | Description |
|---|---|
| `RESTORE_DUMP` | Dump to restore: a file name in the folder, or `folder/name`. Default: the newest verified dump |
| `RESTORE_FROM` | Read this folder instead of `BACKUP_PREFIX` |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a dump that has no manifest; it must still be a complete archive |
| `RESTORE_ALLOW_NONEMPTY` | `true` restores although the target already holds collections: each collection in the dump replaces the target's collection of the same name |

It refuses a target of an older release series than the dump (`9.0` into `8.3`) and a target that already holds collections. The `admin` and `config` databases are not restored: the target keeps its own users, roles and passwords, and users created on the source are not brought over. The last log line is `RESTORE COMPLETE ...` or `RESTORE FAILED: ...`.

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

**Verified backups (18.3.0 / 19.2.0 and later).** `backup.sh` streams `pg_dumpall | gzip` through `backup-verify`, which computes size, sha256, md5 and CRC64NVME of the uploaded bytes, runs `gzip -t` on them and checks that the SQL ends with pg_dumpall's end-of-dump marker. After the upload `backup-finalize` reads the stored object's metadata (aws: CRC64NVME, uploaded with `--checksum-algorithm CRC64NVME`; gcp: md5; minio: size) and, only when everything matches, writes `<dump>.manifest.json` next to the dump. A dump without a manifest is not a backup. The backup credential needs write and read (HeadObject) on the prefix; it needs no list and no delete.

**Retention cleanup.** The same image has a second entrypoint, `/usr/local/bin/backup-cleanup`, meant for its own cron workload with its own credential (list, read and delete on the prefix, no write). It applies grandfather-father-son retention to verified backups only: the newest backup of each of the `RETENTION_KEEP_DAILY` most recent days that have one, plus the newest of each of the `RETENTION_KEEP_WEEKLY` most recent ISO weeks. Dumps without a valid manifest (including all history from older images) and manifests from another `BACKUP_SOURCE` are never deleted. Each dump is deleted before its manifest.

| Variable | Description |
|---|---|
| `BACKUP_PROVIDER`, `BACKUP_BUCKET`, `BACKUP_PREFIX` | As for the backup; the prefix must not be empty |
| `BACKUP_SOURCE` | The backup job's `PG_HOST`; only manifests with this `source` count |
| `RETENTION_KEEP_DAILY` | Default `7` (at least 1) |
| `RETENTION_KEEP_WEEKLY` | Default `4` (0 disables the weekly tier) |
| `RETENTION_MAX_AGE_HOURS` | Default `36`. When the newest verified backup is older, the run deletes nothing and exits 1 (`REFUSING: STALE`) |
| `RETENTION_DRY_RUN` | `true` (default) only logs `WOULD DELETE` lines; `false` deletes |

Exit codes: `0` for a completed run, a dry run, or a history shorter than `RETENTION_KEEP_DAILY` days (nothing deleted); `1` for a stale history, any listing, read or delete error, a bad setting, or any unexpected state.

**Volume destination (18.4.0 / 19.3.0 and later).** `BACKUP_PROVIDER=volume` writes to a folder instead of a bucket: mount a volume and set `BACKUP_DIR` to the mount path. `BACKUP_BUCKET` is not used; `BACKUP_PREFIX` is the folder under `BACKUP_DIR`, one per database. The dump is written as `.<name>.partial` and renamed once the stream has passed its checks, `backup-finalize` reads the file back and compares its sha256 with the stream's before it writes the manifest, and a dump that fails leaves nothing in the folder.

| Variable | Description |
|---|---|
| `BACKUP_DIR` | Mount path of the volume (required for `volume`) |
| `RETENTION_INLINE` | `true` runs `backup-cleanup` in the same job after a verified backup, with the `RETENTION_*` settings above and `BACKUP_SOURCE` set to `PG_HOST`. Meant for `volume`, where one job mounts the folder. Default `false` |
| `BACKUP_VOLUME_CAPACITY_GIB` | Size of the volume, used when the mount does not report it (some report a placeholder of 1 PiB). The job prints what the folder holds against the volume's size and warns from 80% |

**Restore (18.4.0 / 19.3.0 and later).** A third entrypoint, `/usr/local/bin/restore`, replays a backup into the database named by `PG_HOST`, `PG_PORT`, `PG_USER` and `PG_PASSWORD`, from any provider (with that provider's settings as for the backup).

1. It picks `RESTORE_DUMP`, or else the newest dump in the folder that has a manifest. A credential that cannot list the bucket (the backup credential on aws and minio) needs `RESTORE_DUMP`.
2. It reads the dump once in full and refuses it unless it is a complete gzip that ends with pg_dumpall's marker and its size and sha256 equal the manifest's.
3. It refuses a dump from a newer PostgreSQL major than the target, and a target that already holds tables.
4. It replays the dump with `psql`. The statements that create the connecting role and set its password are left out, so the target keeps the password it has; every other role comes back with the password it had.
5. It exits `0` and prints `RESTORE COMPLETE ...` only when the replay finished with no error other than "role or database already exists". Otherwise the last line is `RESTORE FAILED: ...` and the exit code is `1`.

| Variable | Description |
|---|---|
| `RESTORE_DUMP` | File name in the folder, or `folder/name`. Default: the newest verified dump |
| `RESTORE_FROM` | Read from this folder instead of `BACKUP_PREFIX`: the dumps of another database on the same volume or bucket |
| `RESTORE_ALLOW_NONEMPTY` | `true` replays although the target already holds tables. Default `false` |
| `RESTORE_KEEP_ROLES` | Comma-separated roles, besides `PG_USER`, whose password and attributes stay as the target has them: a replication role owned by the target's cluster manager (Patroni's `repl`). 17.3.0 / 18.5.0 / 19.4.0 and later |
| `RESTORE_ALLOW_UNVERIFIED` | `true` restores a dump that has no manifest (history from older images); it must still be a complete gzip that ends with the marker. Default `false` |

### Redis

| Variable | Description |
|---|---|
| `REDIS_HOST` | Server host: a master or a replica |
| `REDIS_PORT` | Server port (default: `6379`) |
| `REDIS_PASSWORD` | Password (optional), used as it is: no escaping is needed |

`redis-backup` 8.12.x serves Redis and Valkey, standalone or with Sentinel, from one image. It is built on `redis:8.12.2` (`REDIS_IMAGE_TAG` in the Dockerfile) and carries `valkey-server` 8.1.13 (`VALKEY_IMAGE_TAG`). The password reaches `redis-cli` in `REDISCLI_AUTH`, never on a command line.

A backup is the server's RDB snapshot, taken with `redis-cli --rdb`: every database with its keys and their expiry times, and the function libraries. It holds no configuration, no users (ACL) and no passwords. The dump is a standard RDB file, gzip compressed, named `redis-<UTC stamp>.rdb.gz`; a server loads the decompressed file as its `dump.rdb`.

The providers (`aws`, `gcp`, `minio`, `volume`), the verification, the manifest, the retention variables (`RETENTION_*`, `backup-cleanup`, `RETENTION_INLINE`) and the volume variables (`BACKUP_DIR`, `BACKUP_VOLUME_CAPACITY_GIB`) are the ones described for PostgreSQL below. A complete dump starts with the RDB header and ends with the RDB end-of-file opcode and checksum instead of an SQL marker; the manifest records `redis-cli`'s exit status as `checks.dumpExit` and, under `dumpInfo`, the RDB format version (`rdbVersion`), the source server (`serverName`: `redis` or `valkey`, `serverVersion`) and its key count when the backup started (`keys`). For `backup-cleanup`, `BACKUP_SOURCE` is the backup job's `REDIS_HOST`.

**Restore** — run the image with `/usr/local/bin/restore` as the command and the backup job's variables. It picks the newest dump that has a manifest (or `RESTORE_DUMP`), reads it in full and compares size and sha256 with the manifest. A running server cannot load an RDB file, so the job loads the dump into a temporary server of its own (no network port, nothing saved) and copies every key to the target with `DUMP` and `RESTORE`, with its remaining time to live, and the function libraries with `FUNCTION RESTORE`. The target stays up and keeps its configuration, users and password; its replicas receive the keys by replication.

| Variable | Description |
|---|---|
| `REDIS_SENTINEL_HOST` | Find the master through Sentinel instead of `REDIS_HOST`. Without it, `REDIS_HOST` must be the master |
| `REDIS_SENTINEL_PORT` | Sentinel port (default: `26379`) |
| `REDIS_SENTINEL_PASSWORD` | Sentinel's own password (optional) |
| `REDIS_MASTER_NAME` | The master's name in Sentinel (default: `mymaster`) |
| `RESTORE_DUMP` | Dump to restore: a file name in the folder, or `folder/name`. Default: the newest verified dump |
| `RESTORE_FROM` | Read this folder instead of `BACKUP_PREFIX` |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a dump that has no manifest (history from older images); it must still be a complete RDB file |
| `RESTORE_ALLOW_NONEMPTY` | `true` restores although the target already holds keys: each key in the dump replaces the target's key of the same name, and the target's other keys are kept |
| `TMPDIR` | Where the decompressed dump is written until it is loaded (default: `/tmp`) |

The restore job holds the whole dataset in memory, and needs disk for the decompressed dump: size the job for the dataset, not for the dump's compressed size. The temporary server is of the target's kind: `redis-server` with the modules of the Redis image (JSON, time series, probabilistic, search) for a Redis target, `valkey-server` for a Valkey target. Search indexes are not keys and are not copied: create them again on the target.

It refuses a target that is not the master, a Redis Cluster node, and a target that already holds keys. It refuses a dump that the temporary server cannot load: a Redis dump into a Valkey target, or a dump from a newer release series than the image's server. It refuses a target older than the image's server (`8.12` into `7.4`), which does not read the copied keys' format; a Valkey dump restores into a Redis target. The last log line is `RESTORE COMPLETE ...` or `RESTORE FAILED: ...`.

For Redis **cluster mode** (`cluster_enabled:1`) the image keeps the earlier backup: one `redis-<UTC stamp>-node-<i>.rdb.gz` per master, to `aws` or `gcp` only, with no verification, manifest, retention or restore. The following are also required:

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
├── lib/                # shared backup library, copied into postgres-backup, mysql-backup, mongo-backup and redis-backup
│   ├── bin/            # backup-stream, backup-verify, backup-finalize, backup-cleanup
│   ├── dbbackup/       # stores, verification, retention, restore helpers, per-engine settings
│   └── tests/          # unit tests of the library
├── mongo-backup/
│   ├── Dockerfile
│   ├── backup.sh       # runs mongodump --archive through backup-stream
│   ├── bin/            # restore, mongo-conn (connection options and the private options file)
│   ├── lib/mongobackup/ # MongoDB-specific connection and restore logic
│   └── tests/          # unit tests + CI integration test
├── mysql-backup/
│   ├── Dockerfile
│   ├── backup.sh       # picks the vendor's dump client, then runs backup-stream
│   ├── bin/restore
│   ├── lib/mybackup/   # MySQL- and MariaDB-specific restore logic
│   └── tests/          # unit tests + CI integration test
├── postgres-backup/
│   ├── Dockerfile
│   ├── backup.sh       # runs pg_dumpall through backup-stream
│   ├── bin/restore
│   ├── lib/pgbackup/   # PostgreSQL-specific restore logic
│   ├── tests/          # unit tests + CI integration test
│   └── variants.json   # Postgres base tag per major (PR test builds)
├── redis-backup/
│   ├── Dockerfile
│   ├── backup.sh       # runs redis-cli --rdb through backup-stream (Redis Cluster: one dump per master)
│   ├── bin/            # restore, redis-source (what the server is), redis-rdb-dump (the RDB stream)
│   ├── lib/redisbackup/ # Redis- and Valkey-specific protocol client and restore logic
│   └── tests/          # unit tests + CI integration test
├── tidb-backup/
│   ├── Dockerfile
│   └── backup.sh
└── yugabytedb-backup/
    ├── Dockerfile
    └── backup.sh
```

---

## Local Development

Use the Makefile to build and push images locally. Set `REGISTRY`, `IMAGE`, and `TAG` as needed. The Makefile passes the shared library as a named build context (`--build-context lib=lib`); a plain `docker build postgres-backup/`, `mysql-backup/`, `mongo-backup/` or `redis-backup/` fails without it.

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

## Pull Request Test Images

Every pull request from a branch of this repository builds each image it changes and pushes it as `<image>:pr-<number>` (`postgres-backup`: one tag per Postgres major, `pr-<number>-pg18` and `pr-<number>-pg19`, from `postgres-backup/variants.json`). These tags are for testing only; release tags come only from **Publish Image**. For `postgres-backup`, `mysql-backup`, `mongo-backup` and `redis-backup` the workflow also runs the unit tests and an integration test against a real server and an S3-compatible store (`mysql-backup`: MySQL 9, 8.4 and 8.0, MariaDB 11.8 and 10.11; `mongo-backup`: MongoDB 9.0, 8.3, 8.0 and 7.0; `redis-backup`: Redis 8.12 and Valkey 8.1). A change under `lib/` rebuilds and tests all four.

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
