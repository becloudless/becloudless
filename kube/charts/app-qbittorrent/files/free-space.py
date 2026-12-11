#!/usr/bin/env python3
# Run by the container `free-space` of the pod, see the header of the values of the chart app-qbittorrent.
# When the free space of the save path is under `MIN_FREE_GB`, removes the oldest finished torrents with their files until it is over it again.
# A torrent that uploads is left (a peer would lose the file): a later check removes it once its upload has stopped.
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "http://127.0.0.1:8080/api/v2"  # the pod is let in without a login (`AuthSubnetWhitelist`)
MIN_FREE_BYTES = int(float(os.environ.get("MIN_FREE_GB", "50")) * 1024**3)
MIN_AGE_SECONDS = int(float(os.environ.get("MIN_AGE_HOURS", "2")) * 3600)  # time for radarr and sonarr to import a torrent
CHECK_INTERVAL_SECONDS = int(os.environ.get("CHECK_INTERVAL_SECONDS", "120"))
DELETE_SETTLE_SECONDS = 10  # the files are removed after the API answers
HASHING_SUFFIX = "-hashing"  # the category of a torrent that fim is renaming the files of, see fim-finished.py


def log(message):
    print(f"free-space: {message}", flush=True)


def api(path, params=None, post=False):
    query = urllib.parse.urlencode(params or {})
    request = urllib.request.Request(f"{API}/{path}" if post else f"{API}/{path}?{query}", data=query.encode() if post else None)
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def free_bytes():
    return json.loads(api("sync/maindata"))["server_state"]["free_space_on_disk"]


def is_uploading(torrent):
    return torrent["upspeed"] > 0


def removable_torrents_oldest_first():
    now = time.time()
    finished_torrents = json.loads(api("torrents/info", {"filter": "completed"}))
    removable_torrents = [
        torrent for torrent in finished_torrents
        if torrent["completion_on"] > 0
        and now - torrent["completion_on"] >= MIN_AGE_SECONDS
        and not torrent["category"].endswith(HASHING_SUFFIX)
        and not is_uploading(torrent)
    ]
    return sorted(removable_torrents, key=lambda torrent: torrent["completion_on"])


def free_space_once():
    free = free_bytes()
    if free >= MIN_FREE_BYTES:
        return
    log(f"{free / 1024**3:.1f} GB free, under {MIN_FREE_BYTES / 1024**3:.1f} GB")
    for torrent in removable_torrents_oldest_first():
        current = json.loads(api("torrents/info", {"hashes": torrent["hash"]}))
        if not current or is_uploading(current[0]):  # it may have started to upload since the list
            continue
        api("torrents/delete", {"hashes": torrent["hash"], "deleteFiles": "true"}, post=True)
        log(f"removed {torrent['name']} ({torrent['size'] / 1024**3:.1f} GB, finished {time.strftime('%Y-%m-%d %H:%M', time.localtime(torrent['completion_on']))})")
        time.sleep(DELETE_SETTLE_SECONDS)
        if free_bytes() >= MIN_FREE_BYTES:
            return
    log("nothing more to remove")


if __name__ == "__main__":
    while True:
        try:
            free_space_once()
        except (urllib.error.URLError, OSError, KeyError, ValueError) as error:  # qBittorrent is not up yet, or restarts
            log(f"failed: {error!r}")
        time.sleep(CHECK_INTERVAL_SECONDS)
