"""Per-engine settings of the shared backup library.

The image sets BACKUP_ENGINE (postgres is the default, as before the library was
shared). An engine names its dumps `<prefix>-<UTC stamp>.sql.gz`, has a dump tool
whose exit status the manifest records, and ends a complete dump with a marker
(see verify.END_MARKERS).
"""

import os
import re
from collections import namedtuple

Engine = namedtuple("Engine", "name dump_prefix tool exit_key marker_text")

ENGINES = {
    "postgres": Engine("postgres", "postgres", "pg_dumpall", "pgDumpallExit",
                       "PostgreSQL database cluster dump complete"),
    "mysql": Engine("mysql", "mysql", "mysqldump", "dumpExit", "-- Dump completed"),
}


def current(env=None):
    name = ((os.environ if env is None else env).get("BACKUP_ENGINE") or "postgres").strip().lower()
    if name not in ENGINES:
        raise ValueError("unsupported BACKUP_ENGINE %r (%s)" % (name, "|".join(sorted(ENGINES))))
    return ENGINES[name]


def dump_re(engine=None):
    engine = engine or current()
    return re.compile(r"^%s-(\d{4}-\d\d-\d\dT\d\d-\d\d-\d\dZ)\.sql\.gz$" % re.escape(engine.dump_prefix))
