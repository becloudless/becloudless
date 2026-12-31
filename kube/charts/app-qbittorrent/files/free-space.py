#!/usr/bin/env python3
# Run by the container `free-space` of the pod, see the header of the values of the chart app-qbittorrent.
# When the free space of the save path is under `MIN_FREE_GB`, removes the oldest finished torrents with their files until it is over it again.
# Only the torrents that the app of their category (`APPS`) has imported are removed: the app has an import in its history for the torrent
# (`downloadId` is the hash) and the torrent is not in its queue anymore (a season pack imported in part stays there). The other ones are kept:
# the ones of another category, the ones that are not imported yet or never will be (to remove by hand), and all of them when the app does not answer.
# A torrent that uploads is left (a peer would lose the file): a later check removes it once its upload has stopped.
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

API = "http://127.0.0.1:8080/api/v2"  # the pod is let in without a login (`AuthSubnetWhitelist`)
MIN_FREE_BYTES = int(float(os.environ.get("MIN_FREE_GB", "50")) * 1024**3)
CHECK_INTERVAL_SECONDS = int(os.environ.get("CHECK_INTERVAL_SECONDS", "120"))
DELETE_SETTLE_SECONDS = 10  # the files are removed after the API answers
# the history event of a download that is imported, and the parameter of the queue that lists the downloads of no movie, series or artist
APP_KINDS = {
    "radarr": {"api": "api/v3", "imported_event": 3, "unknown_items": "includeUnknownMovieItems"},  # DownloadFolderImported
    "sonarr": {"api": "api/v3", "imported_event": 3, "unknown_items": "includeUnknownSeriesItems"},  # DownloadFolderImported
    "lidarr": {"api": "api/v1", "imported_event": 8, "unknown_items": "includeUnknownArtistItems"},  # DownloadImported
}


def log(message):
    print(f"free-space: {message}", flush=True)


def read_apps():
    """`APPS` is `<category>=<url>` separated by spaces, the category is the name of the app; its API key is in `<CATEGORY>_API_KEY`."""
    apps = {}
    for entry in os.environ.get("APPS", "").split():
        category, url = entry.split("=", 1)
        apps[category] = {**APP_KINDS[category], "url": url.rstrip("/"), "key": os.environ[f"{category.upper()}_API_KEY"]}
    return apps


def api(path, params=None, post=False):
    query = urllib.parse.urlencode(params or {})
    request = urllib.request.Request(f"{API}/{path}" if post else f"{API}/{path}?{query}", data=query.encode() if post else None)
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def app_api(app, path, params):
    request = urllib.request.Request(f"{app['url']}/{app['api']}/{path}?{urllib.parse.urlencode(params)}", headers={"X-Api-Key": app["key"]})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.loads(response.read())


def queued_download_ids(app):
    """The downloads that the app still tracks (not imported yet, or in part), upper case as the app keeps them."""
    queue = app_api(app, "queue", {"pageSize": 10000, app["unknown_items"]: "true"})
    return {record["downloadId"].upper() for record in queue["records"] if record.get("downloadId")}


def is_imported(app, torrent, queued):
    download_id = torrent["hash"].upper()
    if download_id in queued:
        return False
    history = app_api(app, "history", {"downloadId": download_id, "eventType": app["imported_event"], "pageSize": 1})
    return history["totalRecords"] > 0


def free_bytes():
    return json.loads(api("sync/maindata"))["server_state"]["free_space_on_disk"]


def is_uploading(torrent):
    return torrent["upspeed"] > 0


def removable_torrents_oldest_first(apps):
    finished_torrents = [
        torrent for torrent in json.loads(api("torrents/info", {"filter": "completed"}))
        if torrent["completion_on"] > 0 and torrent["category"] in apps and not is_uploading(torrent)
    ]
    queued = {}
    failed = set()
    removable_torrents = []
    for torrent in sorted(finished_torrents, key=lambda torrent: torrent["completion_on"]):
        category = torrent["category"]
        if category in failed:
            continue
        try:
            if category not in queued:
                queued[category] = queued_download_ids(apps[category])
            if is_imported(apps[category], torrent, queued[category]):
                removable_torrents.append(torrent)
        except (urllib.error.URLError, OSError, KeyError, ValueError) as error:  # the app is down: none of its torrents is removed
            log(f"{category} failed: {error!r}")
            failed.add(category)
    return removable_torrents


def free_space_once(apps):
    free = free_bytes()
    if free >= MIN_FREE_BYTES:
        return
    log(f"{free / 1024**3:.1f} GB free, under {MIN_FREE_BYTES / 1024**3:.1f} GB")
    for torrent in removable_torrents_oldest_first(apps):
        current = json.loads(api("torrents/info", {"hashes": torrent["hash"]}))
        if not current or is_uploading(current[0]) or current[0]["category"] != torrent["category"]:  # it may have changed since the list
            continue
        api("torrents/delete", {"hashes": torrent["hash"], "deleteFiles": "true"}, post=True)
        log(f"removed {torrent['name']} ({torrent['size'] / 1024**3:.1f} GB, finished {time.strftime('%Y-%m-%d %H:%M', time.localtime(torrent['completion_on']))}, imported by {torrent['category']})")
        time.sleep(DELETE_SETTLE_SECONDS)
        if free_bytes() >= MIN_FREE_BYTES:
            return
    log("nothing more to remove")


if __name__ == "__main__":
    apps = read_apps()
    while True:
        try:
            free_space_once(apps)
        except (urllib.error.URLError, OSError, KeyError, ValueError) as error:  # qBittorrent is not up yet, or restarts
            log(f"failed: {error!r}")
        time.sleep(CHECK_INTERVAL_SECONDS)
