"""Clear Sonarr and Radarr queue items that the app will never deal with itself.

One run handles one app (APP=sonarr or radarr).

Imports by ID: when a release title doesn't parse to the series or movie (e.g.
the 2026 HBO "Harry Potter" ships as
"Harry.Potter.and.the.Philosophers.Stone.S01E01..."), the app grabs it through
an ID-based indexer search but then refuses to import it: "... release was
matched to series by ID. Automatic import is not possible."
(CompletedDownloadService.) This does what the Manual Import dialog does for
those queue items only, once the download client reports them complete, and
only for files the app itself maps cleanly: the grabbed series or movie,
episodes that were part of the grab, no import rejections, and no episode or
movie that another file is already being imported for. Anything else stays
blocked.

Leftovers: a finished download that is only "not an upgrade" stays in the
queue forever. It is removed with Ignore Download (no blocklisting, no new
search; the torrent stays in the client), as is an ID-matched download whose
files are all not upgrades or already imported. Downloads grabbed through
Interactive Search are left for whoever grabbed them. A rejection saying
"AfterRename:" doesn't count as not an upgrade: the release title scored as an
upgrade and only the renamed file lost a custom format, so ignoring it would
hide a naming misconfiguration while the app re-grabs such releases.

Delay profile: with DELAY_PROFILE set (a JSON object), the fields it names are
put back on the app's default delay profile whenever they differ.

API: /api/v5 of Sonarr 5.0 and /api/v3 of Radarr 7 (the same endpoints their
own UIs use).

With METRICS_DIR set, every successful run ends by writing
arr-queue-cleaner-<app>.prom there for node_exporter's textfile collector:
the blocked downloads and skipped files (by reason) of the latest run, and
running totals (files imported, leftovers ignored), read back from the
previous file. Blocked and skipped are not totals because the same download is
seen again on every run until it's dealt with. A failed run writes nothing, so
the last-run timestamp goes stale.
"""

import collections
import json
import math
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

APPS = {
    "sonarr": {
        "url": "http://127.0.0.1:8989",
        "api": "/api/v5",
        "block_message": "release was matched to series by ID",
        "media": "series",
        "media_id": "seriesId",
        "unknown_items_param": "includeUnknownSeriesItems",
        "download_id_param": "downloadIds",
        "rejection_field": "message",
        "ignore_params": {"removalMethod": "ignore", "blocklistMethod": "doNotBlocklist"},
        "not_upgrade": (
            "Not an upgrade for existing episode file(s).",
            "Not a quality revision upgrade for existing episode file(s)",
            "Not a Custom Format upgrade for existing episode file(s).",
        ),
        "already_imported": "Episode file already imported at",
    },
    "radarr": {
        "url": "http://127.0.0.1:7878",
        "api": "/api/v3",
        "block_message": "release was matched to movie by ID",
        "media": "movie",
        "media_id": "movieId",
        "unknown_items_param": "includeUnknownMovieItems",
        "download_id_param": "downloadId",
        "rejection_field": "reason",
        "ignore_params": {
            "removeFromClient": "false",
            "blocklist": "false",
            "skipRedownload": "false",
            "changeCategory": "false",
        },
        "not_upgrade": (
            "Not an upgrade for existing movie file.",
            "Not a quality revision upgrade for existing movie file(s)",
            "Not a Custom Format upgrade for existing movie file(s).",
        ),
        "already_imported": "Movie file already imported at",
    },
}

APP_NAME = os.environ["APP"]
APP = APPS[APP_NAME]
BASE_URL = os.environ.get("ARR_URL", APP["url"]).rstrip("/")
DRY_RUN = os.environ.get("DRY_RUN", "") not in ("", "0")
METRICS_DIR = os.environ.get("METRICS_DIR", "")
DELAY_PROFILE = json.loads(os.environ.get("DELAY_PROFILE") or "{}")
METRICS_FILE = f"arr-queue-cleaner-{APP_NAME}.prom"

SKIP_REASONS = ("rejected", "other_title", "no_episodes", "not_in_grab", "no_quality", "already_claimed")

