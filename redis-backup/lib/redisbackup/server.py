"""Redis- and Valkey-specific pure helpers: no network, no subprocess.

The engine-independent part (picking and checking the dump) is dbbackup.restorelib.
"""

import re
from collections import namedtuple

# `redis-cli --rdb -` leaves the replication stream's 40-character end mark after the
# RDB when the server sends it diskless: the RDB's end-of-file opcode, its 8-byte
# checksum, then the mark.
EOF_MARK_BYTES = 40
RDB_FOOTER_BYTES = 9
_HEX = frozenset(b"0123456789abcdef")
_DB_RE = re.compile(r"^db(\d+)$")
_KEYS_RE = re.compile(r"(?:^|,)keys=(\d+)")
_RDB_VERSION_RE = re.compile(r"Can't handle RDB format version (\d+)")
_DATABASES_RE = re.compile(r"configured to handle more than (\d+) databases")
_TOOL_VERSION_RE = re.compile(r"\bv=([0-9][0-9A-Za-z.\-]*)")

Identity = namedtuple("Identity", "name version")


def eof_mark_length(tail):
    """How many bytes at the end of a `redis-cli --rdb -` stream are the end mark (0 or 40)."""
    if len(tail) < RDB_FOOTER_BYTES + EOF_MARK_BYTES:
        return 0
    if tail[-EOF_MARK_BYTES - RDB_FOOTER_BYTES] != 0xFF:
        return 0
    if not all(byte in _HEX for byte in tail[-EOF_MARK_BYTES:]):
        return 0
    return EOF_MARK_BYTES


def parse_info(text):
    """INFO's `name:value` lines as a dict."""
    if isinstance(text, bytes):
        text = text.decode(errors="replace")
    info = {}
    for line in text.splitlines():
        if line and not line.startswith("#") and ":" in line:
            name, value = line.split(":", 1)
            info[name] = value.strip()
    return info


def keyspace(info):
    """{database number: keys} for every database that holds keys."""
    held = {}
    for name, value in info.items():
        m, k = _DB_RE.match(name), _KEYS_RE.search(value)
        if m and k and int(k.group(1)) > 0:
            held[int(m.group(1))] = int(k.group(1))
    return held


def identity(info):
    """Which server this is: Valkey says so in `server_name`; Redis has no such line."""
    if info.get("server_name", "").lower() == "valkey":
        return Identity("valkey", info.get("valkey_version") or "?")
    return Identity("redis", info.get("redis_version") or "?")


def label(ident):
    return "%s %s" % ("Valkey" if ident.name == "valkey" else "Redis", ident.version)


def dump_info(info):
    """What the backup's manifest records about the source (`dumpInfo`)."""
    ident = identity(info)
    return {"serverName": ident.name, "serverVersion": ident.version, "keys": sum(keyspace(info).values())}


def held_text(held):
    return ", ".join("db%d (%d)" % item for item in sorted(held.items()))


def server_binary(ident):
    """The temporary server is of the TARGET's kind: its DUMP payloads are what the target reads."""
    return "valkey-server" if ident.name == "valkey" else "redis-server"


def tool_version(text):
    """'Redis server v=8.12.2 sha=...' -> '8.12.2'."""
    m = _TOOL_VERSION_RE.search(text or "")
    return m.group(1) if m else "?"


def load_refusal(log_text, rdb_version, server, databases):
    """Why the temporary server did not load the dump, from its log. None when the log does not say."""
    if _RDB_VERSION_RE.search(log_text or ""):
        return ("%s cannot load the dump: its RDB format version is %s, which this server does not read. "
                "A dump is restored into the kind of server it was taken from, of the same release series "
                "or a newer one." % (server, rdb_version if rdb_version is not None else "?"))
    m = _DATABASES_RE.search(log_text or "")
    if m:
        return ("the dump holds keys in a database numbered %s or higher and the target has %d databases; "
                "raise `databases` on the target" % (m.group(1), databases))
    return None


def restore_refusal(error_text, target, server):
    """Why the target refused a DUMP payload, when the reason is its format. Else None."""
    if "Bad data format" in error_text or "DUMP payload version or checksum are wrong" in error_text:
        return ("the target (%s) does not read the payload format of %s, which this job replays the dump "
                "with: the target server is older than the dump's format. A dump is restored into the same "
                "release series or a newer one." % (target, server))
    return None


def key_text(key):
    text = key.decode(errors="backslashreplace") if isinstance(key, bytes) else str(key)
    return text if len(text) <= 80 else text[:77] + "..."
