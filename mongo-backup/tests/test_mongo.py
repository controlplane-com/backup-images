"""Unit tests of the mongo engine in the shared library and of the MongoDB helpers."""

import gzip
import os
import sys
import tempfile
import unittest

os.environ["BACKUP_ENGINE"] = "mongo"
_HERE = os.path.dirname(os.path.abspath(__file__))
for _p in ("/usr/local/lib/dbbackup", os.path.join(_HERE, "..", "..", "lib"),
           "/usr/local/lib/mongobackup", os.path.join(_HERE, "..", "lib")):
    if os.path.isdir(_p) and _p not in sys.path:
        sys.path.insert(0, _p)

from dbbackup import engine  # noqa: E402
from dbbackup import restorelib  # noqa: E402
from dbbackup import retention as r  # noqa: E402
from dbbackup.verify import StreamVerifier  # noqa: E402
from mongobackup import conn as mc  # noqa: E402
from mongobackup import restore as rs  # noqa: E402

# the first bytes of a real `mongodump --archive` of MongoDB 9.0.9 (Database Tools 100.20.1)
HEAD = (b"\x6d\xe2\x99\x81g\x00\x00\x00\x10concurrent_collections\x00\x04\x00\x00\x00"
        b"\x02version\x00\x04\x00\x00\x000.1\x00"
        b"\x02server_version\x00\x06\x00\x00\x009.0.9\x00"
        b"\x02tool_version\x00\x09\x00\x00\x00100.20.1\x00\x00")
TERMINATOR = b"\xff\xff\xff\xff"


def digest_of(plain):
    v = StreamVerifier(with_crc64nvme=False)
    v.feed(gzip.compress(plain))
    return v.finish()


class EngineTest(unittest.TestCase):
    def test_engine(self):
        e = engine.current()
        self.assertEqual((e.name, e.tool, e.exit_key, e.dump_suffix, e.content),
                         ("mongo", "mongodump", "dumpExit", "archive.gz", "archive"))

    def test_sql_engines_keep_their_suffix(self):
        for name in ("postgres", "mysql"):
            e = engine.current({"BACKUP_ENGINE": name})
            self.assertEqual((e.dump_suffix, e.content), ("sql.gz", "SQL"))
            self.assertTrue(engine.dump_re(e).match("%s-2026-12-31T02-00-00Z.sql.gz" % name))

    def test_dump_names(self):
        self.assertTrue(r.DUMP_RE.match("mongo-2027-01-01T02-00-00Z.archive.gz"))
        self.assertIsNone(r.DUMP_RE.match("mongo-2027-01-01T02-00-00Z.sql.gz"))
        self.assertIsNone(r.DUMP_RE.match("mongo-2027-01-01T02-00-00Z.archive.gz.manifest.json"))
        self.assertIsNone(r.DUMP_RE.match("mysql-2027-01-01T02-00-00Z.archive.gz"))
        self.assertEqual(restorelib.newest_first(
            ["mongo-2026-12-31T02-00-00Z.archive.gz", "x.txt", "mongo-2027-01-01T02-00-00Z.archive.gz"]),
            ["mongo-2027-01-01T02-00-00Z.archive.gz", "mongo-2026-12-31T02-00-00Z.archive.gz"])


class EndMarkerTest(unittest.TestCase):
    def test_complete_archive(self):
        self.assertTrue(digest_of(HEAD + b"body" + TERMINATOR)["endMarker"])

    def test_truncated_archive(self):
        self.assertFalse(digest_of(HEAD + b"body")["endMarker"])
        self.assertFalse(digest_of(HEAD + b"body" + TERMINATOR + b"\n")["endMarker"])
        self.assertFalse(digest_of(b"")["endMarker"])

    def test_sql_marker_is_not_an_archive_end(self):
        self.assertFalse(digest_of(b"-- Dump completed on 2026-12-31  2:00:03\n")["endMarker"])

    def test_cut_gzip(self):
        v = StreamVerifier(with_crc64nvme=False)
        v.feed(gzip.compress(HEAD + os.urandom(4096) + TERMINATOR)[:-20])
        d = v.finish()
        self.assertFalse(d["inflateComplete"])
        self.assertFalse(d["endMarker"])

    def test_head_is_kept(self):
        v = StreamVerifier(with_crc64nvme=False)
        v.feed(gzip.compress(HEAD + b"x" * 10000 + TERMINATOR))
        v.finish()
        self.assertTrue(v.head.startswith(HEAD))


