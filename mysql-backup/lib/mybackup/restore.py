"""MySQL- and MariaDB-specific pure helpers for the restore job: no network, no subprocess.

The engine-independent part (picking and checking the dump) is dbbackup.restorelib.
"""

import re

_SERVER_RE = re.compile(rb"^-- Server version\s+(\S+)", re.M)
_DATABASE_RE = re.compile(rb"^-- Host: .*?\s+Database: (.*)$", re.M)
_NUMBERS_RE = re.compile(r"^(\d+)\.(\d+)")
_ERROR_RE = re.compile(r"\bERROR\b")

SYSTEM_SCHEMAS = ("information_schema", "mysql", "performance_schema", "sys")


def parse_version(text):
    """'11.8.10-MariaDB-ubu2404' -> ('mariadb', (11, 8)); '9.7.4' -> ('mysql', (9, 7)).

    Returns None when the text is not a server version.
    """
    m = _NUMBERS_RE.match((text or "").strip())
    if not m:
        return None
    family = "mariadb" if "mariadb" in text.lower() else "mysql"
    return family, (int(m.group(1)), int(m.group(2)))


def dump_server(head):
    """(family, (major, minor)) of the server a dump was taken from, or None."""
    m = _SERVER_RE.search(head or b"")
    return parse_version(m.group(1).decode(errors="replace")) if m else None


def dump_database(head):
    """The database a `--databases NAME` dump holds, or None when the header has none."""
    m = _DATABASE_RE.search(head or b"")
    if not m:
        return None
    name = m.group(1).decode(errors="replace").strip()
    return name or None


def version_refusal(dumped, target):
    """Why this dump cannot go into this server, or None.

    A MySQL dump is not replayed into MariaDB or the reverse, and a dump is
    restored into the same release series or a newer one.
    """
    if dumped is None or target is None:
        return None
    if dumped[0] != target[0]:
        return "the dump is from %s and the target is %s" % (label(dumped), label(target))
    if dumped[1] > target[1]:
        return ("the dump is from %s and the target is %s; a dump is restored into the same "
                "release series or a newer one" % (label(dumped), label(target)))
    return None


def label(server):
    family, (major, minor) = server
    return "%s %d.%d" % ("MariaDB" if family == "mariadb" else "MySQL", major, minor)


def error_lines(lines):
    """The client's error lines. Any one means the restore is not complete."""
    return [line for line in lines if _ERROR_RE.search(line)]


def quote_literal(value):
    """A string as an SQL literal."""
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"
