"""Retention decisions for verified backups.

Pure functions only: no network, no subprocess, no clock. backup-cleanup does the
listing, reading and deleting and passes everything in, which keeps this module
unit-testable.

Grandfather-father-son (GFS) selection: keep the newest verified backup of each of
the `keep_daily` most recent UTC days that have one, plus the newest of each of the
`keep_weekly` most recent ISO weeks that have one. Buckets are counted only when they
HAVE a backup, so a gap in backups never expires the last good ones.
"""

from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

from . import engine as _engine

# <engine prefix>-<UTC stamp>.<engine suffix>, for the engine named by BACKUP_ENGINE
DUMP_RE = _engine.dump_re()
MANIFEST_SUFFIX = ".manifest.json"
MANIFEST_VERSION = 1
# A manifest's timestamp may not be later than the manifest object's own
# LastModified/creation time plus this much (a manifest claiming a future backup
# was not written by the backup job that made the dump).
MANIFEST_CLOCK_SLACK = timedelta(minutes=10)


@dataclass(frozen=True)
class ObjectInfo:
    """One listed object. `etag` is set for S3/MinIO, `md5` (base64) for GCS."""

    key: str
    size: int
    last_modified: datetime
    etag: str = None
    md5: str = None


@dataclass(frozen=True)
class Backup:
    name: str
    timestamp: datetime
    dump: ObjectInfo
    manifest: ObjectInfo


@dataclass
class Plan:
    """What a cleanup run decided.

    status:
      ok       - proceed: delete `delete` and `orphan_deletes`
      short    - fewer verified days than keep_daily: delete nothing, exit 0
      stale    - newest verified backup too old (or none): delete nothing, exit 1
      internal - a safety assertion failed: delete nothing, exit 1
    """

    status: str
    reason: str = ""
    keep: dict = field(default_factory=dict)  # name -> list of tiers ("daily", "weekly")
    delete: list = field(default_factory=list)  # Backups, oldest first
    orphan_deletes: list = field(default_factory=list)  # manifest ObjectInfos


def stamp_to_datetime(stamp):
    """'2026-12-03T02-00-00Z' (filename form) -> aware UTC datetime."""
    return datetime.strptime(stamp, "%Y-%m-%dT%H-%M-%SZ").replace(tzinfo=timezone.utc)


def datetime_to_iso(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value):
    """Parse an ISO-8601 timestamp into an aware UTC datetime. Naive means UTC."""
    if not isinstance(value, str) or not value:
        raise ValueError("not a timestamp: %r" % (value,))
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    dt = datetime.fromisoformat(text)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def normalize_prefix(prefix):
    """Strip surrounding slashes. An empty result is refused by the caller."""
    return (prefix or "").strip().strip("/")


def classify(objects, prefix):
    """Split a listing into dumps and manifests that sit directly under `prefix`.

    Returns (dumps, manifests, ignored): dumps maps dump name -> ObjectInfo,
    manifests maps the dump name a manifest belongs to -> ObjectInfo, and ignored
    counts every other key (never touched).
    """
    base = normalize_prefix(prefix) + "/"
    dumps, manifests, ignored = {}, {}, 0
    for obj in objects:
        if not obj.key.startswith(base):
            ignored += 1
            continue
        name = obj.key[len(base):]
        if name.endswith(MANIFEST_SUFFIX):
            dump_name = name[: -len(MANIFEST_SUFFIX)]
            if DUMP_RE.match(dump_name):
                manifests[dump_name] = obj
                continue
        elif DUMP_RE.match(name):
            dumps[name] = obj
            continue
        ignored += 1
    return dumps, manifests, ignored


def _strip_etag(etag):
    return (etag or "").strip().strip('"')


def check_manifest(manifest, dump_name, manifest_obj, source):
    """Checks a manifest on its own (no dump needed). Returns a reason or None."""
    if not isinstance(manifest, dict):
        return "manifest is not a JSON object"
    version = manifest.get("manifestVersion")
    if type(version) is not int or version != MANIFEST_VERSION:
        return "manifestVersion %r is not %d" % (version, MANIFEST_VERSION)
    if manifest.get("complete") is not True:
        return "manifest not complete"
    if manifest.get("source") != source:
        return "manifest source %r is not %r" % (manifest.get("source"), source)
    if manifest.get("dump") != dump_name:
        return "manifest dump %r does not match" % (manifest.get("dump"),)
    stamp = DUMP_RE.match(dump_name).group(1)
    expected_ts = stamp_to_datetime(stamp)
    try:
        ts = parse_iso(manifest.get("timestamp"))
    except ValueError:
        return "manifest timestamp unreadable"
    if ts != expected_ts:
        return "manifest timestamp does not match the filename"
    if ts > manifest_obj.last_modified + MANIFEST_CLOCK_SLACK:
        return "manifest timestamp is later than the manifest object"
    size = manifest.get("size")
    if type(size) is not int or size < 0:
        return "manifest size missing"
    return None