LAST_RUN = "arr_queue_cleaner_last_run_timestamp_seconds"
BLOCKED = "arr_queue_cleaner_blocked_downloads"
SKIPPED = "arr_queue_cleaner_files_skipped"
IMPORTED = "arr_queue_cleaner_files_imported_total"
IGNORED = "arr_queue_cleaner_leftovers_ignored_total"
# HELP and TYPE must stay identical in both apps' files: node_exporter merges
# the files into one metric family and, if they differ, drops it and sets
# node_textfile_scrape_error (NodeTextFileCollectorScrapeError has no `for:`).
METRICS = (
    (LAST_RUN, "gauge", "End of the last successful run."),
    (BLOCKED, "gauge", "Completed queue items blocked as matched by ID, in the last run "
     "not skipped for a busy ManualImport."),
    (SKIPPED, "gauge", "Files of those downloads skipped in that run, by reason."),
    (IMPORTED, "counter", "Files handed to the app's ManualImport."),
    (IGNORED, "counter", "Leftover queue items removed with Ignore Download."),
)


def series_key(name, **labels):
    """A series of this app as written to the metrics file."""
    labels = {"app": APP_NAME, **labels}
    return name + "{" + ",".join(f'{k}="{v}"' for k, v in labels.items()) + "}"


def api_key():
    if "ARR_API_KEY" in os.environ:
        return os.environ["ARR_API_KEY"]
    return ET.parse(os.environ["CONFIG"]).getroot().findtext("ApiKey")


KEY = api_key()


def call(method, path, params=None, body=None):
    url = f"{BASE_URL}{APP['api']}/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params, doseq=True)
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("X-Api-Key", KEY)
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=120) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def blocked_by_id_match(item):
    if item.get("trackedDownloadState") != "importBlocked":
        return False
    # The block message and state stay on the item when qBittorrent rechecks,
    # moves or re-downloads the torrent; the app itself only imports while the
    # client reports it complete (CompletedDownloadService.Check).
    if item.get("status") != "completed":
        return False
    if not item.get(APP["media_id"]) or not item.get("downloadId"):
        return False
    return any(APP["block_message"] in message for message in status_messages(item))


def status_messages(item):
    return [m for status in item.get("statusMessages") or [] for m in status.get("messages") or [] if m]


def is_old_news(message):
    """Whether a rejection only says there's nothing here to upgrade."""
    # "... AfterRename: ... even though BeforeRename: ... did." starts like the
    # plain Custom Format rejection but needs a human (see the top).
    if "AfterRename:" in message:
        return False
    return message.startswith(APP["not_upgrade"] + (APP["already_imported"],))


def is_leftover(item):
    """Whether a queue item is finished and held back only as not an upgrade."""
    # With an empty downloadId the app drops the history filter, so
    # grabbed_interactively would read other downloads' grabs.
    if not (item.get("downloadId") or "").strip():
        return False
    if item.get("status") != "completed" or item.get("trackedDownloadStatus") != "warning":
        return False
    # Radarr leaves a single-file rejection in importPending.
    if item.get("trackedDownloadState") not in ("importBlocked", "importPending"):
        return False
    # "Already imported" alone doesn't count, but may accompany a not-upgrade
    # message (a season pack with some episodes imported).
    messages = status_messages(item)
    if not all(is_old_news(m) for m in messages):
        return False
    return any(m.startswith(APP["not_upgrade"]) for m in messages)


def grabbed_interactively(item):
    """Whether someone picked this download in Interactive Search."""
    records = call("GET", "history", {
        "downloadId": item["downloadId"],
        "eventType": 1,  # grabbed
        "page": 1,
        "pageSize": 10,
    })["records"]
    return any(
        key.lower() == "releasesource" and value == "InteractiveSearch"
        for record in records
        for key, value in (record.get("data") or {}).items()
    )


