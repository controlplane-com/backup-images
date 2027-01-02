"""Unit tests for the stream verifier and the stored-object comparison."""

import base64
import gzip
import hashlib
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from dbbackup import verify as v  # noqa: E402

MARKER = b"--\n-- PostgreSQL database cluster dump complete\n--\n\n"


def dump_bytes(body=b"CREATE TABLE t();\n" * 1000, end=MARKER):
    return b"--\n-- PostgreSQL database cluster dump\n--\n\n" + body + end


def run(data, chunk=7919):
    sv = v.StreamVerifier()
    for i in range(0, len(data), chunk):
        sv.feed(data[i:i + chunk])
    return sv.finish()


class TestEndMarker(unittest.TestCase):
    def test_marker(self):
        self.assertTrue(v.has_end_marker(dump_bytes()))

    def test_unrestrict_after_marker(self):
        self.assertTrue(v.has_end_marker(dump_bytes(end=MARKER + b"\\unrestrict abc123\n\n")))

    def test_missing_or_not_last(self):
        self.assertFalse(v.has_end_marker(dump_bytes(end=b"")))
        self.assertFalse(v.has_end_marker(dump_bytes(end=MARKER + b"COPY t FROM stdin;\n")))
        self.assertFalse(v.has_end_marker(b"-- PostgreSQL database cluster dump complete\n--\n"))
        self.assertFalse(v.has_end_marker(MARKER[:-6]))


class TestStreamVerifier(unittest.TestCase):
    def test_complete_dump(self):
        raw = dump_bytes(os.urandom(300000).hex().encode())
        gz = gzip.compress(raw)
        d = run(gz)
        self.assertEqual(d["size"], len(gz))
        self.assertEqual(d["sha256"], hashlib.sha256(gz).hexdigest())
        self.assertEqual(d["md5"], base64.b64encode(hashlib.md5(gz).digest()).decode())
        self.assertEqual(d["plainSize"], len(raw))
        self.assertTrue(d["inflateComplete"])
        self.assertTrue(d["endMarker"])

    def test_large_ratio_chunk(self):
        # highly compressible input: one small chunk inflates to many MiB
        raw = dump_bytes(b"\n" * (20 << 20))
        d = run(gzip.compress(raw), chunk=1 << 20)
        self.assertTrue(d["endMarker"])
        self.assertEqual(d["plainSize"], len(raw))

    def test_truncated_sql_in_valid_gzip(self):
        # pg_dumpall died, gzip closed the stream cleanly: well-formed gzip, no marker
        raw = dump_bytes()[:-len(MARKER) - 100]
        d = run(gzip.compress(raw))
        self.assertTrue(d["inflateComplete"])
        self.assertFalse(d["endMarker"])

    def test_truncated_gzip(self):
        gz = gzip.compress(dump_bytes(os.urandom(100000).hex().encode()))
        d = run(gz[: len(gz) // 2])
        self.assertFalse(d["inflateComplete"])
        self.assertFalse(d["endMarker"])

    def test_corrupt_gzip(self):
        gz = bytearray(gzip.compress(dump_bytes()))
        gz[30] ^= 0xFF
        d = run(bytes(gz))
        self.assertFalse(d["endMarker"])

    @unittest.skipUnless(v.crc64nvme_available(), "awscrt not installed")
    def test_crc64nvme_known_vector(self):
        # CRC-64/NVME check value for "123456789" is 0xae8b14860a799888
        d = run(b"123456789", chunk=4)
        self.assertEqual(d["crc64nvme"], base64.b64encode(bytes.fromhex("ae8b14860a799888")).decode())


class TestCompareStored(unittest.TestCase):
    digest = {"size": 10, "md5": "bWQ1", "crc64nvme": "Y3Jj"}

    def test_aws(self):
        ok = {"size": 10, "checksumAlgorithm": "CRC64NVME", "checksum": "Y3Jj", "checksumType": "FULL_OBJECT"}
        self.assertEqual(v.compare_stored("aws", self.digest, ok), [])
        self.assertEqual(v.compare_stored("aws", self.digest, dict(ok, checksumType=None)), [])
        for bad in (dict(ok, size=9), dict(ok, checksum="eA=="), dict(ok, checksumAlgorithm="CRC32"),
                    dict(ok, checksumType="COMPOSITE")):
            self.assertNotEqual(v.compare_stored("aws", self.digest, bad), [], bad)
        self.assertNotEqual(v.compare_stored("aws", dict(self.digest, crc64nvme=None), ok), [])

    def test_gcp(self):
        self.assertEqual(v.compare_stored("gcp", self.digest, {"size": 10, "md5": "bWQ1"}), [])
        self.assertNotEqual(v.compare_stored("gcp", self.digest, {"size": 10, "md5": None}), [])
        self.assertNotEqual(v.compare_stored("gcp", self.digest, {"size": 10, "md5": "eA=="}), [])

    def test_minio_size_only(self):
        self.assertEqual(v.compare_stored("minio", self.digest, {"size": 10}), [])
        self.assertNotEqual(v.compare_stored("minio", self.digest, {"size": 11}), [])


class TestDumpInfo(unittest.TestCase):
    """`dumpInfo` is for engines that record something about the dump's content."""

    STORED = {"size": 1}

    def manifest(self, digest, **more):
        return v.build_manifest(dump="d", timestamp="t", finished_at="f", source="s", provider="volume",
                                digest=digest, stored=self.STORED, dump_exit=0, image=None, **more)

    def test_sql_engines_have_none(self):
        digest = run(gzip.compress(dump_bytes()))
        self.assertNotIn("dumpInfo", digest)
        self.assertNotIn("dumpInfo", self.manifest(digest))

    def test_given_info_is_recorded(self):
        digest = run(gzip.compress(dump_bytes()))
        self.assertEqual(self.manifest(digest, dump_info={"keys": 3})["dumpInfo"], {"keys": 3})
        self.assertNotIn("dumpInfo", self.manifest(digest, dump_info={}))

    def test_head_check_is_per_engine(self):
        self.assertEqual(sorted(v.HEAD_CHECKS), ["redis"])
        self.assertEqual(sorted(v.END_MARKERS), ["mongo", "mysql", "postgres", "redis"])


if __name__ == "__main__":
    unittest.main()
