#!/usr/bin/env python3
# Run by the container `fim-sweep`, see the header of the values of the chart app-qbittorrent.
# Puts the checksum of the video files of the torrents of the categories of the apps in their names: `<name>-<sum>.<ext>`, the
# `filename` strategy of fim (https://github.com/becloudless/file-integrity-manager). The files are renamed by qBittorrent (WebUI API), not
# on the disk: the torrent goes on seeding them. The torrent is moved to the category `<category>-hashing` as soon as it is finished and
# until it is done, the apps do not see it complete before.
# qBittorrent must not run it (`[AutoRun]`): the thread that serves the web UI and the API would wait for a child that first flushes
# the open files of the NFS, both froze when a write to the NAS never completed.
import glob
import json
import math
import os
import queue
import re
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

API = "http://127.0.0.1:8080/api/v2"  # the pod is let in without a login (`AuthSubnetWhitelist`)
FIM = "/fim/fim"
HASH = "crc32-ieee"  # the default hash of fim
SUM = re.compile(r"-[0-9a-f]{8}$", re.I)  # the end of the name (without its extension) of a file that has its sum, `[0-9a-f]` as long as the hash
HOLD = "-hashing"
CATEGORIES = os.environ.get("CATEGORIES", "").split()
FILES = re.compile(os.environ.get("FILES", r"\.(mkv|mp4|m4v|avi|mov|wmv|mpg|mpeg|ts|m2ts|webm)$"), re.I)
SWEEP_INTERVAL_SECONDS = int(os.environ.get("SWEEP_INTERVAL_SECONDS", "5"))  # radarr and sonarr look at the finished torrents every minute
RETRY_SECONDS = 600  # for a torrent with a file that could not be summed


def log(message):
    print(f"fim: {message}", flush=True)


def api(path, params, post=False):
    query = urllib.parse.urlencode(params)
    request = urllib.request.Request(f"{API}/{path}" if post else f"{API}/{path}?{query}", data=query.encode() if post else None)
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def sum_of(path):
    result = subprocess.run([FIM, "sum", "-a", HASH, path], capture_output=True, text=True, check=True, env={**os.environ, "HOME": "/fim/home"})
    return result.stdout.split()[0]


def files_to_sum(torrent_id):
    files = [f["name"] for f in json.loads(api("torrents/files", {"hash": torrent_id}))]
    return [f for f in files if FILES.search(f) and not SUM.search(os.path.splitext(f)[0])]


def torrent_info(torrent_id):
    torrents = json.loads(api("torrents/info", {"hashes": torrent_id}))
    return torrents[0] if torrents else None


def base_category(category):
    return category[: -len(HOLD)] if category.endswith(HOLD) else category


def hold(torrent_id, category):
    try:
        api("torrents/createCategory", {"category": category + HOLD, "savePath": ""}, post=True)
    except urllib.error.HTTPError as e:
        if e.code != 409:  # exists
            raise
    api("torrents/setCategory", {"hashes": torrent_id, "category": category + HOLD}, post=True)


def restore_renamed(torrent):
    """A torrent whose files were renamed but that came back with their old names (qBittorrent restarted before it saved the rename) is
    `missingFiles` and is never complete again: gives its files the names they have on the disk (`<name>-<sum>.<ext>`, the only file of that
    size), libtorrent only changes the name of a file that does not exist, and has it rechecked. True when it is rechecked."""
    torrent_id, renamed = torrent["hash"], {}
    for f in json.loads(api("torrents/files", {"hash": torrent_id})):
        path = os.path.join(torrent["save_path"], f["name"])
        if os.path.exists(path) or not FILES.search(f["name"]) or SUM.search(os.path.splitext(f["name"])[0]):
            continue
        root, ext = os.path.splitext(path)
        summed = [p for p in glob.glob(glob.escape(root) + "-" + "[0-9a-fA-F]" * 8 + glob.escape(ext)) if os.path.getsize(p) == f["size"]]
        if len(summed) != 1:
            return False
        renamed[f["name"]] = os.path.join(os.path.dirname(f["name"]), os.path.basename(summed[0]))
    if not renamed:
        return False
    for name, new in renamed.items():
        api("torrents/renameFile", {"hash": torrent_id, "oldPath": name, "newPath": new}, post=True)
        log(f"{torrent['name']}: {name} -> {new}, found on the disk")
    api("torrents/recheck", {"hashes": torrent_id}, post=True)
    return True


def sum_torrent(torrent_id):
    """Sums the files of a torrent and releases it, False when a file is left without its sum."""
    torrent = torrent_info(torrent_id)
    if torrent is None:
        return True
    category = base_category(torrent["category"])
    done = True
    try:
        for name in files_to_sum(torrent_id):
            try:
                root, ext = os.path.splitext(name)
                new = f"{root}-{sum_of(os.path.join(torrent['save_path'], name))}{ext}"
                api("torrents/renameFile", {"hash": torrent_id, "oldPath": name, "newPath": new}, post=True)
                log(f"{torrent['name']}: {name} -> {new}")
            except (subprocess.CalledProcessError, IndexError, urllib.error.URLError) as e:
                log(f"{torrent['name']}: {name}: not renamed: {e}")
                done = False
    finally:
        # whatever happened the apps import the torrent
        if torrent["category"] != category:
            api("torrents/setCategory", {"hashes": torrent_id, "category": category}, post=True)
    return done


def hasher(todo, next_look):
    # one torrent at a time, the files are read over the network
    while True:
        torrent_id = todo.get()
        try:
            done = sum_torrent(torrent_id)
        except Exception as e:
            log(f"{torrent_id}: {e!r}")
            done = False
        if not done:
            next_look[torrent_id] = time.monotonic() + RETRY_SECONDS


def watch(todo, next_look):
    """Holds the finished torrents that have files to sum and queues them for the hasher, without waiting for it."""
    for torrent in json.loads(api("torrents/info", {"filter": "errored"})):  # `missingFiles` is in it
        if torrent["state"] == "missingFiles" and base_category(torrent["category"]) in CATEGORIES:
            try:
                restore_renamed(torrent)
            except Exception as e:  # the next torrent is still done
                log(f"{torrent['name']}: {e!r}")
    completed = json.loads(api("torrents/info", {"filter": "completed"}))
    for torrent_id in set(next_look) - {t["hash"] for t in completed}:  # removed, or checked again
        next_look.pop(torrent_id, None)
    for torrent in completed:
        torrent_id = torrent["hash"]
        category = base_category(torrent["category"])
        if category not in CATEGORIES or time.monotonic() < next_look.get(torrent_id, 0):
            continue
        try:
            if torrent["category"] == category:
                if not files_to_sum(torrent_id):
                    next_look[torrent_id] = math.inf
                    continue
                hold(torrent_id, category)
            # in a hold category: just held, or left there by a container that stopped
            if torrent["state"] != "moving":  # its files are not at `save_path` yet
                next_look[torrent_id] = math.inf
                todo.put(torrent_id)
        except Exception as e:  # the next torrent is still done
            log(f"{torrent['name']}: {e!r}")


def main():
    todo, next_look = queue.Queue(), {}  # next_look: when a torrent is looked at again, never once summed
    threading.Thread(target=hasher, args=(todo, next_look), daemon=True).start()
    while True:
        try:
            watch(todo, next_look)
        except Exception as e:  # qBittorrent is not up yet, or restarts
            log(f"{e!r}")
        time.sleep(SWEEP_INTERVAL_SECONDS)


if __name__ == "__main__":
    main()
