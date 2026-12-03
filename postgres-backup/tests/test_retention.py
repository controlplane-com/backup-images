"""Unit tests for the retention decisions (pure functions, no network)."""

import os
import sys
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))

from pgbackup import retention as r  # noqa: E402

UTC = timezone.utc
SOURCE = "rel-postgres.gvc.cpln.local"
PREFIX = "pg/backups"


def stamp(dt):
    return dt.strftime("%Y-%m-%dT%H-%M-%SZ")


def name_for(dt):
    return "postgres-%s.sql.gz" % stamp(dt)


def backups_at(*dts):
    out = []
    for dt in dts:
        n = name_for(dt)
        obj = r.ObjectInfo(PREFIX + "/" + n, 100, dt + timedelta(minutes=3), etag='"e"')
        man = r.ObjectInfo(PREFIX + "/" + n + r.MANIFEST_SUFFIX, 900, dt + timedelta(minutes=4))
        out.append(r.Backup(n, dt, obj, man))
    return out


def daily(end, days, hour=2):
    """One backup per day for `days` days, newest on `end`'s day."""
    base = end.replace(hour=hour, minute=0, second=0, microsecond=0)
    return [base - timedelta(days=i) for i in range(days)]


def manifest_for(dt, size=100, etag='"e"', **over):
    m = {
        "manifestVersion": 1,
        "complete": True,
        "dump": name_for(dt),
        "timestamp": dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": SOURCE,
        "size": size,
        "stored": {"size": size, "etag": etag, "md5": "bWQ1"},
    }
    m.update(over)
    return m


class TestSelectKeep(unittest.TestCase):
    def kept_dates(self, keep, backups):
        by = {b.name: b for b in backups}
        return sorted((by[n].timestamp for n in keep), reverse=True)

    def test_daily_keeps_newest_per_day(self):
        d = datetime(2026, 12, 3, tzinfo=UTC)
        times = [d.replace(hour=2), d.replace(hour=14), (d - timedelta(days=1)).replace(hour=2)]
        bs = backups_at(*times)
        keep = r.select_keep(bs, keep_daily=2, keep_weekly=0)
        self.assertEqual(self.kept_dates(keep, bs), [d.replace(hour=14), (d - timedelta(days=1)).replace(hour=2)])

    def test_gfs_seven_plus_four(self):
        now = datetime(2026, 12, 3, 8, tzinfo=UTC)  # Thursday, ISO week 49
        bs = backups_at(*daily(now, 40))
        keep = r.select_keep(bs, 7, 4)
        kept = self.kept_dates(keep, bs)
        # 7 dailies: Dec 3 .. Nov 27
        dailies = [now.replace(hour=2) - timedelta(days=i) for i in range(7)]
        # weeks: W49 newest = Dec 3 (already daily), W48 newest = Sun Nov 29 (daily),
        # W47 newest = Sun Nov 22, W46 newest = Sun Nov 15
        weeklies = [datetime(2026, 11, 22, 2, tzinfo=UTC), datetime(2026, 11, 15, 2, tzinfo=UTC)]
        self.assertEqual(kept, sorted(dailies + weeklies, reverse=True))
        self.assertEqual(keep[name_for(now.replace(hour=2))], ["daily", "weekly"])

    def test_gaps_never_expire_last_good_ones(self):
        # backups stopped for 20 days, then resumed for 2 days: the last 5 days
        # before the gap are still dailies because only days WITH a backup count
        now = datetime(2026, 12, 3, 8, tzinfo=UTC)
        recent = daily(now, 2)
        old = daily(now - timedelta(days=22), 10)
        bs = backups_at(*(recent + old))
        keep = r.select_keep(bs, 7, 0)
        self.assertEqual(len(keep), 7)
        self.assertIn(name_for(old[4]), keep)
        self.assertNotIn(name_for(old[5]), keep)

    def test_iso_week_53_and_year_boundary(self):
        # 2026-12-28 (Mon) .. 2027-01-03 (Sun) is ISO week 2026-W53;
        # 2027-01-04 (Mon) starts 2027-W01
        times = [datetime(2027, 1, 4, 2, tzinfo=UTC), datetime(2027, 1, 3, 2, tzinfo=UTC),
                 datetime(2027, 1, 1, 2, tzinfo=UTC), datetime(2026, 12, 28, 2, tzinfo=UTC),
                 datetime(2026, 12, 27, 2, tzinfo=UTC)]
        self.assertEqual(times[1].isocalendar()[:2], (2026, 53))
        bs = backups_at(*times)
        keep = r.select_keep(bs, keep_daily=1, keep_weekly=3)
        kept = sorted(self.kept_dates(keep, bs), reverse=True)
        # W01-2027 -> Jan 4, W53-2026 -> Jan 3 (not Jan 1 or Dec 28), W52 -> Dec 27
        self.assertEqual(kept, [times[0], times[1], times[4]])

    def test_weekly_zero(self):
        now = datetime(2026, 12, 3, 8, tzinfo=UTC)
        bs = backups_at(*daily(now, 20))
        self.assertEqual(len(r.select_keep(bs, 7, 0)), 7)


