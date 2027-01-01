"""MongoDB-specific pure helpers for the restore job: no network, no subprocess.

The engine-independent part (picking and checking the dump) is dbbackup.restorelib.
"""

import re

ARCHIVE_MAGIC = b"\x6d\xe2\x99\x81"
# BSON string element in the archive's first document: \x02 name \0 int32 length, text
_SERVER_RE = re.compile(rb"\x02server_version\x00.{4}(\d+)\.(\d+)", re.S)
_TOOL_RE = re.compile(rb"\x02tool_version\x00.{4}([0-9][0-9A-Za-z.\-]*)", re.S)
_NUMBERS_RE = re.compile(r"^(\d+)\.(\d+)")
_SUMMARY_RE = re.compile(r"(\d+) document\(s\) restored successfully\. (\d+) document\(s\) failed to restore\.")
_FAILED_RE = re.compile(r"(?:^|\s)Failed: ")

# Databases a restore leaves as the target has them, and that do not make it "non-empty"
SYSTEM_DATABASES = ("admin", "config", "local")


def is_archive(head):
    return (head or b"").startswith(ARCHIVE_MAGIC)


def parse_version(text):
    """'9.0.9' -> (9, 0). None when the text is not a server version."""
    m = _NUMBERS_RE.match((text or "").strip())
    return (int(m.group(1)), int(m.group(2))) if m else None


def dump_server(head):
    """(major, minor) of the server a dump was taken from, or None."""
    m = _SERVER_RE.search(head or b"")
    return (int(m.group(1)), int(m.group(2))) if m else None


def dump_tool(head):
    m = _TOOL_RE.search(head or b"")
    return m.group(1).decode() if m else None


def label(version):
    return "MongoDB %d.%d" % version


def version_refusal(dumped, target):
    """Why this dump cannot go into this server, or None.

    A dump is restored into the same release series or a newer one.
    """
    if dumped is None or target is None:
        return None
    if dumped > target:
        return ("the dump is from %s and the target is %s; a dump is restored into the same "
                "release series or a newer one" % (label(dumped), label(target)))
    return None


def summary(lines):
    """(restored, failed) from mongorestore's last count line, or None when it printed none."""
    for line in reversed(lines):
        m = _SUMMARY_RE.search(line)
        if m:
            return int(m.group(1)), int(m.group(2))
    return None


def failure_lines(lines):
    """mongorestore's `Failed: ...` lines. Any one means the restore is not complete."""
    return [line for line in lines if _FAILED_RE.search(line)]
