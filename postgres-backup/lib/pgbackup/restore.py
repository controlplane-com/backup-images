"""PostgreSQL-specific pure helpers for the restore job: no network, no subprocess.

The engine-independent part (picking and checking the dump) is dbbackup.restorelib.
"""

import re

from dbbackup.restorelib import check_manifest_for_restore, manifest_key, newest_first  # noqa: F401

_VERSION_RE = re.compile(rb"^-- Dumped from database version (\d+)", re.M)
_ALLOWED_ERROR_RE = re.compile(r'ERROR:\s+(role|database) "(?:[^"]|"")*" already exists')
_ERROR_RE = re.compile(r"\b(ERROR|FATAL|PANIC):")


def dump_major(head):
    """Major version of the server a pg_dumpall dump was taken from, or None."""
    m = _VERSION_RE.search(head or b"")
    return int(m.group(1)) if m else None


def _role_forms(role):
    raw = role.encode()
    return (raw, b'"' + raw.replace(b'"', b'""') + b'"')


class GlobalsFilter:
    """Drops the connecting role's CREATE ROLE / ALTER ROLE ... WITH lines.

    pg_dumpall writes every role with its password hash. Replaying that line for
    the role the restore is connected as would put the OLD password on it: psql
    reconnects at every \\connect, so the replay would stop there, and the
    database would no longer accept the password in the release's secret. The
    target's own role is kept as it is instead, and so is every role named in
    `keep`. Other roles are replayed unchanged.

    Only the globals section (everything before the first \\connect) is looked
    at; after it the stream is passed through untouched.
    """

    def __init__(self, role, keep=()):
        # keep: more roles the target manages itself (a cluster manager's replication
        # role, whose password the target's own configuration holds).
        self._drop = []
        for name in [role] + [k for k in keep if k and k != role]:
            for form in _role_forms(name):
                self._drop.append(b"CREATE ROLE " + form + b";")
                self._drop.append(b"ALTER ROLE " + form + b" WITH ")
        self._buf = b""
        self._passthrough = False
        self.dropped = 0

    def feed(self, data):
        if self._passthrough:
            return data
        self._buf += data
        out = []
        while True:
            nl = self._buf.find(b"\n")
            if nl < 0:
                break
            line, self._buf = self._buf[: nl + 1], self._buf[nl + 1 :]
            if line.startswith(b"\\connect "):
                self._passthrough = True
                out.append(line + self._buf)
                self._buf = b""
                break
            if any(line.startswith(p) for p in self._drop):
                self.dropped += 1
                continue
            out.append(line)
        return b"".join(out)

    def finish(self):
        rest, self._buf = self._buf, b""
        return rest


def classify_errors(lines):
    """Split psql stderr lines into (ignored, fatal) error lines.

    A fresh database already holds the roles and the default database the chart
    created; "already exists" for a role or a database is expected. Every other
    error means the restore is not complete.
    """
    ignored, fatal = [], []
    for line in lines:
        if not _ERROR_RE.search(line):
            continue
        (ignored if _ALLOWED_ERROR_RE.search(line) else fatal).append(line)
    return ignored, fatal
