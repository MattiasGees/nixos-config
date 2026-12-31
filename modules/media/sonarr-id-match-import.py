"""Import Sonarr downloads that are blocked only because they matched by ID.

When a release title doesn't parse to the series (e.g. the 2026 HBO "Harry
Potter" ships as "Harry.Potter.and.the.Philosophers.Stone.S01E01..."), Sonarr
grabs it through an ID-based indexer search but then refuses to import it:
"Found matching series via grab history, but release was matched to series
by ID. Automatic import is not possible." (CompletedDownloadService.)

This does what the Manual Import dialog does for those queue items only, once
the download client reports them complete, and only for files Sonarr itself
maps cleanly: the grabbed series, episodes that were part of the grab, no
import rejections, and no episode that another file is already being imported
for. Anything else stays blocked.

API: /api/v5 of Sonarr 5.0 (the same endpoints its own UI uses).

With METRICS_DIR set, every successful run ends by writing
sonarr-id-match-import.prom there for node_exporter's textfile collector:
the blocked downloads and skipped files (by reason) of the latest run, and a
running total of files handed to ManualImport, read back from the previous
file. Blocked and skipped are not totals because the same download is seen
again on every run until it's dealt with. A failed run writes nothing, so
the last-run timestamp goes stale.
"""

import collections
import json
import math
import os
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

BLOCK_MESSAGE = "release was matched to series by ID"

BASE_URL = os.environ.get("SONARR_URL", "http://127.0.0.1:8989").rstrip("/")
DRY_RUN = os.environ.get("DRY_RUN", "") not in ("", "0")
METRICS_DIR = os.environ.get("METRICS_DIR", "")
METRICS_FILE = "sonarr-id-match-import.prom"

SKIP_REASONS = ("rejected", "other_series", "no_episodes", "not_in_grab", "no_quality", "already_claimed")

LAST_RUN = "sonarr_id_match_import_last_run_timestamp_seconds"
IN_PROGRESS = "sonarr_id_match_import_in_progress"
BLOCKED = "sonarr_id_match_import_blocked_downloads"
SKIPPED = "sonarr_id_match_import_files_skipped"
IMPORTED = "sonarr_id_match_import_files_imported_total"
METRICS = (
    (LAST_RUN, "gauge", "End of the last successful run, including runs skipped while an import was in progress."),
    (IN_PROGRESS, "gauge", "1 if the last run skipped because a ManualImport command was queued or running."),
    (BLOCKED, "gauge", "Completed queue items blocked as matched to the series by ID, in the last full run."),
    (SKIPPED, "gauge", "Files of those downloads skipped in the last full run, by reason."),
    (IMPORTED, "counter", "Files handed to Sonarr's ManualImport."),
)


def api_key():
    if "SONARR_API_KEY" in os.environ:
        return os.environ["SONARR_API_KEY"]
    return ET.parse(os.environ["CONFIG"]).getroot().findtext("ApiKey")


KEY = api_key()


def call(method, path, params=None, body=None):
    url = f"{BASE_URL}/api/v5/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params, doseq=True)
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("X-Api-Key", KEY)
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=120) as resp:
        return json.load(resp)


def blocked_by_id_match(item):
    if item.get("trackedDownloadState") != "importBlocked":
        return False
    # The block message and state stay on the item when qBittorrent rechecks,
    # moves or re-downloads the torrent; Sonarr itself only imports while the
    # client reports it complete (CompletedDownloadService.Check).
    if item.get("status") != "completed":
        return False
    if not item.get("seriesId") or not item.get("downloadId"):
        return False
    return any(
        BLOCK_MESSAGE in message
        for status in item.get("statusMessages") or []
        for message in status.get("messages") or []
    )


def queue_items():
    page, items = 1, []
    while True:
        resp = call("GET", "queue", {
            "page": page,
            "pageSize": 100,
            "includeUnknownSeriesItems": "false",
        })
        items += resp["records"]
        if page * resp["pageSize"] >= resp["totalRecords"]:
            return items
        page += 1


