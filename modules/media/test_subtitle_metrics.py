"""Tests for subtitle-metrics.py: python3 modules/media/test_subtitle_metrics.py"""

import datetime
import http.server
import importlib.util
import os
import sqlite3
import stat
import tempfile
import threading
import unittest

spec = importlib.util.spec_from_file_location(
    "subtitle_metrics", os.path.join(os.path.dirname(os.path.abspath(__file__)), "subtitle-metrics.py"))
metrics = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metrics)

NOW = datetime.datetime(2027, 1, 1, 12, 0, 0)

# The columns the job reads, as Bazarr 1.6.3 creates them.
SCHEMA = """
CREATE TABLE table_history (id INTEGER PRIMARY KEY, action INTEGER NOT NULL, description TEXT NOT NULL,
    language TEXT, provider TEXT, timestamp DATETIME NOT NULL);
CREATE TABLE table_history_movie (id INTEGER PRIMARY KEY, action INTEGER NOT NULL, description TEXT NOT NULL,
    language TEXT, provider TEXT, timestamp DATETIME NOT NULL);
CREATE TABLE table_blacklist (id INTEGER PRIMARY KEY, language TEXT, provider TEXT, timestamp DATETIME);
CREATE TABLE table_blacklist_movie (id INTEGER PRIMARY KEY, language TEXT, provider TEXT, timestamp DATETIME);
CREATE TABLE table_missing_subtitles (id INTEGER PRIMARY KEY, media_type TEXT NOT NULL,
    media_id INTEGER NOT NULL, language TEXT NOT NULL);
"""


def hours_ago(hours):
    """A timestamp the way SQLAlchemy stores it in SQLite."""
    return (NOW - datetime.timedelta(hours=hours)).strftime("%Y-%m-%d %H:%M:%S.%f")


class DatabaseTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript(SCHEMA)

    def history(self, action, hours, language="nl", provider="tvsubtitles", description="", table="table_history"):
        self.db.execute(f"INSERT INTO {table} (action, description, language, provider, timestamp) "
                        "VALUES (?, ?, ?, ?, ?)", (action, description, language, provider, hours_ago(hours)))

    def blacklist(self, hours, language="nl", provider="tvsubtitles", table="table_blacklist"):
        self.db.execute(f"INSERT INTO {table} (language, provider, timestamp) VALUES (?, ?, ?)",
                        (language, provider, hours_ago(hours)))

    def events(self):
        return metrics.events_last_day(self.db, NOW)

    def test_counts_only_the_last_24_hours(self):
        self.history(1, hours=1)
        self.history(1, hours=23.9)
        self.history(1, hours=24.1)
        self.assertEqual(self.events(), {("downloaded", "series", "nl", "tvsubtitles"): 2})

    def test_older_events_stay_as_zero(self):
        # so graphs drop to 0 rather than showing a gap
        self.history(6, hours=100, provider="openai_compatible")
        self.assertEqual(self.events(), {("translated", "series", "nl", "openai_compatible"): 0})

    def test_names_every_history_action(self):
        for action in range(7):
            self.history(action, hours=1)
        self.assertEqual({key[0] for key in self.events()},
                         {"deleted", "downloaded", "manual", "upgraded", "uploaded", "synced", "translated"})

    def test_an_unknown_action_is_kept(self):
        self.history(9, hours=1)
        self.assertEqual(self.events(), {("action_9", "series", "nl", "tvsubtitles"): 1})

    def test_blacklist_entries_are_rejections(self):
        self.blacklist(hours=1)
        self.blacklist(hours=30)
        self.assertEqual(self.events(), {("rejected", "series", "nl", "tvsubtitles"): 1})

    def test_restored_subtitles_are_not_downloads(self):
        self.history(3, hours=1, provider="opensubtitlescom",
                     description="opensubtitlescom subtitles restored, because the ones from tvsubtitles that "
                                 "replaced them were rejected.")
        self.assertEqual(self.events(), {("restored", "series", "nl", "opensubtitlescom"): 1})

    def test_hearing_impaired_and_forced_count_with_their_language(self):
        self.history(1, hours=1, language="nl:hi")
        self.history(1, hours=1, language="nl:forced")
        self.history(1, hours=1, language="nl")
        self.assertEqual(self.events(), {("downloaded", "series", "nl", "tvsubtitles"): 3})

    def test_brazilian_portuguese_gets_its_usual_code(self):
        self.history(1, hours=1, language="pb")
        self.history(1, hours=1, language="pb:hi")
        self.assertEqual(self.events(), {("downloaded", "series", "pt-BR", "tvsubtitles"): 2})

    def test_synced_rows_have_no_provider(self):
        self.history(5, hours=1, provider=None)
        self.history(5, hours=1, language=None, provider=None)
        self.assertEqual(self.events(), {("synced", "series", "nl", ""): 1, ("synced", "series", "", ""): 1})

    def test_movies_are_separate(self):
        self.history(1, hours=1, table="table_history_movie")
        self.blacklist(hours=1, table="table_blacklist_movie")
        self.assertEqual(self.events(), {("downloaded", "movie", "nl", "tvsubtitles"): 1,
                                         ("rejected", "movie", "nl", "tvsubtitles"): 1})

    def test_blacklist_size(self):
        self.blacklist(hours=1)
        self.blacklist(hours=1000)
        self.blacklist(hours=1, provider="legendasnet", language="pb", table="table_blacklist_movie")
        self.assertEqual(metrics.blacklisted(self.db),
                         {("series", "tvsubtitles"): 2, ("movie", "legendasnet"): 1})

    def test_missing_per_language(self):
        for media_id, (media, language) in enumerate(
                [("series", "nl"), ("series", "nl:hi"), ("series", "pb"), ("movie", "nl")]):
            self.db.execute("INSERT INTO table_missing_subtitles (media_type, media_id, language) VALUES (?, ?, ?)",
                            (media, media_id, language))
        self.assertEqual(metrics.missing(self.db), {("series", "nl"): 2, ("series", "pt-BR"): 1, ("movie", "nl"): 1})