def check_backup(manifest, dump_name, dump_obj, manifest_obj, source, provider):
    """The verification predicate. Returns None when verified, else the reason."""
    reason = check_manifest(manifest, dump_name, manifest_obj, source)
    if reason:
        return reason
    if dump_obj is None:
        return "dump not listed"
    if dump_obj.size != manifest["size"]:
        return "dump size %d differs from manifest size %d" % (dump_obj.size, manifest["size"])
    stored = manifest.get("stored")
    if not isinstance(stored, dict):
        return "manifest has no stored-object record"
    if stored.get("size") != manifest["size"]:
        return "manifest stored size differs from streamed size"
    if provider == "volume":
        # a folder listing has no checksum: the manifest must carry the read-back
        # sha256 the backup job took, and the file size must still match (above)
        if stored.get("checksumAlgorithm") != "SHA256" or stored.get("checksum") != manifest.get("sha256"):
            return "manifest has no sha256 read-back of the stored file"
    elif provider == "gcp":
        if not stored.get("md5") or stored.get("md5") != dump_obj.md5:
            return "dump md5 differs from manifest"
    else:
        if not _strip_etag(stored.get("etag")) or _strip_etag(stored.get("etag")) != _strip_etag(dump_obj.etag):
            return "dump ETag differs from manifest"
    return None


def select_keep(backups, keep_daily, keep_weekly):
    """GFS keep set. Returns {name: [tiers]} for the backups to keep."""
    keep = {}
    days, weeks = set(), set()
    for b in sorted(backups, key=lambda b: (b.timestamp, b.name), reverse=True):
        day = b.timestamp.date()
        week = tuple(b.timestamp.isocalendar())[:2]
        if day not in days:
            days.add(day)
            if len(days) <= keep_daily:
                keep.setdefault(b.name, []).append("daily")
        if week not in weeks:
            weeks.add(week)
            if len(weeks) <= keep_weekly:
                keep.setdefault(b.name, []).append("weekly")
    return keep


def plan(backups, orphans, now, keep_daily, keep_weekly, max_age_hours):
    """Decide what to delete. `orphans` are own-source manifests with no dump."""
    if not backups:
        return Plan("stale", "no verified backup under the prefix")
    newest = max(backups, key=lambda b: b.timestamp)
    age = now - newest.timestamp
    if age > timedelta(hours=max_age_hours):
        return Plan(
            "stale",
            "newest verified backup %s is %.1fh old (maxAgeHours=%d)"
            % (newest.name, age.total_seconds() / 3600, max_age_hours),
        )
    days = {b.timestamp.date() for b in backups}
    if len(days) < keep_daily:
        return Plan(
            "short",
            "history shorter than policy, nothing to delete (%d of %d daily backups)"
            % (len(days), keep_daily),
        )

    keep = select_keep(backups, keep_daily, keep_weekly)
    delete = sorted((b for b in backups if b.name not in keep), key=lambda b: b.timestamp)

    # Safety assertions: never delete the newest backup, a kept one, or the last
    # backup of any of the keep_daily most recent days.
    deleted = {b.name for b in delete}
    if newest.name in deleted or deleted & set(keep):
        return Plan("internal", "delete set intersects the keep set")
    recent_days = sorted(days, reverse=True)[:keep_daily]
    remaining_days = {b.timestamp.date() for b in backups if b.name not in deleted}
    if not set(recent_days) <= remaining_days:
        return Plan("internal", "a recent day would lose its last backup")

    cutoff = now - timedelta(hours=max_age_hours)
    orphan_deletes = sorted(
        (o for o, ts in orphans if ts < cutoff), key=lambda o: o.key
    )
    return Plan("ok", keep=keep, delete=delete, orphan_deletes=orphan_deletes)