class TestPlan(unittest.TestCase):
    now = datetime(2026, 12, 3, 8, tzinfo=UTC)

    def test_ok_deletes_the_rest_oldest_first(self):
        bs = backups_at(*daily(self.now, 40))
        p = r.plan(bs, [], self.now, 7, 4, 36)
        self.assertEqual(p.status, "ok")
        self.assertEqual(len(p.keep), 9)
        self.assertEqual(len(p.delete), 31)
        self.assertEqual(p.delete, sorted(p.delete, key=lambda b: b.timestamp))
        self.assertFalse({b.name for b in p.delete} & set(p.keep))

    def test_stale_refuses(self):
        bs = backups_at(*daily(self.now - timedelta(hours=48), 40))
        p = r.plan(bs, [], self.now, 7, 4, 36)
        self.assertEqual(p.status, "stale")
        self.assertEqual(p.delete, [])

    def test_stale_boundary(self):
        newest = self.now - timedelta(hours=36)
        bs = backups_at(*daily(newest, 10, hour=newest.hour))
        self.assertEqual(r.plan(bs, [], self.now, 7, 4, 36).status, "ok")
        self.assertEqual(r.plan(bs, [], self.now + timedelta(seconds=1), 7, 4, 36).status, "stale")

    def test_no_backups_is_stale(self):
        self.assertEqual(r.plan([], [], self.now, 7, 4, 36).status, "stale")

    def test_short_history_deletes_nothing(self):
        bs = backups_at(*daily(self.now, 3))
        p = r.plan(bs, [], self.now, 7, 4, 36)
        self.assertEqual(p.status, "short")
        self.assertEqual(p.delete, [])
        self.assertIn("history shorter than policy", p.reason)

    def test_short_counts_days_not_backups(self):
        # 8 backups on 4 days is still short of 7 days
        times = []
        for t in daily(self.now, 4):
            times += [t, t + timedelta(hours=6)]
        p = r.plan(backups_at(*times), [], self.now + timedelta(hours=6), 7, 4, 36)
        self.assertEqual(p.status, "short")

    def test_stale_wins_over_short(self):
        bs = backups_at(*daily(self.now - timedelta(days=5), 2))
        self.assertEqual(r.plan(bs, [], self.now, 7, 4, 36).status, "stale")

    def test_two_a_day_deletes_the_older_same_day_backup(self):
        times = []
        for t in daily(self.now, 8):
            times += [t, t - timedelta(hours=1)]
        p = r.plan(backups_at(*times), [], self.now, 7, 0, 36)
        self.assertEqual(p.status, "ok")
        self.assertEqual(len(p.keep), 7)
        self.assertEqual(len(p.delete), 9)

    def test_orphans_only_when_older_than_max_age(self):
        old = r.ObjectInfo("x/old.manifest.json", 1, self.now)
        young = r.ObjectInfo("x/young.manifest.json", 1, self.now)
        orphans = [(old, self.now - timedelta(days=3)), (young, self.now - timedelta(hours=1))]
        p = r.plan(backups_at(*daily(self.now, 10)), orphans, self.now, 7, 4, 36)
        self.assertEqual(p.orphan_deletes, [old])


