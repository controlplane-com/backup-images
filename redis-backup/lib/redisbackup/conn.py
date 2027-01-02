"""How the backup and restore jobs reach the server.

REDIS_HOST, REDIS_PORT (6379) and REDIS_PASSWORD name the server. The restore job
finds the master through Sentinel when REDIS_SENTINEL_HOST is set:
REDIS_SENTINEL_PORT (26379), REDIS_SENTINEL_PASSWORD, REDIS_MASTER_NAME (mymaster).
Passwords are used exactly as given and only ever sent over the connection.
"""

from collections import namedtuple

from . import resp

Target = namedtuple("Target", "host port password")
Sentinel = namedtuple("Sentinel", "host port password master")


def _port(env, name, default):
    text = (env.get(name) or "").strip() or str(default)
    if not text.isdigit() or not 0 < int(text) < 65536:
        raise ValueError("%s=%r is not a port number" % (name, text))
    return int(text)


def target_from_env(env):
    host = (env.get("REDIS_HOST") or "").strip()
    if not host:
        raise ValueError("Missing REDIS_HOST")
    return Target(host, _port(env, "REDIS_PORT", 6379), env.get("REDIS_PASSWORD") or None)


def sentinel_from_env(env):
    """None when REDIS_SENTINEL_HOST is not set."""
    host = (env.get("REDIS_SENTINEL_HOST") or "").strip()
    if not host:
        return None
    return Sentinel(host, _port(env, "REDIS_SENTINEL_PORT", 26379), env.get("REDIS_SENTINEL_PASSWORD") or None,
                    (env.get("REDIS_MASTER_NAME") or "").strip() or "mymaster")


def open_client(host, port, password, timeout=60):
    """A connected, authenticated client. Raises resp.ConnectionFailed or resp.ServerError."""
    client = resp.Client(host, port, timeout=timeout)
    try:
        if password:
            client.call("AUTH", password)
        client.call("PING")
    except Exception:
        client.close()
        raise
    return client


def master_address(sentinel_client, master):
    """(host, port) of the master Sentinel names, or None when it knows none of that name."""
    reply = sentinel_client.call("SENTINEL", "get-master-addr-by-name", master)
    if not reply or len(reply) != 2:
        return None
    return reply[0].decode(), int(reply[1])
