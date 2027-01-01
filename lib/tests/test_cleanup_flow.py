"""backup-cleanup end to end against an in-memory store (no network)."""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

from dbbackup import retention as r  # noqa: E402
from dbbackup.store import StoreError  # noqa: E402

_loader = importlib.machinery.SourceFileLoader("backup_cleanup", os.path.join(HERE, "..", "bin", "backup-cleanup"))
_spec = importlib.util.spec_from_loader("backup_cleanup", _loader)
cleanup = importlib.util.module_from_spec(_spec)
_loader.exec_module(cleanup)

UTC = timezone.utc
SOURCE = "rel-postgres.gvc.cpln.local"
PREFIX = "pg/rel"


class FakeStore:
    provider = "minio"

    def __init__(self, now):
        self.now = now
        self.objects = {}  # key -> (bytes, etag)
        self.calls = []
        self.fail_list = False
        self.fail_delete = None

    def url(self, key):
        return "s3://bucket/" + key

    def put(self, key, data, etag=None):
        self.objects[key] = (data, etag or '"%x"' % (hash(data) & 0xFFFFFFFF))

    def list(self, prefix):
        if self.fail_list:
            raise StoreError("AccessDenied")
        return [r.ObjectInfo(k, len(d), self.now, etag=e) for k, (d, e) in self.objects.items()
                if k.startswith(prefix + "/") and "/" not in k[len(prefix) + 1:]]

    def read(self, key):
        return self.objects[key][0]

    def delete(self, key):
        if self.fail_delete is True or self.fail_delete == key:
            raise StoreError("boom")
        self.calls.append(key)
        self.objects.pop(key, None)


def seed_backup(store, dt, source=SOURCE, size_override=None, manifest=True):
    name = "postgres-%s.sql.gz" % dt.strftime("%Y-%m-%dT%H-%M-%SZ")
    data = os.urandom(50)
    store.put(PREFIX + "/" + name, data)
    if manifest:
        etag = store.objects[PREFIX + "/" + name][1]
        size = len(data) if size_override is None else size_override
        m = {"manifestVersion": 1, "complete": True, "dump": name,
             "timestamp": dt.strftime("%Y-%m-%dT%H:%M:%SZ"), "source": source,
             "size": size, "stored": {"size": size, "etag": etag}}
        store.put(PREFIX + "/" + name + ".manifest.json", json.dumps(m).encode())
    return name


