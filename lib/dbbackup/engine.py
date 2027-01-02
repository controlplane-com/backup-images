"""Per-engine settings of the shared backup library.

The image sets BACKUP_ENGINE (postgres is the default, as before the library was
shared). An engine names its dumps `<prefix>-<UTC stamp>.<suffix>` (`sql.gz` for the SQL
engines, `archive.gz` for mongo, `rdb.gz` for redis), has a dump tool whose exit status the manifest
records, and ends a complete dump with a marker (see verify.END_MARKERS). `content`
is what the log calls the uncompressed dump.
"""

import os
import re
from collections import namedtuple

Engine = namedtuple("Engine", "name dump_prefix tool exit_key marker_text dump_suffix content",
                    defaults=("sql.gz", "SQL"))

ENGINES = {
    "postgres": Engine("postgres", "postgres", "pg_dumpall", "pgDumpallExit",
                       "PostgreSQL database cluster dump complete"),
    "mysql": Engine("mysql", "mysql", "mysqldump", "dumpExit", "-- Dump completed"),
    "mongo": Engine("mongo", "mongo", "mongodump", "dumpExit", "the archive terminator",
                    "archive.gz", "archive"),
    "redis": Engine("redis", "redis", "redis-cli", "dumpExit", "the RDB end-of-file opcode and checksum",
                    "rdb.gz", "RDB"),
}


def current(env=None):
    name = ((os.environ if env is None else env).get("BACKUP_ENGINE") or "postgres").strip().lower()
    if name not in ENGINES:
        raise ValueError("unsupported BACKUP_ENGINE %r (%s)" % (name, "|".join(sorted(ENGINES))))
    return ENGINES[name]


def dump_re(engine=None):
    engine = engine or current()
    return re.compile(r"^%s-(\d{4}-\d\d-\d\dT\d\d-\d\d-\d\dZ)\.%s$"
                      % (re.escape(engine.dump_prefix), re.escape(engine.dump_suffix)))