class RestoreHelpersTest(unittest.TestCase):
    def test_head(self):
        self.assertTrue(rs.is_archive(HEAD))
        self.assertFalse(rs.is_archive(b"-- MySQL dump"))
        self.assertFalse(rs.is_archive(b""))
        self.assertEqual(rs.dump_server(HEAD), (9, 0))
        self.assertEqual(rs.dump_tool(HEAD), "100.20.1")
        self.assertIsNone(rs.dump_server(b"\x6d\xe2\x99\x81 nothing"))

    def test_parse_version(self):
        self.assertEqual(rs.parse_version("9.0.9"), (9, 0))
        self.assertEqual(rs.parse_version("8.3.18-rc0"), (8, 3))
        self.assertIsNone(rs.parse_version("unknown"))
        self.assertIsNone(rs.parse_version(None))

    def test_version_refusal(self):
        self.assertIsNone(rs.version_refusal((8, 3), (9, 0)))
        self.assertIsNone(rs.version_refusal((9, 0), (9, 0)))
        self.assertIsNone(rs.version_refusal(None, (9, 0)))
        reason = rs.version_refusal((9, 0), (8, 3))
        self.assertIn("MongoDB 9.0", reason)
        self.assertIn("target is MongoDB 8.3", reason)
        self.assertIsNotNone(rs.version_refusal((10, 0), (9, 5)))

    def test_summary_and_failures(self):
        ok = ["2027-01-01T15:16:22.820+0000\tindex: ...",
              "2027-01-01T15:16:22.856+0000\t5001 document(s) restored successfully. 0 document(s) failed to restore."]
        self.assertEqual(rs.summary(ok), (5001, 0))
        self.assertEqual(rs.failure_lines(ok), [])
        bad = ["2027-01-01T15:16:23.014+0000\tFailed: other.t: error restoring from archive on stdin: bulk write exception",
               "2027-01-01T15:16:23.014+0000\t0 document(s) restored successfully. 1 document(s) failed to restore."]
        self.assertEqual(rs.summary(bad), (0, 1))
        self.assertEqual(len(rs.failure_lines(bad)), 1)
        self.assertIsNone(rs.summary(["error connecting to host: auth error"]))
        # a collection or document text that merely contains the word is not a failure line
        self.assertEqual(rs.failure_lines(["restoring `shop.Failed:items` from archive"]), [])


class ConnTest(unittest.TestCase):
    def test_host_user_password(self):
        c = mc.from_env({"MONGO_HOST": "db.gvc.cpln.local", "MONGO_USER": "root", "MONGO_PASSWORD": ' p@ss:"w/rd#\\1 '})
        self.assertEqual(c.source, "db.gvc.cpln.local")
        self.assertEqual(c.args, ["--host", "db.gvc.cpln.local", "--port", "27017",
                                  "--username", "root", "--authenticationDatabase", "admin"])
        self.assertNotIn("p@ss", " ".join(c.args))
        self.assertEqual(mc.config_text(c), 'password: " p@ss:\\"w/rd#\\\\1 "\n')
        self.assertEqual(mc.client_kwargs(c), {"host": "db.gvc.cpln.local", "port": 27017, "username": "root",
                                               "password": ' p@ss:"w/rd#\\1 ', "authSource": "admin",
                                               "directConnection": True})

    def test_unicode_password_is_not_escaped(self):
        c = mc.from_env({"MONGO_HOST": "h", "MONGO_USER": "u", "MONGO_PASSWORD": "pä😀"})
        self.assertEqual(mc.config_text(c), 'password: "pä😀"\n')

    def test_replica_set(self):
        c = mc.from_env({"MONGO_HOST": "db", "MONGO_PORT": "27018", "MONGO_RS": "rs0"})
        self.assertEqual(c.args, ["--host", "rs0/db:27018"])
        self.assertEqual(mc.config_text(c), "")
        self.assertEqual(mc.client_kwargs(c), {"host": "db", "port": 27018, "replicaSet": "rs0"})

    def test_uri_wins(self):
        c = mc.from_env({"MONGO_URI": "mongodb://u:p%40w@a:27017,b:27017/?replicaSet=rs0", "MONGO_USER": "ignored"})
        self.assertEqual(c.args, [])
        self.assertEqual(c.source, "a:27017,b:27017")
        self.assertEqual(mc.config_text(c), 'uri: "mongodb://u:p%40w@a:27017,b:27017/?replicaSet=rs0"\n')

    def test_refusals(self):
        for env in ({}, {"MONGO_HOST": "h", "MONGO_PORT": "x"}, {"MONGO_HOST": "h", "MONGO_USER": "u"},
                    {"MONGO_URI": "postgres://h"}):
            with self.assertRaises(ValueError):
                mc.from_env(env)

    def test_config_file_is_private(self):
        c = mc.from_env({"MONGO_HOST": "h", "MONGO_USER": "u", "MONGO_PASSWORD": "pw"})
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "tool.yaml")
            mc.write_config(path, c)
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            with open(path) as fh:
                self.assertEqual(fh.read(), 'password: "pw"\n')


if __name__ == "__main__":
    unittest.main()
