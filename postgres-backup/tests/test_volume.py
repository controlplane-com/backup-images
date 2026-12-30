"""The volume provider: Store on a folder, verification and cleanup (no network)."""

import contextlib
import gzip
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))

from pgbackup import retention as r  # noqa: E402
from pgbackup.store import Store, StoreError  # noqa: E402
from pgbackup.verify import compare_stored  # noqa: E402

_loader = importlib.machinery.SourceFileLoader("backup_cleanup_v", os.path.join(HERE, "..", "bin", "backup-cleanup"))
_spec = importlib.util.spec_from_loader("backup_cleanup_v", _loader)
cleanup = importlib.util.module_from_spec(_spec)
_loader.exec_module(cleanup)

UTC = timezone.utc
SOURCE = "rel-postgres.gvc.cpln.local"
PREFIX = "rel-postgres"


def write_backup(root, dt, source=SOURCE, manifest=True, prefix=PREFIX, corrupt_after=False):
    name = "postgres-%s.sql.gz" % dt.strftime("%Y-%m-%dT%H-%M-%SZ")
    folder = os.path.join(root, prefix)
    os.makedirs(folder, exist_ok=True)
    data = gzip.compress(("-- %s\n" % name).encode())
    with open(os.path.join(folder, name), "wb") as fh:
        fh.write(data)
    if manifest:
        sha = hashlib.sha256(data).hexdigest()
        m = {"manifestVersion": 1, "complete": True, "dump": name,
             "timestamp": dt.strftime("%Y-%m-%dT%H:%M:%SZ"), "source": source, "provider": "volume",
             "size": len(data), "sha256": sha,
             "stored": {"size": len(data), "checksumAlgorithm": "SHA256", "checksum": sha}}
        with open(os.path.join(folder, name + ".manifest.json"), "w") as fh:
            json.dump(m, fh)
    if corrupt_after:
        with open(os.path.join(folder, name), "ab") as fh:
            fh.write(b"x")
    return name