class TestClassifyAndVerify(unittest.TestCase):
    t = datetime(2026, 12, 1, 2, tzinfo=UTC)

    def test_classify(self):
        n = name_for(self.t)
        objs = [
            r.ObjectInfo(PREFIX + "/" + n, 100, self.t),
            r.ObjectInfo(PREFIX + "/" + n + ".manifest.json", 1, self.t),
            r.ObjectInfo(PREFIX + "/postgres-latest.sql.gz", 1, self.t),
            r.ObjectInfo(PREFIX + "/notes.txt", 1, self.t),
            r.ObjectInfo(PREFIX + "/sub/" + n, 1, self.t),
            r.ObjectInfo("other/" + n, 1, self.t),
        ]
        dumps, manifests, ignored = r.classify(objs, "/" + PREFIX + "/")
        self.assertEqual(list(dumps), [n])
        self.assertEqual(list(manifests), [n])
        self.assertEqual(ignored, 4)

    def check(self, manifest, dump_size=100, dump_etag='"e"', provider="minio", md5=None,
              manifest_lm=None):
        n = name_for(self.t)
        dump = r.ObjectInfo(PREFIX + "/" + n, dump_size, self.t, etag=dump_etag, md5=md5)
        mobj = r.ObjectInfo(PREFIX + "/" + n + ".manifest.json", 1, manifest_lm or self.t + timedelta(minutes=5))
        return r.check_backup(manifest, n, dump, mobj, SOURCE, provider)

    def test_valid(self):
        self.assertIsNone(self.check(manifest_for(self.t)))

    def test_etag_quotes_ignored(self):
        self.assertIsNone(self.check(manifest_for(self.t, etag="e")))

    def test_rejections(self):
        cases = {
            "not a JSON object": None,
            "manifestVersion": manifest_for(self.t, manifestVersion=2),
            "version bool": manifest_for(self.t, manifestVersion=True),
            "not complete": manifest_for(self.t, complete="true"),
            "source": manifest_for(self.t, source="other-postgres.gvc.cpln.local"),
            "dump": manifest_for(self.t, dump="postgres-x.sql.gz"),
            "timestamp": manifest_for(self.t, timestamp="2026-12-01T02:00:01Z"),
        }
        for label, m in cases.items():
            with self.subTest(label):
                self.assertIsNotNone(self.check(m))

    def test_size_mismatch(self):
        self.assertIn("size", self.check(manifest_for(self.t), dump_size=99))

    def test_etag_mismatch(self):
        self.assertIn("ETag", self.check(manifest_for(self.t), dump_etag='"other"'))

    def test_dump_missing(self):
        n = name_for(self.t)
        mobj = r.ObjectInfo("k", 1, self.t)
        self.assertEqual(r.check_backup(manifest_for(self.t), n, None, mobj, SOURCE, "aws"), "dump not listed")

    def test_future_timestamp(self):
        self.assertIn("later", self.check(manifest_for(self.t), manifest_lm=self.t - timedelta(minutes=11)))
        self.assertIsNone(self.check(manifest_for(self.t), manifest_lm=self.t - timedelta(minutes=9)))

    def test_gcp_uses_md5(self):
        self.assertIsNone(self.check(manifest_for(self.t), provider="gcp", md5="bWQ1", dump_etag=None))
        self.assertIn("md5", self.check(manifest_for(self.t), provider="gcp", md5="b3RoZXI=", dump_etag=None))


class TestHelpers(unittest.TestCase):
    def test_parse_iso(self):
        want = datetime(2026, 12, 3, 2, 3, 41, tzinfo=UTC)
        for text in ("2026-12-03T02:03:41Z", "2026-12-03T02:03:41+00:00", "2026-12-03T02:03:41.000Z",
                     "2026-12-03T03:03:41+01:00"):
            self.assertEqual(r.parse_iso(text), want, text)

    def test_normalize_prefix(self):
        self.assertEqual(r.normalize_prefix("/a/b/"), "a/b")
        self.assertEqual(r.normalize_prefix("/"), "")


if __name__ == "__main__":
    unittest.main()
