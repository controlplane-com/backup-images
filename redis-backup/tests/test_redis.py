"""Unit tests of the redis engine in the shared library and of the Redis helpers."""

import gzip
import io
import os
import stat
import subprocess
import sys
import tempfile
import unittest

os.environ["BACKUP_ENGINE"] = "redis"
_HERE = os.path.dirname(os.path.abspath(__file__))
for _p in ("/usr/local/lib/dbbackup", os.path.join(_HERE, "..", "..", "lib"),
           "/usr/local/lib/redisbackup", os.path.join(_HERE, "..", "lib")):
    if os.path.isdir(_p) and _p not in sys.path:
        sys.path.insert(0, _p)

from dbbackup import engine  # noqa: E402
from dbbackup import restorelib  # noqa: E402
from dbbackup import retention as r  # noqa: E402
from dbbackup import verify  # noqa: E402
from dbbackup.verify import StreamVerifier  # noqa: E402
from redisbackup import conn as rc  # noqa: E402
from redisbackup import resp  # noqa: E402
from redisbackup import server as sv  # noqa: E402

# the first bytes of a real RDB of Redis 8.12.2, and a footer: end-of-file opcode, checksum
HEAD = b"REDIS0017\xfa\tredis-ver\x068.12.2\xfa\nredis-bits\xc0@\xfe\x00\xfb\x01\x00\x00\x01a\xc0\x01"
FOOTER = b"\xff\xef\x07\xc4\x1cPY\xfe\xc5"
MARK = b"97a76f467b5ec8ed8c37a59f71c20ad5208b6e46"
_RDB_DUMP = os.path.join(_HERE, "..", "bin", "redis-rdb-dump")
if not os.path.exists(_RDB_DUMP):
    _RDB_DUMP = "/usr/local/bin/redis-rdb-dump"


def digest_of(plain):
    v = StreamVerifier(with_crc64nvme=False)
    v.feed(gzip.compress(plain))
    return v.finish()


class EngineTest(unittest.TestCase):
    def test_engine(self):
        e = engine.current()
        self.assertEqual((e.name, e.tool, e.exit_key, e.dump_suffix, e.content),
                         ("redis", "redis-cli", "dumpExit", "rdb.gz", "RDB"))

    def test_other_engines_keep_their_names(self):
        for name, suffix in (("postgres", "sql.gz"), ("mysql", "sql.gz"), ("mongo", "archive.gz")):
            e = engine.current({"BACKUP_ENGINE": name})
            self.assertEqual(e.dump_suffix, suffix)
            self.assertTrue(engine.dump_re(e).match("%s-2026-12-31T02-00-00Z.%s" % (name, suffix)))

    def test_dump_names(self):
        self.assertTrue(r.DUMP_RE.match("redis-2027-01-01T02-00-00Z.rdb.gz"))
        self.assertIsNone(r.DUMP_RE.match("redis-2027-01-01T02-00-00Z-node-0.rdb.gz"))
        self.assertIsNone(r.DUMP_RE.match("redis-2027-01-01T02-00-00Z.rdb.gz.manifest.json"))
        self.assertIsNone(r.DUMP_RE.match("mongo-2027-01-01T02-00-00Z.rdb.gz"))
        self.assertEqual(restorelib.newest_first(
            ["redis-2026-12-31T02-00-00Z.rdb.gz", "x.txt", "redis-2027-01-01T02-00-00Z.rdb.gz"]),
            ["redis-2027-01-01T02-00-00Z.rdb.gz", "redis-2026-12-31T02-00-00Z.rdb.gz"])