class TestCleanupFlow(unittest.TestCase):
    def setUp(self):
        self.now = datetime.now(UTC).replace(microsecond=0)
        self.store = FakeStore(self.now)
        self.env = {"BACKUP_PROVIDER": "minio", "BACKUP_BUCKET": "b", "BACKUP_PREFIX": PREFIX,
                    "BACKUP_SOURCE": SOURCE, "RETENTION_KEEP_DAILY": "7", "RETENTION_KEEP_WEEKLY": "4",
                    "RETENTION_MAX_AGE_HOURS": "36"}

    def run_cleanup(self, **env):
        out = io.StringIO()
        full = dict(self.env, **env)
        with mock.patch.dict(os.environ, full, clear=True), \
                mock.patch.object(cleanup.Store, "from_env", return_value=self.store), \
                contextlib.redirect_stdout(out):
            rc = cleanup.main()
        return rc, out.getvalue()

    def history(self, days, newest_age=timedelta(hours=2)):
        newest = self.now - newest_age
        return [seed_backup(self.store, newest - timedelta(days=i)) for i in range(days)]

    def test_dry_run_deletes_nothing(self):
        self.history(40)
        before = dict(self.store.objects)
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="true")
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.store.objects, before)
        self.assertEqual(out.count("WOULD DELETE "), 40 - len([ln for ln in out.splitlines() if ln.startswith("KEEP ")]))
        self.assertIn("RESULT dryRun=true", out)

    def test_real_run_dump_before_manifest_and_unverified_kept(self):
        names = self.history(40)
        unverified = [
            seed_backup(self.store, self.now - timedelta(days=50), manifest=False),
            seed_backup(self.store, self.now - timedelta(days=51), source="other.gvc.cpln.local"),
            seed_backup(self.store, self.now - timedelta(days=52), size_override=1),
        ]
        self.store.put(PREFIX + "/unrelated.txt", b"x")
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 0, out)
        kept = {ln.split()[1].rsplit("/", 1)[1] for ln in out.splitlines() if ln.startswith("KEEP ")}
        newest = self.now - timedelta(hours=2)
        weeks_in_dailies = {(newest - timedelta(days=i)).isocalendar()[:2] for i in range(7)}
        expected_kept = 7 + 4 - len(weeks_in_dailies)
        self.assertEqual(len(kept), expected_kept)
        for n in names:
            present = PREFIX + "/" + n in self.store.objects
            self.assertEqual(present, n in kept, n)
            self.assertEqual(PREFIX + "/" + n + ".manifest.json" in self.store.objects, n in kept, n)
        for n in unverified:
            self.assertIn(PREFIX + "/" + n, self.store.objects)
        self.assertIn(PREFIX + "/unrelated.txt", self.store.objects)
        # order: each dump is deleted immediately before its own manifest
        for i in range(0, len(self.store.calls), 2):
            self.assertEqual(self.store.calls[i] + ".manifest.json", self.store.calls[i + 1])
        self.assertIn("UNVERIFIED (kept): count=3", out)
        self.assertIn("RESULT dryRun=false kept=%d deleted=%d" % (expected_kept, 40 - expected_kept), out)
        # second run is a no-op
        self.store.calls.clear()
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual((rc, self.store.calls), (0, []), out)

    def test_stale_refuses_exit_1(self):
        self.history(40, newest_age=timedelta(hours=48))
        before = dict(self.store.objects)
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 1)
        self.assertIn("REFUSING: STALE", out)
        self.assertEqual(self.store.objects, before)

    def test_short_history_exit_0(self):
        self.history(3)
        before = dict(self.store.objects)
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 0)
        self.assertIn("history shorter than policy, nothing to delete", out)
        self.assertEqual(self.store.objects, before)

    def test_list_error_exit_1(self):
        self.history(10)
        self.store.fail_list = True
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 1)
        self.assertIn("REFUSING: LIST_ERROR", out)

    def test_delete_error_stops(self):
        self.history(20)
        before = dict(self.store.objects)
        # Every delete fails: which backup goes first depends on the weekday (the oldest
        # one is kept when it is the only backup of its ISO week).
        self.store.fail_delete = True
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 1)
        self.assertEqual(self.store.calls, [])
        self.assertEqual(self.store.objects, before)

    def test_orphan_manifests(self):
        self.history(10)
        old = seed_backup(self.store, self.now - timedelta(days=3, hours=1))
        young = seed_backup(self.store, self.now - timedelta(hours=1))
        for n in (old, young):
            del self.store.objects[PREFIX + "/" + n]
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 0, out)
        self.assertNotIn(PREFIX + "/" + old + ".manifest.json", self.store.objects)
        self.assertIn(PREFIX + "/" + young + ".manifest.json", self.store.objects)
        self.assertIn("orphanManifests=1", out)

    def test_bad_config(self):
        for env in ({"RETENTION_DRY_RUN": "no"}, {"RETENTION_KEEP_DAILY": "0"}, {"BACKUP_PREFIX": "/"},
                    {"RETENTION_KEEP_WEEKLY": "-1"}, {"RETENTION_MAX_AGE_HOURS": "1.5"}):
            with self.subTest(env):
                rc, out = self.run_cleanup(**env)
                self.assertEqual(rc, 1)
                self.assertIn("REFUSING: CONFIG", out)

    def test_default_is_dry_run(self):
        self.history(40)
        before = dict(self.store.objects)
        rc, out = self.run_cleanup()
        self.assertEqual(rc, 0)
        self.assertEqual(self.store.objects, before)
        self.assertIn("RESULT dryRun=true", out)


if __name__ == "__main__":
    unittest.main()
