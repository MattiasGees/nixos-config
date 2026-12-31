"""Write what Bazarr and LAPSE do with subtitles as Prometheus metrics.

exportarr (server/monitoring.nix) reports how many subtitles exist and are
missing, but not what happened to them: how many were downloaded, synced by
LAPSE, rejected, or translated, and which providers are blocked. Bazarr keeps
that in its database, which this reads (never writes).

Events are counts over the last 24 hours instead of running totals: Bazarr
deletes the history of a series together with the series, which would make a
total go down. A combination seen before stays at 0.

Writes subtitle-metrics.prom in METRICS_DIR for node_exporter's textfile
collector. A failed run writes nothing, so the last-run timestamp goes stale.
"""

import collections
import contextlib
import datetime
import json
import os
import re
import sqlite3
import time
import urllib.request

METRICS_FILE = "subtitle-metrics.prom"

# TableHistory.action, see Bazarr's history pages.
ACTIONS = ("deleted", "downloaded", "manual", "upgraded", "uploaded", "synced", "translated")
MEDIA = (("series", ""), ("movie", "_movie"))

METRICS = (
    ("subtitle_events_last_day", ("event", "media", "language", "provider"),
     "Subtitles per event in the last 24 hours; rejected means blacklisted, by our LAPSE patch or by hand."),
    ("subtitle_missing", ("media", "language"), "Subtitles Bazarr lists as missing."),
    ("subtitle_blacklisted", ("media", "provider"), "Entries in Bazarr's blacklist."),
    ("subtitle_provider_blocked", ("provider", "reason"), "1 while Bazarr skips this provider; no series otherwise."),
    ("lapse_up", (), "1 if LAPSE answers."),
    ("subtitle_metrics_last_run_timestamp_seconds", (), "End of the last successful run."),
)


def base_language(code):
    """nl:hi and nl:forced count as nl. Bazarr calls Brazilian Portuguese pb."""
    language = (code or "").split(":")[0]
    return "pt-BR" if language == "pb" else language


def events_last_day(db, now):
    # The format SQLAlchemy stores, so comparing as text works. Local time, like Bazarr's.
    since = (now - datetime.timedelta(days=1)).strftime("%Y-%m-%d %H:%M:%S.%f")
    events = collections.Counter()
    for media, suffix in MEDIA:
        # The description is the one _restore_subtitles in our LAPSE patch writes.
        for action, restored, language, provider, count in db.execute(
                "SELECT action, description LIKE '% subtitles restored, because %', language, provider, "
                f"sum(timestamp > ?) FROM table_history{suffix} GROUP BY 1, 2, 3, 4", (since,)):
            event = "restored" if restored else ACTIONS[action] if action < len(ACTIONS) else f"action_{action}"
            events[event, media, base_language(language), provider or ""] += count
        for language, provider, count in db.execute(
                f"SELECT language, provider, sum(timestamp > ?) FROM table_blacklist{suffix} GROUP BY 1, 2", (since,)):
            events["rejected", media, base_language(language), provider or ""] += count
    return dict(events)


def blacklisted(db):
    return {(media, provider or ""): count for media, suffix in MEDIA for provider, count in db.execute(
        f"SELECT provider, count(*) FROM table_blacklist{suffix} GROUP BY 1")}


def missing(db):
    counts = collections.Counter()
    for media, language, count in db.execute(
            "SELECT media_type, language, count(*) FROM table_missing_subtitles GROUP BY 1, 2"):
        counts[media, base_language(language)] += count
    return dict(counts)


def blocked_providers(text, now):
    """From throttled_providers.dat, a Python dict: {'name': ('Reason', datetime.datetime(...), '1 hour')}.

    Bazarr only removes a block when it next looks at it, so skip the ones that have ended.
    """
    blocks = re.findall(r"'([^']+)': \('([^']+)', datetime\.datetime\(([\d, ]+)\)", text)
    if len(blocks) != text.count("': "):
        raise ValueError(f"unexpected format of throttled_providers.dat: {text}")
    return {(name, reason): 1 for name, reason, until in blocks
            if datetime.datetime(*map(int, until.split(","))) > now}


def lapse_up(url):
    try:
        with urllib.request.urlopen(f"{url}/api/summary", timeout=10) as response:
            json.load(response)
    except (OSError, ValueError):
        return 0
    return 1


def label(value):
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def write_metrics(path, values):
    """Atomically and world-readable: node_exporter runs as another user."""
    lines = []
    for name, labels, help_text in METRICS:
        lines += [f"# HELP {name} {help_text}", f"# TYPE {name} gauge"]
        for key, value in sorted(values[name].items()):
            pairs = ",".join(f'{k}="{label(v)}"' for k, v in zip(labels, key))
            lines.append(f"{name}{{{pairs}}} {value}" if pairs else f"{name} {value}")
    # node_exporter only reads *.prom, so it never sees the half-written file.
    tmp = os.path.join(os.path.dirname(path), f".{os.path.basename(path)}.tmp")
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main(data_dir, lapse_url, metrics_dir):
    now = datetime.datetime.now()
    try:
        with open(f"{data_dir}/config/throttled_providers.dat") as f:
            throttled = f.read()
    except FileNotFoundError:  # no provider has ever been blocked
        throttled = ""
    with contextlib.closing(sqlite3.connect(f"file:{data_dir}/db/bazarr.db?mode=ro", uri=True, timeout=30)) as db:
        values = {
            "subtitle_events_last_day": events_last_day(db, now),
            "subtitle_missing": missing(db),
            "subtitle_blacklisted": blacklisted(db),
        }
    values["subtitle_provider_blocked"] = blocked_providers(throttled, now)
    values["lapse_up"] = {(): lapse_up(lapse_url)}
    values["subtitle_metrics_last_run_timestamp_seconds"] = {(): int(time.time())}
    write_metrics(os.path.join(metrics_dir, METRICS_FILE), values)


if __name__ == "__main__":
    main(os.environ["BAZARR_DATA_DIR"], os.environ["LAPSE_URL"].rstrip("/"), os.environ["METRICS_DIR"])
