"""The mysql engine: dump names, the end marker, and the restore helpers (no network)."""

import gzip
import os
import sys
import unittest

os.environ["BACKUP_ENGINE"] = "mysql"

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "lib"))

from dbbackup import engine, restorelib  # noqa: E402
from dbbackup import retention as r  # noqa: E402
from dbbackup import verify as v  # noqa: E402
from mybackup import restore as rs  # noqa: E402

MYSQL_HEAD = (b"-- MySQL dump 10.13  Distrib 9.7.4, for Linux (x86_64)\n--\n"
              b"-- Host: rel-mysql.gvc.cpln.local    Database: app db\n"
              b"-- ------------------------------------------------------\n"
              b"-- Server version\t9.7.4\n\n")
MARIADB_HEAD = (b"/*M!999999\\- enable the sandbox mode */ \n"
                b"-- MariaDB dump 10.19-11.8.10-MariaDB, for debian-linux-gnu (x86_64)\n--\n"
                b"-- Host: rel-mariadb.gvc.cpln.local    Database: shop\n"
                b"-- ------------------------------------------------------\n"
                b"-- Server version\t11.8.10-MariaDB-ubu2404\n\n")


def digest_of(sql):
    verifier = v.StreamVerifier(with_crc64nvme=False)
    verifier.feed(gzip.compress(sql))
    return verifier.finish()


class EngineTest(unittest.TestCase):
    def test_engine_is_mysql(self):
        self.assertEqual(engine.current().name, "mysql")
        self.assertEqual(engine.current().exit_key, "dumpExit")

    def test_dump_names(self):
        self.assertTrue(r.DUMP_RE.match("mysql-2026-12-31T02-00-00Z.sql.gz"))
        self.assertIsNone(r.DUMP_RE.match("postgres-2026-12-31T02-00-00Z.sql.gz"))
        self.assertIsNone(r.DUMP_RE.match("mysql-2026-12-31T02-00-00Z.sql"))
        self.assertEqual(restorelib.newest_first(
            ["mysql-2026-12-30T02-00-00Z.sql.gz", "notes.txt", "mysql-2026-12-31T02-00-00Z.sql.gz"]),
            ["mysql-2026-12-31T02-00-00Z.sql.gz", "mysql-2026-12-30T02-00-00Z.sql.gz"])

    def test_unknown_engine_is_refused(self):
        with self.assertRaises(ValueError):
            engine.current({"BACKUP_ENGINE": "oracle"})

    def test_manifest_records_the_dump_exit(self):
        manifest = v.build_manifest(dump="d", timestamp="t", finished_at="f", source="s", provider="volume",
                                    digest={"size": 1, "sha256": "x"}, stored={}, dump_exit=0, image=None)
        self.assertEqual(manifest["checks"]["dumpExit"], 0)
        self.assertNotIn("pgDumpallExit", manifest["checks"])


class EndMarkerTest(unittest.TestCase):
    def test_complete_dump(self):
        self.assertTrue(digest_of(MYSQL_HEAD + b"CREATE TABLE t (i int);\n\n-- Dump completed on 2026-12-31  2:00:03\n")["endMarker"])
        self.assertTrue(digest_of(MARIADB_HEAD + b"-- Dump completed on 2026-12-31  2:00:03\n\n")["endMarker"])
        self.assertTrue(digest_of(b"-- Dump completed\n")["endMarker"])

    def test_cut_dump(self):
        self.assertFalse(digest_of(MYSQL_HEAD + b"CREATE TABLE t (i int);\n")["endMarker"])
        self.assertFalse(digest_of(b"")["endMarker"])

    def test_marker_must_be_last(self):
        self.assertFalse(digest_of(b"-- Dump completed on 2026-12-31\nINSERT INTO t VALUES (1);\n")["endMarker"])

    def test_postgres_marker_is_not_a_mysql_dump(self):
        self.assertFalse(digest_of(b"--\n-- PostgreSQL database cluster dump complete\n--\n")["endMarker"])

    def test_truncated_gzip(self):
        verifier = v.StreamVerifier(with_crc64nvme=False)
        verifier.feed(gzip.compress(b"x" * 100000 + b"\n-- Dump completed\n")[:-20])
        digest = verifier.finish()
        self.assertFalse(digest["inflateComplete"])
        self.assertFalse(digest["endMarker"])


class RestoreHelpersTest(unittest.TestCase):
    def test_versions(self):
        self.assertEqual(rs.parse_version("9.7.4"), ("mysql", (9, 7)))
        self.assertEqual(rs.parse_version("8.0.44-0ubuntu0"), ("mysql", (8, 0)))
        self.assertEqual(rs.parse_version("11.8.10-MariaDB-ubu2404"), ("mariadb", (11, 8)))
        self.assertIsNone(rs.parse_version("unknown"))
        self.assertEqual(rs.dump_server(MYSQL_HEAD), ("mysql", (9, 7)))
        self.assertEqual(rs.dump_server(MARIADB_HEAD), ("mariadb", (11, 8)))
        self.assertIsNone(rs.dump_server(b"-- nothing here\n"))

    def test_database_name(self):
        self.assertEqual(rs.dump_database(MYSQL_HEAD), "app db")
        self.assertEqual(rs.dump_database(MARIADB_HEAD), "shop")
        self.assertIsNone(rs.dump_database(b"-- Host: h    Database: \n"))
        self.assertIsNone(rs.dump_database(b""))

    def test_version_refusal(self):
        mysql97, mysql84 = ("mysql", (9, 7)), ("mysql", (8, 4))
        maria118, maria1011 = ("mariadb", (11, 8)), ("mariadb", (10, 11))
        self.assertIsNone(rs.version_refusal(mysql84, mysql97))
        self.assertIsNone(rs.version_refusal(mysql97, mysql97))
        self.assertIsNone(rs.version_refusal(maria1011, maria118))
        self.assertIn("newer", rs.version_refusal(mysql97, mysql84))
        self.assertIn("newer", rs.version_refusal(maria118, maria1011))
        self.assertIn("MariaDB 11.8", rs.version_refusal(mysql97, maria118))
        self.assertIn("MySQL 9.7", rs.version_refusal(maria118, mysql97))
        self.assertIsNone(rs.version_refusal(None, mysql97))

    def test_error_lines(self):
        lines = ["mysql: [Warning] Using a password on the command line interface can be insecure.",
                 "ERROR 1050 (42S01) at line 25: Table 't' already exists"]
        self.assertEqual(rs.error_lines(lines), lines[1:])
        self.assertEqual(rs.error_lines([]), [])

    def test_quote_literal(self):
        self.assertEqual(rs.quote_literal("app"), "'app'")
        self.assertEqual(rs.quote_literal("a'b\\c"), "'a\\'b\\\\c'")


if __name__ == "__main__":
    unittest.main()