class EndMarkerTest(unittest.TestCase):
    def test_complete_rdb(self):
        d = digest_of(HEAD + b"body" * 3000 + FOOTER)
        self.assertTrue(d["endMarker"])
        self.assertEqual(d["dumpInfo"], {"rdbVersion": 17})

    def test_smallest_rdb(self):
        self.assertTrue(digest_of(b"REDIS0011" + FOOTER)["endMarker"])

    def test_truncated_rdb(self):
        for plain in (HEAD + b"body", HEAD + b"body" + FOOTER[:-1], HEAD + b"body" + FOOTER + b"\n", b"", FOOTER):
            d = digest_of(plain)
            self.assertFalse(d["endMarker"], plain[-12:])
            self.assertNotIn("dumpInfo", d)

    def test_end_mark_left_in_the_stream_is_not_a_complete_rdb(self):
        self.assertFalse(digest_of(HEAD + b"body" + FOOTER + MARK)["endMarker"])

    def test_a_footer_without_the_header_is_not_an_rdb(self):
        self.assertFalse(digest_of(b"-- SQL\n" + b"x" * 5000 + FOOTER)["endMarker"])
        self.assertFalse(digest_of(b"REDISxxxx" + b"x" * 50 + FOOTER)["endMarker"])

    def test_cut_gzip(self):
        v = StreamVerifier(with_crc64nvme=False)
        v.feed(gzip.compress(HEAD + os.urandom(4096) + FOOTER)[:-20])
        d = v.finish()
        self.assertFalse(d["inflateComplete"])
        self.assertFalse(d["endMarker"])

    def test_rdb_version(self):
        self.assertEqual(verify.rdb_version(HEAD), 17)
        self.assertEqual(verify.rdb_version(b"REDIS0011\xfa"), 11)
        for head in (b"", b"REDIS001", b"REDIS00x1\xfa", b"\x6d\xe2\x99\x81REDIS0011", None):
            self.assertIsNone(verify.rdb_version(head))


class ManifestTest(unittest.TestCase):
    def build(self, digest, dump_info=None):
        return verify.build_manifest(
            dump="redis-2027-01-01T02-00-00Z.rdb.gz", timestamp="2027-01-01T02:00:00Z",
            finished_at="2027-01-01T02:00:05Z", source="rel-redis", provider="volume", digest=digest,
            stored={"size": digest["size"]}, dump_exit=0, image=None, dump_info=dump_info)

    def test_dump_info(self):
        digest = digest_of(HEAD + FOOTER)
        m = self.build(digest, {"serverName": "redis", "serverVersion": "8.12.2", "keys": 7})
        self.assertEqual(m["dumpInfo"], {"rdbVersion": 17, "serverName": "redis", "serverVersion": "8.12.2", "keys": 7})
        self.assertEqual(m["checks"]["dumpExit"], 0)
        self.assertEqual(self.build(digest)["dumpInfo"], {"rdbVersion": 17})


