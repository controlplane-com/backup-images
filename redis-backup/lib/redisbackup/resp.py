"""A small Redis protocol (RESP2) client: standard library only, binary safe.

Commands are lists of bytes or str; replies are bytes, int, None or lists of those.
An error reply is a ServerError: call() raises it, pipeline() returns it in place of
the reply so that one refused command does not hide the others.
"""

import socket


class ConnectionFailed(Exception):
    """The server cannot be reached, or the connection broke."""


class ServerError(Exception):
    """An error reply (`-ERR ...`)."""


def encode(command):
    parts = [b"*%d\r\n" % len(command)]
    for arg in command:
        if isinstance(arg, str):
            arg = arg.encode()
        elif isinstance(arg, int):
            arg = b"%d" % arg
        parts.append(b"$%d\r\n" % len(arg))
        parts.append(arg)
        parts.append(b"\r\n")
    return b"".join(parts)


def read_reply(reader):
    line = reader.readline()
    if not line.endswith(b"\r\n"):
        raise ConnectionFailed("the server closed the connection")
    kind, rest = line[:1], line[1:-2]
    if kind == b"+":
        return rest
    if kind == b"-":
        return ServerError(rest.decode(errors="replace"))
    if kind == b":":
        return int(rest)
    if kind == b"$":
        size = int(rest)
        if size < 0:
            return None
        data = reader.read(size + 2)
        if len(data) != size + 2:
            raise ConnectionFailed("the server closed the connection inside a reply")
        return data[:-2]
    if kind == b"*":
        count = int(rest)
        if count < 0:
            return None
        return [read_reply(reader) for _ in range(count)]
    raise ConnectionFailed("unexpected reply type %r" % kind)


class Client:
    def __init__(self, host=None, port=None, path=None, timeout=60):
        self.address = path if path else "%s:%s" % (host, port)
        try:
            if path:
                self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                self._sock.settimeout(timeout)
                self._sock.connect(path)
            else:
                self._sock = socket.create_connection((host, int(port)), timeout=timeout)
                self._sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError as exc:
            raise ConnectionFailed("cannot connect to %s: %s" % (self.address, exc))
        self._reader = self._sock.makefile("rb", buffering=1 << 16)

    def pipeline(self, commands):
        """Send every command, then read every reply. Error replies are returned, not raised."""
        if not commands:
            return []
        try:
            self._sock.sendall(b"".join(encode(c) for c in commands))
            return [read_reply(self._reader) for _ in commands]
        except (OSError, ValueError) as exc:
            raise ConnectionFailed("connection to %s failed: %s" % (self.address, exc))

    def call(self, *command):
        reply = self.pipeline([command])[0]
        if isinstance(reply, ServerError):
            raise reply
        return reply

    def close(self):
        for closer in (self._reader.close, self._sock.close):
            try:
                closer()
            except OSError:
                pass