def ignore(item):
    """Remove a queue item with Ignore Download, keeping it in the client.

    False if nothing was removed: a dry run, or the item was already gone.
    """
    if DRY_RUN:
        print("  dry run: not ignoring")
        return False
    try:
        call("DELETE", f"queue/{item['id']}", APP["ignore_params"])
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise
        # Removed by someone else since the queue was read.
        print("  already gone from the queue")
        return False
    print("  removed from the queue (Ignore Download)")
    return True


def ignore_unless_interactive(item, values, why):
    """Ignore and count an item with nothing to upgrade. False if left alone.

    why holds the rejections that qualified it, printed one per line.
    """
    if grabbed_interactively(item):
        print("  not an upgrade, but grabbed through Interactive Search: leaving it")
        return False
    for line in why:
        print(f"  because {line}")
    if ignore(item):
        values[series_key(IGNORED)] += 1
    return True


def enforce_delay_profile(declared):
    """Put the declared fields back on the default delay profile if they differ."""
    profile = call("GET", "delayprofile/1")
    for key in declared:
        if key not in profile:
            print(f"WARNING: {APP_NAME} delay profile has no field {key}; setting it anyway")
    changed = {k: v for k, v in declared.items() if profile.get(k) != v}
    if not changed:
        return False
    was = {k: profile.get(k) for k in changed}
    if DRY_RUN:
        print(f"dry run: not changing the delay profile from {was} to {changed}")
    else:
        call("PUT", "delayprofile/1", body={**profile, **declared})
        print(f"delay profile changed from {was} to {changed}")
    return True


def queue_items():
    # The queue is sorted live, so an item can show up on two pages.
    page, items = 1, {}
    while True:
        resp = call("GET", "queue", {
            "page": page,
            "pageSize": 100,
            APP["unknown_items_param"]: "false",
        })
        for record in resp["records"]:
            items.setdefault(record["id"], record)
        if page * resp["pageSize"] >= resp["totalRecords"]:
            return list(items.values())
        page += 1


def importable_files(item, claimed):
    """Sort one queue item's files into those safe to import and the rest.

    claimed holds the episode IDs (Sonarr) or movie IDs (Radarr) already being
    imported this run, and gets those of every file returned here added to it.

    Returns the files as ManualImportFile, a Counter of skipped files per
    SKIP_REASONS key, and not_upgrade: if there is at least one file and each
    is rejected only as not an upgrade or already imported, a "path: reasons"
    line per file, otherwise an empty list.
    """
    sonarr = APP_NAME == "sonarr"
    media_id = item[APP["media_id"]]
    grabbed = set(item.get("episodeIds") or [])
    # No seriesId/movieId: with one, ManualImportService.ProcessFolder forces
    # it onto every file of a folder download. Without it, the app parses the
    # folder name and only falls back to the grabbed series or movie when that
    # finds nothing, so a release that parses to another title is caught by
    # the title check below.
    candidates = call("GET", "manualimport", {
        APP["download_id_param"]: item["downloadId"],
        "filterExistingFiles": "true",
    })

    files = []
    skipped = collections.Counter()
    rejected_as = []
    not_upgrade_only = bool(candidates)
    for c in candidates:
        name = c.get("relativePath") or c.get("path")
        episode_ids = [e["id"] for e in c.get("episodes") or []]
        claims = set(episode_ids) if sonarr else {media_id}
        reasons = [str(r.get(APP["rejection_field"])) for r in c.get("rejections") or []]
        not_upgrade_only &= bool(reasons) and all(is_old_news(r) for r in reasons)
        rejected_as.append(f"{c.get('path')}: {'; '.join(reasons)}")
        reason = "rejected"
        if not reasons:
            if (c.get(APP["media"]) or {}).get("id") != media_id:
                reason = "other_title"
                reasons.append(f"not matched to the grabbed {APP['media']}")
            elif sonarr and not episode_ids:
                reason = "no_episodes"
                reasons.append("no episodes identified")
            elif sonarr and not claims <= grabbed:
                reason = "not_in_grab"
                reasons.append(f"episodes {episode_ids} not in grab {sorted(grabbed)}")
            elif not c.get("quality") or not c.get("languages"):
                reason = "no_quality"
                reasons.append("no quality or language")
            elif claimed & claims:
                reason = "already_claimed"
                # ManualImport imports each file without an upgrade check, so
                # a second file for the same episode or movie would replace
                # the first whatever its quality. While its download stays
                # blocked, the next run sees this file again, with the app's
                # upgrade rejection if it isn't better.
                reasons.append(
                    f"{'episodes' if sonarr else 'movie'} {sorted(claimed & claims)} "
                    "already being imported from another file")
        if reasons:
            skipped[reason] += 1
            print(f"  skip {name}: {'; '.join(reasons)}")
            continue

        claimed.update(claims)
        target = f"episodes {episode_ids}" if sonarr else f"movie {media_id}"
        print(f"  import {name} -> {target}")
        file = {
            "path": c["path"],
            "folderName": c.get("folderName"),
            APP["media_id"]: media_id,
            "quality": c["quality"],
            "languages": c["languages"],
            "releaseGroup": c.get("releaseGroup"),
            "indexerFlags": c.get("indexerFlags", 0),
            "downloadId": item["downloadId"],
        }
        if sonarr:
            file["episodeIds"] = episode_ids
            file["releaseType"] = c.get("releaseType", "unknown")
        files.append(file)
    return files, skipped, rejected_as if not_upgrade_only else []