class ServerHelpersTest(unittest.TestCase):
    REDIS = "# Server\r\nredis_version:8.12.2\r\nredis_mode:standalone\r\n# Replication\r\nrole:master\r\n" \
            "# Cluster\r\ncluster_enabled:0\r\n# Keyspace\r\ndb0:keys=5,expires=1,avg_ttl=485037,subexpiry=0\r\n" \
            "db3:keys=2,expires=0,avg_ttl=0\r\ndb7:keys=0,expires=0\r\n"
    VALKEY = b"# Server\r\nredis_version:7.2.4\r\nserver_name:valkey\r\nvalkey_version:8.1.13\r\n# Keyspace\r\n"

    def test_info(self):
        info = sv.parse_info(self.REDIS)
        self.assertEqual((info["role"], info["cluster_enabled"]), ("master", "0"))
        self.assertEqual(sv.keyspace(info), {0: 5, 3: 2})
        self.assertEqual(sv.held_text(sv.keyspace(info)), "db0 (5), db3 (2)")
        self.assertEqual(sv.identity(info), ("redis", "8.12.2"))
        self.assertEqual(sv.label(sv.identity(info)), "Redis 8.12.2")
        self.assertEqual(sv.dump_info(info), {"serverName": "redis", "serverVersion": "8.12.2", "keys": 7})
        self.assertEqual(sv.server_binary(sv.identity(info)), "redis-server")

    def test_valkey(self):
        info = sv.parse_info(self.VALKEY)
        self.assertEqual(sv.identity(info), ("valkey", "8.1.13"))
        self.assertEqual(sv.label(sv.identity(info)), "Valkey 8.1.13")
        self.assertEqual(sv.keyspace(info), {})
        self.assertEqual(sv.dump_info(info), {"serverName": "valkey", "serverVersion": "8.1.13", "keys": 0})
        self.assertEqual(sv.server_binary(sv.identity(info)), "valkey-server")

    def test_eof_mark(self):
        self.assertEqual(sv.eof_mark_length(HEAD + FOOTER + MARK), 40)
        self.assertEqual(sv.eof_mark_length(HEAD + FOOTER), 0)
        self.assertEqual(sv.eof_mark_length(FOOTER + MARK[:-1] + b"Z"), 0)
        self.assertEqual(sv.eof_mark_length(b"\x00" + FOOTER[1:] + MARK), 0)
        self.assertEqual(sv.eof_mark_length(MARK), 0)
        self.assertEqual(sv.eof_mark_length(b""), 0)

    def test_tool_version(self):
        self.assertEqual(sv.tool_version("Redis server v=8.12.2 sha=00000000:1 malloc=jemalloc-5.3.0 bits=64"), "8.12.2")
        self.assertEqual(sv.tool_version("Valkey server v=8.1.13 sha=00000000:0"), "8.1.13")
        self.assertEqual(sv.tool_version(""), "?")

    def test_load_refusal(self):
        text = "11:M 01 Jan 2027 23:20:56.094 # Can't handle RDB format version 17\n11:M ... # Fatal error loading the DB"
        reason = sv.load_refusal(text, 17, "valkey-server 8.1.13", 16)
        self.assertIn("valkey-server 8.1.13 cannot load the dump", reason)
        self.assertIn("RDB format version is 17", reason)
        reason = sv.load_refusal("FATAL: Data file was created with a Redis server configured to handle "
                                 "more than 16 databases. Exiting\n", 17, "redis-server 8.12.2", 16)
        self.assertIn("the target has 16 databases", reason)
        self.assertIsNone(sv.load_refusal("Ready to accept connections unix", 17, "redis-server 8.12.2", 16))
        self.assertIsNone(sv.load_refusal("", None, "x", 16))

    def test_restore_refusal(self):
        for text in ("ERR Bad data format", "ERR DUMP payload version or checksum are wrong"):
            reason = sv.restore_refusal(text, "Redis 7.4.1", "redis-server 8.12.2")
            self.assertIn("the target server is older than the dump's format", reason)
            self.assertIn("Redis 7.4.1", reason)
            self.assertIn("redis-server 8.12.2", reason)
        self.assertIsNone(sv.restore_refusal("OOM command not allowed when used memory > 'maxmemory'.", "a", "b"))
        self.assertIsNone(sv.restore_refusal("BUSYKEY Target key name already exists.", "a", "b"))

    def test_key_text(self):
        self.assertEqual(sv.key_text(b"user:1"), "user:1")
        self.assertEqual(sv.key_text(b"\xff\x00k"), "\\xff\x00k")
        self.assertEqual(len(sv.key_text(b"k" * 500)), 80)


class ConnTest(unittest.TestCase):
    def test_target(self):
        t = rc.target_from_env({"REDIS_HOST": " rel-redis.gvc.cpln.local ", "REDIS_PASSWORD": " p w "})
        self.assertEqual(t, ("rel-redis.gvc.cpln.local", 6379, " p w "))
        self.assertEqual(rc.target_from_env({"REDIS_HOST": "h", "REDIS_PORT": "6380", "REDIS_PASSWORD": ""}),
                         ("h", 6380, None))

    def test_sentinel(self):
        self.assertIsNone(rc.sentinel_from_env({"REDIS_HOST": "h"}))
        self.assertEqual(rc.sentinel_from_env({"REDIS_SENTINEL_HOST": "s"}), ("s", 26379, None, "mymaster"))
        self.assertEqual(rc.sentinel_from_env({"REDIS_SENTINEL_HOST": "s", "REDIS_SENTINEL_PORT": "5000",
                                               "REDIS_SENTINEL_PASSWORD": "pw", "REDIS_MASTER_NAME": "main"}),
                         ("s", 5000, "pw", "main"))

    def test_refusals(self):
        for env in ({}, {"REDIS_HOST": "h", "REDIS_PORT": "x"}, {"REDIS_HOST": "h", "REDIS_PORT": "0"}):
            with self.assertRaises(ValueError):
                rc.target_from_env(env)
        with self.assertRaises(ValueError):
            rc.sentinel_from_env({"REDIS_SENTINEL_HOST": "s", "REDIS_SENTINEL_PORT": "70000"})

    def test_master_address(self):
        class Fake:
            def __init__(self, reply):
                self.reply = reply

            def call(self, *command):
                self.command = command
                return self.reply

        fake = Fake([b"10.0.0.7", b"6379"])
        self.assertEqual(rc.master_address(fake, "mymaster"), ("10.0.0.7", 6379))
        self.assertEqual(fake.command, ("SENTINEL", "get-master-addr-by-name", "mymaster"))
        self.assertIsNone(rc.master_address(Fake(None), "other"))


