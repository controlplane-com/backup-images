"""What every engine's restore job shares: pick the dump, read it once and check it.

The engine's own restore entrypoint checks the target and replays the dump.
"""

import json
import os

from . import engine as _engine
from . import retention as r
from .store import StoreError
from .verify import StreamVerifier

CHUNK = 1 << 20


class Refuse(Exception):
    """The restore cannot go on; the message is the reason the job prints."""


def log(msg):
    print(msg, flush=True)


def flag(name):
    value = os.environ.get(name, "false").strip().lower()
    if value not in ("true", "false"):
        raise Refuse("%s=%r must be true or false" % (name, value))
    return value == "true"


def check_manifest_for_restore(manifest, dump_name):
    """Minimal manifest check, any source. Returns a reason or None."""
    if not isinstance(manifest, dict):
        return "manifest is not a JSON object"
    if manifest.get("complete") is not True:
        return "manifest not complete"
    if manifest.get("dump") != dump_name:
        return "manifest names another dump (%r)" % (manifest.get("dump"),)
    if type(manifest.get("size")) is not int or not isinstance(manifest.get("sha256"), str):
        return "manifest has no size or sha256"
    return None


def newest_first(names):
    """Dump names, newest first; names that are not dumps are left out."""
    dumps = [n for n in names if r.DUMP_RE.match(n)]
    return sorted(dumps, key=lambda n: r.stamp_to_datetime(r.DUMP_RE.match(n).group(1)), reverse=True)


def manifest_key(dump_key):
    return dump_key + r.MANIFEST_SUFFIX


def restore_folder():
    """The folder to read: RESTORE_FROM, else BACKUP_PREFIX."""
    folder = r.normalize_prefix(os.environ.get("RESTORE_FROM") or os.environ.get("BACKUP_PREFIX"))
    if not folder and "/" not in os.environ.get("RESTORE_DUMP", ""):
        raise Refuse("Missing BACKUP_PREFIX")
    return folder


def pick_dump(store, folder):
    """Returns (dump key, manifest dict or None)."""
    allow_unverified = flag("RESTORE_ALLOW_UNVERIFIED")
    wanted = os.environ.get("RESTORE_DUMP", "").strip().strip("/")
    if wanted:
        key = wanted if "/" in wanted else "%s/%s" % (folder, wanted)
        name = os.path.basename(key)
        try:
            manifest = json.loads(store.read(manifest_key(key)))
        except (StoreError, ValueError, UnicodeDecodeError) as exc:
            if allow_unverified:
                log("No readable manifest for %s; RESTORE_ALLOW_UNVERIFIED=true" % key)
                return key, None
            raise Refuse("no readable manifest for %s (%s); a dump without a manifest is not a verified "
                         "backup. RESTORE_ALLOW_UNVERIFIED=true restores it anyway." % (store.url(key), exc))
        reason = check_manifest_for_restore(manifest, name)
        if reason:
            raise Refuse("%s: %s" % (store.url(manifest_key(key)), reason))
        return key, manifest

    try:
        objects = store.list(folder)
    except StoreError as exc:
        raise Refuse("cannot list %s (%s). Name the dump with RESTORE_DUMP." % (store.url(folder), exc))
    dumps, manifests, _ = r.classify(objects, folder)
    for name in newest_first(dumps):
        if name not in manifests:
            log("Skipping %s: no manifest" % name)
            continue
        try:
            manifest = json.loads(store.read(manifests[name].key))
        except (StoreError, ValueError, UnicodeDecodeError):
            log("Skipping %s: manifest unreadable" % name)
            continue
        reason = check_manifest_for_restore(manifest, name)
        if reason:
            log("Skipping %s: %s" % (name, reason))
            continue
        return dumps[name].key, manifest
    hint = ""
    if store.provider == "volume":
        others = [f for f in store.folders() if f != folder.split("/")[0]]
        if others:
            hint = " Other folders on the volume: %s (set RESTORE_FROM to read one)." % ", ".join(others)
    raise Refuse("no verified backup in %s.%s" % (store.url(folder), hint))


def verify_dump(store, key, manifest):
    """Read the whole dump once. Returns the plaintext head (it carries the server version)."""
    tool = _engine.current().tool
    verifier = StreamVerifier(with_crc64nvme=False)
    reader = store.open_read(key)
    try:
        for block in iter(lambda: reader.read(CHUNK), b""):
            verifier.feed(block)
    finally:
        reader.close()
    digest = verifier.finish()
    if not digest["inflateComplete"]:
        raise Refuse("%s is not a complete gzip stream (%s)"
                     % (store.url(key), digest["inflateError"] or "truncated"))
    if not digest["endMarker"]:
        raise Refuse("%s does not end with %s's completion marker" % (store.url(key), tool))
    if manifest is not None:
        if digest["size"] != manifest["size"]:
            raise Refuse("%s is %d bytes; its manifest records %d"
                         % (store.url(key), digest["size"], manifest["size"]))
        if digest["sha256"] != manifest["sha256"]:
            raise Refuse("sha256 of %s differs from its manifest" % store.url(key))
        log("Verified %s: %d bytes, sha256 %s, taken %s from %s"
            % (store.url(key), digest["size"], digest["sha256"],
               manifest.get("timestamp"), manifest.get("source")))
    else:
        log("Checked %s: %d bytes, complete gzip, end marker present (no manifest)"
            % (store.url(key), digest["size"]))
    return verifier.head
