#!/usr/bin/env python3
"""Seed a backdated backup history into an S3-compatible bucket, or with --dir into
a folder the way the volume provider stores it (integration test).

Runs inside the backup image (AWS CLI; endpoint and credentials from the
environment: AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
AWS_CONFIG_FILE for path-style addressing).

Writes dumps and manifests the way backup-finalize would (size and ETag taken from
the PUT response) and prints one line per seeded item for the test to check against:
  VERIFIED <timestamp>      a dump + valid manifest
  UNVERIFIED <key>          a dump the cleanup must never touch
  ORPHAN_OLD <key>          a valid manifest without a dump, older than maxAgeHours
  ORPHAN_YOUNG <key>        the same, younger than maxAgeHours
"""

import argparse
import gzip
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone


DIR = None  # --dir: write files under this folder instead of a bucket


def put(bucket, key, data):
    if DIR:
        path = os.path.join(DIR, key)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as fh:
            fh.write(data)
        return None
    with tempfile.NamedTemporaryFile() as fh:
        fh.write(data)
        fh.flush()
        out = subprocess.run(
            ["aws", "s3api", "put-object", "--bucket", bucket, "--key", key, "--body", fh.name, "--output", "json"],
            check=True, capture_output=True,
        ).stdout
    return json.loads(out)["ETag"]


def iso(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def seed(bucket, prefix, source, dt, manifest=True, dump=True, size_delta=0, manifest_source=None):
    name = "postgres-%s.sql.gz" % dt.strftime("%Y-%m-%dT%H-%M-%SZ")
    key = "%s/%s" % (prefix, name)
    data = gzip.compress(("-- seeded %s\n" % iso(dt)).encode())
    etag = put(bucket, key, data) if dump else '"0"'
    if manifest:
        size = len(data) + size_delta
        m = {
            "manifestVersion": 1, "complete": True, "dump": name, "timestamp": iso(dt),
            "finishedAt": iso(dt + timedelta(minutes=1)), "source": manifest_source or source,
            "provider": "volume" if DIR else "minio", "size": size,
            "sha256": hashlib.sha256(data).hexdigest() if DIR else "seeded",
            "stored": {"size": size, "etag": etag,
                       "checksumAlgorithm": "SHA256" if DIR else None,
                       "checksum": hashlib.sha256(data).hexdigest() if DIR else None,
                       "md5": None, "crc32c": None, "generation": None},
            "checks": {"pgDumpallExit": 0, "gzipTest": "ok", "endMarker": True}, "image": "seed",
        }
        put(bucket, key + ".manifest.json", json.dumps(m).encode())
    return key


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bucket", default="")
    ap.add_argument("--dir", default="")
    ap.add_argument("--prefix", required=True)
    ap.add_argument("--source", required=True)
    ap.add_argument("--scenario", choices=["gfs", "stale", "short"], required=True)
    a = ap.parse_args()
    if bool(a.bucket) == bool(a.dir):
        ap.error("give exactly one of --bucket and --dir")
    global DIR
    DIR = a.dir or None
    now = datetime.now(timezone.utc).replace(microsecond=0)
    b, p, s = a.bucket, a.prefix.strip("/"), a.source

    def verified(dt):
        seed(b, p, s, dt)
        print("VERIFIED %s" % iso(dt))

    if a.scenario == "gfs":
        base = now - timedelta(hours=2)
        for i in range(40):
            verified(base - timedelta(days=i, seconds=i))
        for i in (1, 9, 20):  # a second, older backup on some days
            verified(base - timedelta(days=i, hours=3, seconds=7))
        print("UNVERIFIED %s" % seed(b, p, s, now - timedelta(days=45), manifest=False))
        print("UNVERIFIED %s" % seed(b, p, s, now - timedelta(days=46), size_delta=1))
        print("UNVERIFIED %s" % seed(b, p, s, now - timedelta(days=47), manifest_source="other-pg"))
        print("UNVERIFIED %s" % seed(b, p, s, now + timedelta(days=1)))  # timestamp after its manifest
        print("ORPHAN_OLD %s" % (seed(b, p, s, now - timedelta(days=3, minutes=37), dump=False) + ".manifest.json"))
        print("ORPHAN_YOUNG %s" % (seed(b, p, s, now - timedelta(hours=1, minutes=13), dump=False) + ".manifest.json"))
    elif a.scenario == "stale":
        for i in range(10):
            verified(now - timedelta(hours=48) - timedelta(days=i))
    elif a.scenario == "short":
        for i in range(3):
            verified(now - timedelta(hours=2) - timedelta(days=i))
    return 0


if __name__ == "__main__":
    sys.exit(main())