def busy_import():
    """The ManualImport command that is queued or running, if any."""
    for c in call("GET", "command"):
        if c.get("name") == "ManualImport" and c.get("status") in ("queued", "started"):
            return c
    return None


def import_blocked(items, values):
    """Import the ID-matched downloads among items and record what was seen."""
    blocked = [i for i in items if blocked_by_id_match(i)]
    claimed = set()
    skipped = collections.Counter()
    for item in blocked:
        print(f"{item['title']} ({APP['media']} {item[APP['media_id']]}, {item['downloadId']}):")
        files, item_skipped, not_upgrade = importable_files(item, claimed)
        # The app never gets to its own upgrade check on these, so their
        # status messages can't make them leftovers.
        if not_upgrade and ignore_unless_interactive(item, values, not_upgrade):
            continue
        skipped += item_skipped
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
        values[series_key(IMPORTED)] += len(files)
        print(f"  queued ManualImport command {cmd['id']}")

    values[series_key(BLOCKED)] = len(blocked)
    values.update({series_key(SKIPPED, reason=r): skipped[r] for r in SKIP_REASONS})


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
        if name == SKIPPED:
            series = [series_key(name, reason=r) for r in SKIP_REASONS]
        else:
            series = [series_key(name)]
        lines += [f"{s} {float(values.get(s, 0))!r}" for s in series]
    # node_exporter only reads *.prom, so it never sees the half-written file.
    tmp = os.path.join(os.path.dirname(path), f".{os.path.basename(path)}.tmp")
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main():
    path = os.path.join(METRICS_DIR, METRICS_FILE) if METRICS_DIR else None
    previous = read_metrics(path) if path else {}
    values = {series_key(n): previous.get(series_key(n), 0) for n in (IMPORTED, IGNORED)}

    if DELAY_PROFILE:
        enforce_delay_profile(DELAY_PROFILE)

    # Copying a 2160p episode off the seedbox takes ~10 minutes, and the queue
    # item stays importBlocked until the import finishes, so don't queue a
    # second import of the same files meanwhile. Asked before reading the
    # queue, so that an import finishing in between isn't repeated.
    busy = busy_import()
    items = queue_items()
    if busy:
        print(f"ManualImport already {busy['status']} (id {busy['id']}), not importing this run")
        # Keep the counts of the last run that looked.
        values.update({s: v for s, v in previous.items() if s.startswith((BLOCKED, SKIPPED))})
    else:
        import_blocked(items, values)

    for item in filter(is_leftover, items):
        print(f"{item['title']} ({item['downloadId']}): not an upgrade")
        ignore_unless_interactive(item, values, status_messages(item))

    values[series_key(LAST_RUN)] = time.time()
    if path:
        write_metrics(path, values)
    return 0


if __name__ == "__main__":
    sys.exit(main())
