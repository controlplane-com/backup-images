"""How the backup and restore jobs reach the MongoDB server.

MONGO_URI, when set, is used as it is. Otherwise the connection is built from
MONGO_HOST, MONGO_PORT, MONGO_USER, MONGO_PASSWORD and MONGO_RS (a replica set
name). The secret part goes into the tools' options file (--config), the rest onto
the command line.
"""

import json
import os
import re
from collections import namedtuple

Conn = namedtuple("Conn", "source args config uri host port user password replica_set")

_URI_HOSTS_RE = re.compile(r"^mongodb(?:\+srv)?://(?:[^@/]*@)?([^/?]+)")


def from_env(env):
    get = lambda name: (env.get(name) or "").strip()  # noqa: E731
    uri = get("MONGO_URI")
    if uri:
        m = _URI_HOSTS_RE.match(uri)
        if not m:
            raise ValueError("MONGO_URI is not a mongodb:// or mongodb+srv:// address")
        return Conn(get("MONGO_HOST") or m.group(1), [], {"uri": uri}, uri, None, None, None, None, None)
    host = get("MONGO_HOST")
    if not host:
        raise ValueError("Missing MONGO_HOST (or MONGO_URI)")
    port = get("MONGO_PORT") or "27017"
    if not port.isdigit():
        raise ValueError("MONGO_PORT=%r is not a port number" % port)
    replica_set = get("MONGO_RS") or None
    user = get("MONGO_USER") or None
    # the password is used exactly as given: no trimming
    password = env.get("MONGO_PASSWORD") or None
    if replica_set:
        args = ["--host", "%s/%s:%s" % (replica_set, host, port)]
    else:
        args = ["--host", host, "--port", port]
    config = {}
    if user:
        args += ["--username", user, "--authenticationDatabase", "admin"]
        if password is None:
            raise ValueError("MONGO_USER is set and MONGO_PASSWORD is missing")
        config["password"] = password
    return Conn(host, args, config, None, host, int(port), user, password, replica_set)


def config_text(conn):
    """The options file: YAML, each value a double-quoted scalar (JSON's string form)."""
    return "".join("%s: %s\n" % (key, json.dumps(value, ensure_ascii=False))
                   for key, value in sorted(conn.config.items()))


def write_config(path, conn):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(config_text(conn))


def client_kwargs(conn):
    """Keyword arguments for pymongo.MongoClient (used when there is no MONGO_URI)."""
    kwargs = {"host": conn.host, "port": conn.port}
    if conn.user:
        kwargs.update(username=conn.user, password=conn.password, authSource="admin")
    if conn.replica_set:
        kwargs["replicaSet"] = conn.replica_set
    else:
        kwargs["directConnection"] = True
    return kwargs
