"""Object-store access through the provider CLIs already in the image.

aws/minio use the AWS CLI (s3 / s3api), gcp uses gcloud storage. Every call raises
StoreError on failure; callers decide whether that is fatal.
"""

import json
import os
import subprocess
import tempfile

from .retention import ObjectInfo, parse_iso

PROVIDERS = ("aws", "gcp", "minio")


class StoreError(Exception):
    pass


def _tail(text, lines=5):
    return " | ".join((text or "").strip().splitlines()[-lines:])


class Store:
    def __init__(self, provider, bucket, endpoint=None, env=None):
        if provider not in PROVIDERS:
            raise StoreError("unsupported BACKUP_PROVIDER %r (aws|gcp|minio)" % provider)
        self.provider = provider
        self.bucket = bucket
        self.endpoint = endpoint
        self.env = dict(os.environ if env is None else env)

    @classmethod
    def from_env(cls, env=None):
        env = dict(os.environ if env is None else env)
        provider = (env.get("BACKUP_PROVIDER") or "").strip().lower()
        bucket = env.get("BACKUP_BUCKET") or ""
        if not bucket:
            raise StoreError("Missing BACKUP_BUCKET")
        endpoint = None
        if provider == "aws":
            if not env.get("AWS_REGION"):
                raise StoreError("Missing AWS_REGION")
        elif provider == "minio":
            for name in ("MINIO_ENDPOINT", "MINIO_ACCESS_KEY", "MINIO_SECRET_KEY"):
                if not env.get(name):
                    raise StoreError("Missing %s" % name)
            endpoint = env["MINIO_ENDPOINT"]
            env["AWS_ACCESS_KEY_ID"] = env["MINIO_ACCESS_KEY"]
            env["AWS_SECRET_ACCESS_KEY"] = env["MINIO_SECRET_KEY"]
            env["AWS_DEFAULT_REGION"] = "us-east-1"
            # MinIO buckets are generally not reachable virtual-hosted style
            cfg = tempfile.NamedTemporaryFile("w", prefix="pgbackup-aws-", suffix=".cfg", delete=False)
            cfg.write("[default]\ns3 =\n    addressing_style = path\n")
            cfg.close()
            env["AWS_CONFIG_FILE"] = cfg.name
        return cls(provider, bucket, endpoint, env)

    # -- plumbing ---------------------------------------------------------
    def _run(self, argv, ok_stderr=()):
        proc = subprocess.run(argv, env=self.env, capture_output=True)
        stderr = proc.stderr.decode(errors="replace")
        if proc.returncode != 0:
            for marker in ok_stderr:
                if marker in stderr:
                    return None
            raise StoreError("%s %s failed (exit %d): %s" % (argv[0], argv[1], proc.returncode, _tail(stderr)))
        return proc.stdout

    def _aws(self, *args, ok_stderr=()):
        argv = ["aws", *args]
        if self.endpoint:
            argv += ["--endpoint-url", self.endpoint]
        return self._run(argv, ok_stderr)

    def url(self, key):
        return "%s://%s/%s" % ("gs" if self.provider == "gcp" else "s3", self.bucket, key)

    # -- operations -------------------------------------------------------
    def head(self, key):
        """Normalized stored metadata of one object."""
        if self.provider == "gcp":
            out = self._run(["gcloud", "storage", "objects", "describe", self.url(key), "--format=json"])
            meta = json.loads(out)
            return {
                "size": int(meta["size"]) if meta.get("size") is not None else None,
                "etag": meta.get("etag"),
                "checksumAlgorithm": "MD5" if (meta.get("md5_hash") or meta.get("md5Hash")) else None,
                "checksum": meta.get("md5_hash") or meta.get("md5Hash"),
                "checksumType": None,
                "md5": meta.get("md5_hash") or meta.get("md5Hash"),
                "crc32c": meta.get("crc32c_hash") or meta.get("crc32c"),
                "generation": str(meta["generation"]) if meta.get("generation") is not None else None,
            }
        out = self._aws("s3api", "head-object", "--bucket", self.bucket, "--key", key,
                        "--checksum-mode", "ENABLED", "--output", "json")
        meta = json.loads(out)
        algorithm, checksum = None, None
        for name in ("CRC64NVME", "CRC32C", "CRC32", "SHA256", "SHA1"):
            if meta.get("Checksum" + name):
                algorithm, checksum = name, meta["Checksum" + name]
                break
        return {
            "size": meta.get("ContentLength"),
            "etag": meta.get("ETag"),
            "checksumAlgorithm": algorithm,
            "checksum": checksum,
            "checksumType": meta.get("ChecksumType"),
            "md5": None,
            "crc32c": meta.get("ChecksumCRC32C"),
            "generation": meta.get("VersionId"),
        }

    def put_file(self, path, key, content_type="application/json"):
        if self.provider == "gcp":
            self._run(["gcloud", "storage", "cp", "--content-type", content_type, path, self.url(key)])
        else:
            self._aws("s3", "cp", path, self.url(key), "--content-type", content_type, "--only-show-errors")

    def read(self, key):
        if self.provider == "gcp":
            return self._run(["gcloud", "storage", "cat", self.url(key)])
        return self._aws("s3", "cp", self.url(key), "-", "--only-show-errors")

    def delete(self, key):
        """Idempotent: a key that is already gone counts as deleted."""
        if self.provider == "gcp":
            self._run(["gcloud", "storage", "rm", self.url(key)],
                      ok_stderr=("No URLs matched", "matched no objects", "404"))
        else:
            # S3 DeleteObject answers 204 for a missing key
            self._aws("s3api", "delete-object", "--bucket", self.bucket, "--key", key)

    def list(self, prefix):
        """Objects directly under `prefix/` (no recursion), all pages."""
        base = prefix.strip("/") + "/"
        objects = []
        if self.provider == "gcp":
            out = self._run(
                ["gcloud", "storage", "objects", "list", self.url(base + "*"), "--format=json"],
                ok_stderr=("matched no objects", "No URLs matched"),
            )
            for item in json.loads(out or b"[]"):
                name = item.get("name")
                created = item.get("creation_time") or item.get("timeCreated") or item.get("update_time")
                objects.append(ObjectInfo(
                    key=name,
                    size=int(item.get("size")),
                    last_modified=parse_iso(created),
                    md5=item.get("md5_hash") or item.get("md5Hash"),
                ))
            return objects
        out = self._aws("s3api", "list-objects-v2", "--bucket", self.bucket, "--prefix", base,
                        "--delimiter", "/", "--output", "json")
        text = (out or b"").strip()
        data = json.loads(text) if text else {}
        for item in data.get("Contents") or []:
            objects.append(ObjectInfo(
                key=item["Key"],
                size=int(item["Size"]),
                last_modified=parse_iso(item["LastModified"]),
                etag=item.get("ETag"),
            ))
        return objects
