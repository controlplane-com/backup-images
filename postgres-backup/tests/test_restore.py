"""Restore helpers (no network, no database)."""

import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "lib"))

from pgbackup import restore as rs  # noqa: E402

GLOBALS = b"""--
-- PostgreSQL database cluster dump
--

\\restrict abc

SET default_transaction_read_only = off;

--
-- Roles
--

CREATE ROLE app;
ALTER ROLE app WITH NOSUPERUSER INHERIT LOGIN PASSWORD 'SCRAM-SHA-256$4096:app';
CREATE ROLE root;
ALTER ROLE root WITH SUPERUSER INHERIT CREATEROLE LOGIN PASSWORD 'SCRAM-SHA-256$4096:old';
ALTER ROLE root SET search_path TO 'public';
CREATE ROLE rooter;
ALTER ROLE rooter WITH NOSUPERUSER LOGIN PASSWORD 'SCRAM-SHA-256$4096:rooter';

\\unrestrict abc

"""
DATA = b"""\\connect app

COPY public.t (line) FROM stdin;
CREATE ROLE root;
ALTER ROLE root WITH SUPERUSER PASSWORD 'x';
\\.
"""


def run_filter(role, data, step):
    f = rs.GlobalsFilter(role)
    out = b"".join(f.feed(data[i:i + step]) for i in range(0, len(data), step)) + f.finish()
    return out, f.dropped


class TestGlobalsFilter(unittest.TestCase):
    def test_drops_only_the_connecting_role_in_the_globals(self):
        expected = (GLOBALS
                    .replace(b"CREATE ROLE root;\n", b"")
                    .replace(b"ALTER ROLE root WITH SUPERUSER INHERIT CREATEROLE LOGIN PASSWORD 'SCRAM-SHA-256$4096:old';\n", b"")
                    + DATA)
        for step in (1, 7, 64, 1 << 20):
            out, dropped = run_filter("root", GLOBALS + DATA, step)
            self.assertEqual(out, expected, "step %d" % step)
            self.assertEqual(dropped, 2)
        self.assertIn(b"ALTER ROLE root SET search_path", expected)
        self.assertIn(b"CREATE ROLE rooter;", expected)
        self.assertIn(b"PASSWORD 'SCRAM-SHA-256$4096:app'", expected)

    def test_keep_roles_are_dropped_too(self):
        f = rs.GlobalsFilter("root", ["app", "root", "", "missing"])
        out = f.feed(GLOBALS + DATA) + f.finish()
        self.assertEqual(f.dropped, 4)
        self.assertNotIn(b"CREATE ROLE app;", out)
        self.assertNotIn(b"PASSWORD 'SCRAM-SHA-256$4096:app'", out)
        self.assertIn(b"CREATE ROLE rooter;", out)
        self.assertTrue(out.endswith(DATA))

    def test_role_absent_from_the_dump_changes_nothing(self):
        out, dropped = run_filter("admin", GLOBALS + DATA, 13)
        self.assertEqual(out, GLOBALS + DATA)
        self.assertEqual(dropped, 0)

    def test_quoted_role_name(self):
        dump = b'CREATE ROLE "My User";\nALTER ROLE "My User" WITH LOGIN PASSWORD \'p\';\nCREATE ROLE other;\n'
        out, dropped = run_filter("My User", dump, 5)
        self.assertEqual(out, b"CREATE ROLE other;\n")
        self.assertEqual(dropped, 2)

    def test_no_trailing_newline_and_no_connect(self):
        out, _ = run_filter("root", b"CREATE ROLE a;\nSELECT 1", 3)
        self.assertEqual(out, b"CREATE ROLE a;\nSELECT 1")


class TestHelpers(unittest.TestCase):
    def test_dump_major(self):
        head = b"--\n-- PostgreSQL database cluster dump\n--\n\n-- Dumped from database version 18.7 (Debian)\n"
        self.assertEqual(rs.dump_major(head), 18)
        self.assertEqual(rs.dump_major(b"-- Dumped from database version 19beta1\n"), 19)
        self.assertIsNone(rs.dump_major(b"SELECT 1;"))
        self.assertIsNone(rs.dump_major(b""))

    def test_classify_errors(self):
        lines = [
            'psql:<stdin>:14: ERROR:  role "postgres" already exists',
            'psql:<stdin>:30: ERROR:  database "app" already exists',
            'psql:<stdin>:99: ERROR:  relation "big" already exists',
            'psql:<stdin>:120: ERROR:  duplicate key value violates unique constraint "t_pkey"',
            "psql:<stdin>:121: WARNING:  no privileges could be revoked",
            'psql: error: connection to server failed: FATAL:  password authentication failed for user "root"',
            "",
        ]
        ignored, fatal = rs.classify_errors(lines)
        self.assertEqual(ignored, lines[:2])
        self.assertEqual(fatal, [lines[2], lines[3], lines[5]])

    def test_manifest_check(self):
        ok = {"complete": True, "dump": "d", "size": 3, "sha256": "aa", "source": "anything"}
        self.assertIsNone(rs.check_manifest_for_restore(ok, "d"))
        self.assertTrue(rs.check_manifest_for_restore(dict(ok, complete=False), "d"))
        self.assertTrue(rs.check_manifest_for_restore(ok, "other"))
        self.assertTrue(rs.check_manifest_for_restore(dict(ok, sha256=None), "d"))
        self.assertTrue(rs.check_manifest_for_restore([], "d"))

    def test_newest_first(self):
        names = ["postgres-2026-12-01T02-00-00Z.sql.gz", "notes.txt", "postgres-2026-12-30T02-00-00Z.sql.gz",
                 "postgres-2026-12-15T02-00-00Z.sql.gz"]
        self.assertEqual(rs.newest_first(names), [names[2], names[3], names[0]])


if __name__ == "__main__":
    unittest.main()
