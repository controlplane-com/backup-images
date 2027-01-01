"""Stream verification and stored-object comparison for backups.

StreamVerifier sees exactly the bytes that are uploaded (the gzip stream) and
computes their size, sha256, md5 and CRC64NVME, and inflates a copy to check that
the dump ends with the dump tool's end-of-dump marker. compare_stored() checks the
stored object's metadata against those digests. build_manifest() writes the record
that marks a dump as a verified backup.
"""

import base64
import hashlib
import zlib

from . import engine as _engine

try:  # awscrt ships with Debian's awscli; required for the aws provider only
    from awscrt import checksums as _crt_checksums
except ImportError:  # pragma: no cover - depends on the environment
    _crt_checksums = None

# pg_dumpall prints this only after every database was dumped.
END_MARKER_LINE = b"-- PostgreSQL database cluster dump complete"
TAIL_BYTES = 4096
HEAD_BYTES = 4096
_INFLATE_STEP = 1 << 20


def crc64nvme_available():
    return _crt_checksums is not None and hasattr(_crt_checksums, "crc64nvme")


def has_end_marker(tail):
    """True when the plaintext ends with pg_dumpall's completion block.

    The block is '--\\n-- PostgreSQL database cluster dump complete\\n--\\n'.
    Only blank lines and psql '\\unrestrict <key>' lines may follow it.
    """
    idx = tail.rfind(END_MARKER_LINE + b"\n")
    if idx < 0:
        return False
    if not tail[:idx].endswith(b"--\n"):
        return False
    rest = tail[idx + len(END_MARKER_LINE) + 1 :]
    if not rest.startswith(b"--\n"):
        return False
    for line in rest[3:].split(b"\n"):
        stripped = line.strip()
        if stripped and not stripped.startswith(b"\\unrestrict "):
            return False
    return True


def has_mysql_end_marker(tail):
    """True when the plaintext ends with mysqldump's (or mariadb-dump's) last line.

    Both print '-- Dump completed on <date>' ('-- Dump completed' with
    --skip-dump-date) only after every object was dumped. Nothing but blank lines
    may follow it.
    """
    lines = [line for line in tail.split(b"\n") if line.strip()]
    return bool(lines) and lines[-1].startswith(b"-- Dump completed")


# mongodump --archive: the archive starts with this magic number and ends with a
# 4-byte terminator, written only after every collection was dumped.
MONGO_ARCHIVE_MAGIC = b"\x6d\xe2\x99\x81"
MONGO_ARCHIVE_TERMINATOR = b"\xff\xff\xff\xff"


def has_mongo_end_marker(tail):
    """True when the archive ends with mongodump's terminator."""
    return tail.endswith(MONGO_ARCHIVE_TERMINATOR)


# redis: an RDB file starts with 'REDIS' and four digits (the RDB format version) and
# ends with the end-of-file opcode and an 8-byte checksum, written only after every
# database was dumped.
RDB_MAGIC = b"REDIS"
RDB_EOF_OPCODE = 0xFF
RDB_CHECKSUM_BYTES = 8


def rdb_version(head):
    """The RDB format version in the first nine bytes, or None when they are not an RDB header."""
    head = head or b""
    if len(head) < 9 or not head.startswith(RDB_MAGIC) or not head[5:9].isdigit():
        return None
    return int(head[5:9])


def has_rdb_end_marker(tail):
    """True when the plaintext ends with the RDB end-of-file opcode and its checksum."""
    return len(tail) > RDB_CHECKSUM_BYTES and tail[-1 - RDB_CHECKSUM_BYTES] == RDB_EOF_OPCODE


END_MARKERS = {"postgres": has_end_marker, "mysql": has_mysql_end_marker, "mongo": has_mongo_end_marker,
               "redis": has_rdb_end_marker}
# Engines whose dump must also START in a known way: the check is part of `endMarker`.
HEAD_CHECKS = {"redis": lambda head: rdb_version(head) is not None}
# Engines whose dump header says something the manifest records (as `dumpInfo`).
HEAD_INFO = {"redis": lambda head: {"rdbVersion": rdb_version(head)}}