class BlockedProvidersTest(unittest.TestCase):
    def test_only_blocks_that_have_not_ended(self):
        text = ("{'opensubtitlescom': ('DownloadLimitExceeded', datetime.datetime(2027, 1, 1, 15, 12, 5, 123), "
                "'6 hours'), 'tvsubtitles': ('TooManyRequests', datetime.datetime(2027, 1, 1, 11, 59), '1 hour')}")
        self.assertEqual(metrics.blocked_providers(text, NOW), {("opensubtitlescom", "DownloadLimitExceeded"): 1})

    def test_nothing_blocked(self):
        self.assertEqual(metrics.blocked_providers("{}", NOW), {})
        self.assertEqual(metrics.blocked_providers("", NOW), {})

    def test_a_changed_format_is_an_error(self):
        # rather than reporting that no provider is blocked
        for text in ("{'tvsubtitles': {'reason': 'TooManyRequests'}}",
                     "{'a': ('X', datetime.datetime(2027, 1, 1, 15, 0), '1'), 'b': ('Y', 1798800000, '1')}"):
            with self.subTest(text), self.assertRaises(ValueError):
                metrics.blocked_providers(text, NOW)


class LapseTest(unittest.TestCase):
    def serve(self, status, body):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(status)
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.handle_request, daemon=True).start()
        return f"http://127.0.0.1:{server.server_port}"

    def test_up(self):
        self.assertEqual(metrics.lapse_up(self.serve(200, b'{"paused": false}')), 1)

    def test_error_or_no_answer_is_down(self):
        self.assertEqual(metrics.lapse_up(self.serve(500, b"{}")), 0)
        self.assertEqual(metrics.lapse_up(self.serve(200, b"<html>")), 0)
        self.assertEqual(metrics.lapse_up("http://127.0.0.1:1"), 0)


class MainTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.data, self.out = os.path.join(tmp.name, "bazarr"), os.path.join(tmp.name, "out")
        for path in (os.path.join(self.data, "db"), os.path.join(self.data, "config"), self.out):
            os.makedirs(path)
        self.file = os.path.join(self.out, "subtitle-metrics.prom")

    def create_database(self):
        db = sqlite3.connect(os.path.join(self.data, "db", "bazarr.db"))
        self.addCleanup(db.close)
        db.execute("PRAGMA journal_mode=WAL")
        db.executescript(SCHEMA)
        db.execute("INSERT INTO table_history (action, description, language, provider, timestamp) "
                   "VALUES (1, '', 'nl', 'tv\"subtitles', ?)", (str(datetime.datetime.now()),))
        db.commit()
        return db

    def run_main(self):
        return metrics.main(self.data, "http://127.0.0.1:1", self.out)

    def test_writes_a_world_readable_file(self):
        self.create_database()
        self.run_main()
        with open(self.file) as f:
            text = f.read()
        self.assertIn('subtitle_events_last_day{event="downloaded",media="series",language="nl",'
                      'provider="tv\\"subtitles"} 1\n', text)
        self.assertIn("\nlapse_up 0\n", text)
        self.assertRegex(text, r"\nsubtitle_metrics_last_run_timestamp_seconds \d{10}")
        self.assertEqual(stat.S_IMODE(os.stat(self.file).st_mode), 0o644)
        self.assertEqual(os.listdir(self.out), ["subtitle-metrics.prom"])

    def test_does_not_change_the_database(self):
        db = self.create_database()
        before = list(db.iterdump())
        self.run_main()
        self.assertEqual(list(db.iterdump()), before)

    def test_a_failed_run_leaves_the_previous_file(self):
        with open(self.file, "w") as f:
            f.write("old\n")
        with self.assertRaises(sqlite3.Error):
            self.run_main()
        with open(self.file) as f:
            self.assertEqual(f.read(), "old\n")
        self.assertEqual(os.listdir(os.path.join(self.data, "db")), [])  # and creates no empty database


if __name__ == "__main__":
    unittest.main()
