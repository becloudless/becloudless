#!/usr/bin/env python3
# Run by the container `free-space` of the pod, see the header of the values of the chart app-qbittorrent.
# When the free space of the save path is under `MIN_FREE_GB`, removes the oldest finished torrents with their files until it is over it again.
# A torrent that uploads is left (a peer would lose the file): a later check removes it once its upload has stopped.
# The apps see a torrent only once fim has released it (`-hashing`, see fim-finished.py), which can be hours after it finished: its age is
# counted from the first check that sees it finished and out of the hold category, not from `completion_on`. They are kept in memory: after a
# restart every torrent is given `MIN_AGE_HOURS` again (one released just before it could be removed under an import otherwise).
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


def releasable_torrents(released_at):
    """The finished torrents out of the hold category; records in `released_at` (by hash) when each one was first seen there."""
    now = time.time()
    finished_torrents = [
        torrent for torrent in json.loads(api("torrents/info", {"filter": "completed"}))
        if torrent["completion_on"] > 0 and not torrent["category"].endswith(HASHING_SUFFIX)
    ]
    hashes = {torrent["hash"] for torrent in finished_torrents}
    for torrent_id in set(released_at) - hashes:  # removed, or held again
        del released_at[torrent_id]
    for torrent_id in hashes:
        released_at.setdefault(torrent_id, now)
    return finished_torrents


def removable_torrents_oldest_first(finished_torrents, released_at):
    now = time.time()
    removable_torrents = [
        torrent for torrent in finished_torrents
        if now - released_at[torrent["hash"]] >= MIN_AGE_SECONDS and not is_uploading(torrent)
    ]
    return sorted(removable_torrents, key=lambda torrent: torrent["completion_on"])


def free_space_once(released_at):
    finished_torrents = releasable_torrents(released_at)  # at each check, to see a torrent as soon as it is released
    free = free_bytes()
    if free >= MIN_FREE_BYTES:
        return
    log(f"{free / 1024**3:.1f} GB free, under {MIN_FREE_BYTES / 1024**3:.1f} GB")
    for torrent in removable_torrents_oldest_first(finished_torrents, released_at):
        current = json.loads(api("torrents/info", {"hashes": torrent["hash"]}))
        if not current or is_uploading(current[0]) or current[0]["category"].endswith(HASHING_SUFFIX):  # it may have changed since the list
            continue
        api("torrents/delete", {"hashes": torrent["hash"], "deleteFiles": "true"}, post=True)
        log(f"removed {torrent['name']} ({torrent['size'] / 1024**3:.1f} GB, finished {time.strftime('%Y-%m-%d %H:%M', time.localtime(torrent['completion_on']))})")
        time.sleep(DELETE_SETTLE_SECONDS)
        if free_bytes() >= MIN_FREE_BYTES:
            return
    log("nothing more to remove")


if __name__ == "__main__":
    released_at = {}
    while True:
        try:
            free_space_once(released_at)
        except (urllib.error.URLError, OSError, KeyError, ValueError) as error:  # qBittorrent is not up yet, or restarts
            log(f"failed: {error!r}")
        time.sleep(CHECK_INTERVAL_SECONDS)