class StreamVerifier:
    """Feed it the uploaded bytes in order; finish() returns the digest dict."""

    def __init__(self, with_crc64nvme=None, engine=None):
        self._engine_name = (engine or _engine.current()).name
        self._has_end_marker = END_MARKERS[self._engine_name]
        if with_crc64nvme is None:
            with_crc64nvme = crc64nvme_available()
        self.size = 0
        self._sha256 = hashlib.sha256()
        self._md5 = hashlib.md5()
        self._crc = 0 if with_crc64nvme else None
        self._inflate = zlib.decompressobj(wbits=31)  # gzip container
        self._inflate_error = None
        self._tail = b""
        self.head = b""  # first HEAD_BYTES of the dump (carries the server version)
        self.plain_size = 0

    def _keep_tail(self, data):
        if data:
            if len(self.head) < HEAD_BYTES:
                self.head += data[: HEAD_BYTES - len(self.head)]
            self.plain_size += len(data)
            self._tail = (self._tail + data)[-TAIL_BYTES:]

    def feed(self, chunk):
        self.size += len(chunk)
        self._sha256.update(chunk)
        self._md5.update(chunk)
        if self._crc is not None:
            self._crc = _crt_checksums.crc64nvme(chunk, self._crc)
        if self._inflate_error is None and not self._inflate.eof:
            try:
                data = self._inflate.decompress(chunk, _INFLATE_STEP)
                self._keep_tail(data)
                while self._inflate.unconsumed_tail and not self._inflate.eof:
                    data = self._inflate.decompress(self._inflate.unconsumed_tail, _INFLATE_STEP)
                    self._keep_tail(data)
            except zlib.error as exc:
                self._inflate_error = str(exc)

    def finish(self):
        inflate_complete = self._inflate_error is None and self._inflate.eof
        md5 = self._md5.digest()
        head_ok = HEAD_CHECKS.get(self._engine_name, lambda head: True)(self.head)
        digest = {
            "size": self.size,
            "sha256": self._sha256.hexdigest(),
            "md5": base64.b64encode(md5).decode(),
            "md5Hex": md5.hex(),
            "crc64nvme": (
                base64.b64encode(self._crc.to_bytes(8, "big")).decode()
                if self._crc is not None
                else None
            ),
            "inflateComplete": inflate_complete,
            "inflateError": self._inflate_error,
            "plainSize": self.plain_size,
            "endMarker": inflate_complete and head_ok and self._has_end_marker(self._tail),
        }
        if self._engine_name in HEAD_INFO and digest["endMarker"]:
            digest["dumpInfo"] = HEAD_INFO[self._engine_name](self.head)
        return digest


def compare_stored(provider, digest, stored):
    """Compare the stored object's metadata with the streamed digest.

    `stored` is the normalized metadata (see store.Store.head). Returns a list of
    failure strings; empty means verified.
    """
    failures = []
    if stored.get("size") != digest["size"]:
        failures.append("stored size %r != streamed size %r" % (stored.get("size"), digest["size"]))
    if provider == "aws":
        if not digest.get("crc64nvme"):
            failures.append("CRC64NVME of the stream was not computed (awscrt missing)")
        if stored.get("checksumAlgorithm") != "CRC64NVME":
            failures.append("stored object has no CRC64NVME checksum")
        elif stored.get("checksum") != digest.get("crc64nvme"):
            failures.append("stored CRC64NVME differs from the stream")
        # CRC64NVME is always full-object; reject an explicit composite type
        if stored.get("checksumType") not in (None, "FULL_OBJECT"):
            failures.append("stored checksum type %r is not FULL_OBJECT" % stored.get("checksumType"))
    elif provider == "gcp":
        if not stored.get("md5"):
            failures.append("stored object has no md5 hash")
        elif stored.get("md5") != digest["md5"]:
            failures.append("stored md5 differs from the stream")
    elif provider == "volume":
        # the file was read back from the volume in full
        if stored.get("checksumAlgorithm") != "SHA256" or not stored.get("checksum"):
            failures.append("stored file has no sha256 read-back")
        elif stored.get("checksum") != digest["sha256"]:
            failures.append("stored sha256 differs from the stream")
    elif provider == "minio":
        pass  # size only: a CLI-default multipart checksum is composite
    else:
        failures.append("unknown provider %r" % provider)
    return failures


def build_manifest(*, dump, timestamp, finished_at, source, provider, digest, stored, dump_exit, image, engine=None,
                   dump_info=None):
    """`dump_info`: what the engine knows about the dump's content (redis: the server it
    was taken from and its key count). With the digest's own `dumpInfo` it becomes the
    manifest's `dumpInfo`; a manifest of an engine that has neither carries no such key."""
    info = dict(digest.get("dumpInfo") or {})
    info.update(dump_info or {})
    manifest = {
        "manifestVersion": 1,
        "complete": True,
        "dump": dump,
        "timestamp": timestamp,
        "finishedAt": finished_at,
        "source": source,
        "provider": provider,
        "size": digest["size"],
        "sha256": digest["sha256"],
        "stored": {
            "size": stored.get("size"),
            "etag": stored.get("etag"),
            "checksumAlgorithm": stored.get("checksumAlgorithm"),
            "checksum": stored.get("checksum"),
            "md5": stored.get("md5"),
            "crc32c": stored.get("crc32c"),
            "generation": stored.get("generation"),
        },
        "checks": {
            (engine or _engine.current()).exit_key: dump_exit,
            "gzipTest": digest.get("gzipTest"),
            "endMarker": digest.get("endMarker"),
        },
        "image": image,
    }
    if info:
        manifest["dumpInfo"] = info
    return manifest