class TestVolumeStore(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = self.tmp.name
        self.store = Store.from_env({"BACKUP_PROVIDER": "volume", "BACKUP_DIR": self.root})

    def test_from_env_needs_a_mounted_folder(self):
        with self.assertRaises(StoreError):
            Store.from_env({"BACKUP_PROVIDER": "volume"})
        with self.assertRaises(StoreError):
            Store.from_env({"BACKUP_PROVIDER": "volume", "BACKUP_DIR": os.path.join(self.root, "missing")})

    def test_put_read_head_list_delete(self):
        src = os.path.join(self.root, "src.json")
        with open(src, "wb") as fh:
            fh.write(b'{"a": 1}')
        self.store.put_file(src, "p/x.manifest.json")
        self.assertEqual(self.store.read("p/x.manifest.json"), b'{"a": 1}')
        head = self.store.head("p/x.manifest.json")
        self.assertEqual(head["size"], 8)
        self.assertEqual(head["checksumAlgorithm"], "SHA256")
        self.assertEqual(head["checksum"], hashlib.sha256(b'{"a": 1}').hexdigest())
        # a write in progress is not listed
        with open(os.path.join(self.root, "p", ".y.partial"), "wb") as fh:
            fh.write(b"half")
        os.makedirs(os.path.join(self.root, "p", "sub"))
        listed = self.store.list("p")
        self.assertEqual([o.key for o in listed], ["p/x.manifest.json"])
        self.assertEqual(listed[0].size, 8)
        self.assertEqual(os.listdir(os.path.join(self.root, "p")).count(".x.manifest.json.partial"), 0)
        self.store.delete("p/x.manifest.json")
        self.store.delete("p/x.manifest.json")  # idempotent
        self.assertEqual(self.store.list("p"), [])
        self.assertEqual(self.store.list("no-such-folder"), [])

    def test_open_read_and_folders(self):
        os.makedirs(os.path.join(self.root, "a"))
        os.makedirs(os.path.join(self.root, "b"))
        with open(os.path.join(self.root, "a", "f"), "wb") as fh:
            fh.write(b"abcdef")
        reader = self.store.open_read("a/f")
        self.assertEqual(reader.read(4) + reader.read(4), b"abcdef")
        reader.close()
        self.assertEqual(self.store.folders(), ["a", "b"])
        with self.assertRaises(StoreError):
            self.store.open_read("a/missing")

    def test_keys_cannot_leave_the_folder(self):
        for key in ("../etc/passwd", "p/../../x", "/etc/passwd"):
            with self.assertRaises(StoreError, msg=key):
                self.store.read(key)
            with self.assertRaises(StoreError, msg=key):
                self.store.delete(key)

    def test_compare_stored(self):
        digest = {"size": 5, "sha256": "aa"}
        ok = {"size": 5, "checksumAlgorithm": "SHA256", "checksum": "aa"}
        self.assertEqual(compare_stored("volume", digest, ok), [])
        self.assertTrue(compare_stored("volume", digest, dict(ok, checksum="bb")))
        self.assertTrue(compare_stored("volume", digest, dict(ok, size=4)))
        self.assertTrue(compare_stored("volume", digest, {"size": 5, "checksumAlgorithm": None, "checksum": None}))


class TestVolumeCleanup(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = self.tmp.name
        self.now = datetime.now(UTC).replace(microsecond=0)
        self.env = {"BACKUP_PROVIDER": "volume", "BACKUP_DIR": self.root, "BACKUP_PREFIX": PREFIX,
                    "BACKUP_SOURCE": SOURCE, "RETENTION_KEEP_DAILY": "7", "RETENTION_KEEP_WEEKLY": "4",
                    "RETENTION_MAX_AGE_HOURS": "36"}

    def run_cleanup(self, **env):
        out = io.StringIO()
        with mock.patch.dict(os.environ, dict(self.env, **env), clear=True), contextlib.redirect_stdout(out):
            rc = cleanup.main()
        return rc, out.getvalue()

    def files(self, prefix=PREFIX):
        return sorted(os.listdir(os.path.join(self.root, prefix)))

    def test_no_bucket_needed(self):
        rc, out = self.run_cleanup()
        self.assertEqual(rc, 1, out)  # empty folder: stale, not a config error
        self.assertIn("REFUSING: STALE", out)

    def test_real_run_keeps_gfs_set_and_everything_unverified(self):
        newest = self.now - timedelta(hours=2)
        names = [write_backup(self.root, newest - timedelta(days=i)) for i in range(40)]
        foreign = write_backup(self.root, self.now - timedelta(days=50), source="other.gvc.cpln.local")
        bare = write_backup(self.root, self.now - timedelta(days=51), manifest=False)
        grown = write_backup(self.root, self.now - timedelta(days=52), corrupt_after=True)
        other_folder = write_backup(self.root, self.now - timedelta(days=60), prefix="other-postgres")
        partial = os.path.join(self.root, PREFIX, ".postgres-x.sql.gz.partial")
        with open(partial, "wb") as fh:
            fh.write(b"half")

        rc, out = self.run_cleanup(RETENTION_DRY_RUN="true")
        self.assertEqual(rc, 0, out)
        before = self.files()
        self.assertEqual(len(before), 40 * 2 + 2 + 1 + 2 + 1)

        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 0, out)
        after = self.files()
        expected_keep = r.select_keep(
            [r.Backup(n, r.stamp_to_datetime(r.DUMP_RE.match(n).group(1)), None, None) for n in names], 7, 4)
        kept = [n for n in names if n in after]
        self.assertEqual(sorted(kept), sorted(expected_keep))
        for n in kept:
            self.assertIn(n + ".manifest.json", after)
        for n in set(names) - set(kept):
            self.assertNotIn(n + ".manifest.json", after)
        for n in (foreign, bare, grown):
            self.assertIn(n, after)
        self.assertTrue(os.path.exists(partial))
        self.assertEqual(self.files("other-postgres"), [other_folder, other_folder + ".manifest.json"])
        self.assertIn("unverified=3", out)

    def test_manifest_without_read_back_is_unverified(self):
        newest = self.now - timedelta(hours=2)
        name = write_backup(self.root, newest)
        path = os.path.join(self.root, PREFIX, name + ".manifest.json")
        with open(path) as fh:
            m = json.load(fh)
        m["stored"]["checksum"] = "0" * 64
        with open(path, "w") as fh:
            json.dump(m, fh)
        rc, out = self.run_cleanup(RETENTION_DRY_RUN="false")
        self.assertEqual(rc, 1, out)
        self.assertIn("no sha256 read-back", out)
        self.assertIn(name, self.files())


if __name__ == "__main__":
    unittest.main()