class RespTest(unittest.TestCase):
    def test_encode_is_binary_safe(self):
        self.assertEqual(resp.encode(("RESTORE", b"k\r\n\x00", 1500, b"\xff\x00\r\n", "REPLACE")),
                         b"*5\r\n$7\r\nRESTORE\r\n$4\r\nk\r\n\x00\r\n$4\r\n1500\r\n$4\r\n\xff\x00\r\n\r\n$7\r\nREPLACE\r\n")

    def test_replies(self):
        wire = (b"+OK\r\n:-2\r\n$-1\r\n$6\r\na\r\nb\x00\xff\r\n*2\r\n$1\r\n0\r\n*2\r\n$1\r\na\r\n$0\r\n\r\n"
                b"-ERR Bad data format\r\n*-1\r\n")
        reader = io.BytesIO(wire)
        self.assertEqual(resp.read_reply(reader), b"OK")
        self.assertEqual(resp.read_reply(reader), -2)
        self.assertIsNone(resp.read_reply(reader))
        self.assertEqual(resp.read_reply(reader), b"a\r\nb\x00\xff")
        self.assertEqual(resp.read_reply(reader), [b"0", [b"a", b""]])
        error = resp.read_reply(reader)
        self.assertIsInstance(error, resp.ServerError)
        self.assertEqual(str(error), "ERR Bad data format")
        self.assertIsNone(resp.read_reply(reader))

    def test_closed_connection(self):
        for wire in (b"", b"$10\r\nabc", b"+OK"):
            with self.assertRaises(resp.ConnectionFailed):
                resp.read_reply(io.BytesIO(wire))

    def test_unreachable_server(self):
        with self.assertRaises(resp.ConnectionFailed):
            resp.Client(path=os.path.join(tempfile.gettempdir(), "no-such-socket-%d" % os.getpid()))


class RdbDumpTest(unittest.TestCase):
    """redis-rdb-dump with a stand-in redis-cli that writes a fixed stream."""

    def run_with(self, stream, status=0):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "stream"), "wb") as fh:
                fh.write(stream)
            cli = os.path.join(d, "redis-cli")
            with open(cli, "w") as fh:
                fh.write('#!/bin/sh\necho "$@" > "%s/args"\ncat "%s/stream"\nexit %d\n' % (d, d, status))
            os.chmod(cli, os.stat(cli).st_mode | stat.S_IXUSR)
            env = dict(os.environ, PATH=d + os.pathsep + os.environ.get("PATH", ""))
            proc = subprocess.run([sys.executable, _RDB_DUMP, "-h", "db", "-p", "6379"], env=env, capture_output=True)
            with open(os.path.join(d, "args")) as fh:
                args = fh.read().strip()
        return proc.returncode, proc.stdout, args

    def test_end_mark_is_left_out(self):
        rdb = HEAD + os.urandom(3 << 20) + FOOTER
        code, out, args = self.run_with(rdb + MARK)
        self.assertEqual((code, out), (0, rdb))
        self.assertEqual(args, "-h db -p 6379 --rdb -")

    def test_stream_without_a_mark_is_unchanged(self):
        for rdb in (HEAD + FOOTER, b"REDIS0011" + FOOTER, HEAD + b"cut", b""):
            self.assertEqual(self.run_with(rdb)[:2], (0, rdb))

    def test_exit_status_is_redis_clis(self):
        self.assertEqual(self.run_with(b"", status=1)[0], 1)
        self.assertEqual(self.run_with(HEAD + FOOTER + MARK, status=3)[:2], (3, HEAD + FOOTER))


if __name__ == "__main__":
    unittest.main()