def importable_files(item, claimed, skipped):
    """Files of one queue item that are safe to import, as ManualImportFile.

    claimed holds the episode IDs already being imported this run, and gets
    the episodes of every file returned here added to it. skipped (a Counter)
    gets one count per skipped file under its SKIP_REASONS key.
    """
    series_id = item["seriesId"]
    grabbed = set(item.get("episodeIds") or [])
    # No seriesId: with one, ManualImportService.ProcessFolder forces that
    # series onto every file of a folder download. Without it, Sonarr parses
    # the folder name and only falls back to the grabbed series when that
    # finds nothing, so a release that parses to another series is caught by
    # the series check below.
    candidates = call("GET", "manualimport", {
        "downloadIds": item["downloadId"],
        "filterExistingFiles": "true",
    })

    files = []
    for c in candidates:
        name = c.get("relativePath") or c.get("path")
        episode_ids = [e["id"] for e in c.get("episodes") or []]
        reasons = [r.get("message") for r in c.get("rejections") or []]
        reason = "rejected"
        if not reasons:
            if (c.get("series") or {}).get("id") != series_id:
                reason = "other_series"
                reasons.append("not matched to the grabbed series")
            elif not episode_ids:
                reason = "no_episodes"
                reasons.append("no episodes identified")
            elif not set(episode_ids) <= grabbed:
                reason = "not_in_grab"
                reasons.append(f"episodes {episode_ids} not in grab {sorted(grabbed)}")
            elif not c.get("quality") or not c.get("languages"):
                reason = "no_quality"
                reasons.append("no quality or language")
            elif claimed & set(episode_ids):
                reason = "already_claimed"
                # ManualImport imports each file without an upgrade check, so
                # a second file for the same episode would replace the first
                # whatever its quality. While its download stays blocked, the
                # next run sees this file again, with Sonarr's upgrade
                # rejection if it isn't better.
                reasons.append(
                    f"episodes {sorted(claimed & set(episode_ids))} already "
                    "being imported from another file")
        if reasons:
            skipped[reason] += 1
            print(f"  skip {name}: {'; '.join(map(str, reasons))}")
            continue

        claimed.update(episode_ids)
        print(f"  import {name} -> episodes {episode_ids}")
        files.append({
            "path": c["path"],
            "folderName": c.get("folderName"),
            "seriesId": series_id,
            "episodeIds": episode_ids,
            "quality": c["quality"],
            "languages": c["languages"],
            "releaseGroup": c.get("releaseGroup"),
            "indexerFlags": c.get("indexerFlags", 0),
            "releaseType": c.get("releaseType", "unknown"),
            "downloadId": item["downloadId"],
        })
    return files


def read_metrics(path):
    """Series (as written, labels included) -> value from a previous file.

    A missing or unreadable file gives {}; lines that don't parse are skipped.
    """
    values = {}
    try:
        with open(path) as f:
            lines = f.readlines()
    except (OSError, ValueError):
        return values
    for line in lines:
        parts = line.rsplit(None, 1)
        if line.startswith("#") or len(parts) != 2:
            continue
        try:
            value = float(parts[1])
        except ValueError:
            continue
        if math.isfinite(value):
            values[parts[0]] = value
    return values


def write_metrics(path, values):
    """Write every series in METRICS order, atomically and world-readable."""
    lines = []
    for name, kind, help_text in METRICS:
        lines += [f"# HELP {name} {help_text}", f"# TYPE {name} {kind}"]
        series = [f'{name}{{reason="{r}"}}' for r in SKIP_REASONS] if name == SKIPPED else [name]
        lines += [f"{s} {float(values.get(s, 0))!r}" for s in series]
    # node_exporter only reads *.prom, so it never sees the half-written file.
    tmp = os.path.join(os.path.dirname(path), f".{os.path.basename(path)}.tmp")
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def finish(path, values):
    values[LAST_RUN] = time.time()
    if path:
        write_metrics(path, values)
    return 0


def main():
    path = os.path.join(METRICS_DIR, METRICS_FILE) if METRICS_DIR else None
    previous = read_metrics(path) if path else {}
    values = {IMPORTED: previous.get(IMPORTED, 0)}

    # Copying a 2160p episode off the seedbox takes ~10 minutes, longer than
    # the timer interval. The queue item stays importBlocked until the import
    # finishes, so don't queue a second import of the same files meanwhile.
    busy = [
        c for c in call("GET", "command")
        if (c.get("name"), c.get("status")) in (
            ("ManualImport", "queued"), ("ManualImport", "started"))
    ]
    if busy:
        print(f"ManualImport already {busy[0]['status']} (id {busy[0]['id']}), skipping this run")
        # This run didn't look at the queue: keep the last full run's counts.
        values.update({s: v for s, v in previous.items() if s.startswith((BLOCKED, SKIPPED))})
        values[IN_PROGRESS] = 1
        return finish(path, values)

    blocked = [i for i in queue_items() if blocked_by_id_match(i)]
    claimed = set()
    skipped = collections.Counter()
    for item in blocked:
        print(f"{item['title']} (series {item['seriesId']}, {item['downloadId']}):")
        files = importable_files(item, claimed, skipped)
        if not files:
            continue
        if DRY_RUN:
            print("  dry run: not importing")
            continue
        # importMode auto: copy or move exactly as an automatic import of this
        # download would (copy while the client still needs the files).
        cmd = call("POST", "command", body={
            "name": "ManualImport",
            "files": files,
            "importMode": "auto",
        })
        values[IMPORTED] += len(files)
        print(f"  queued ManualImport command {cmd['id']}")

    values[BLOCKED] = len(blocked)
    values.update({f'{SKIPPED}{{reason="{r}"}}': skipped[r] for r in SKIP_REASONS})
    values[IN_PROGRESS] = 0
    return finish(path, values)


if __name__ == "__main__":
    sys.exit(main())
