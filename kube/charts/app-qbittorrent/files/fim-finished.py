#!/usr/bin/env python3
# Run by qBittorrent when a torrent finishes (`[AutoRun]` of its configuration), and with `--sweep` by the container `fim-sweep` for the
# finished torrents the hook missed (it failed, or the pod stopped while it ran), see the header of the values of the chart app-qbittorrent.
# Puts the checksum of the video files of the torrents of the categories of the apps in their names: `<name>-<sum>.<ext>`, the
# `filename` strategy of fim (https://github.com/becloudless/file-integrity-manager). The files are renamed by qBittorrent (WebUI API), not
# on the disk: the torrent goes on seeding them. The torrent is moved to the category `<category>-hashing` while it is done, the apps
# do not see it complete before.
import fcntl
import json
import os
import re
import subprocess
import sys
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
SWEEP_INTERVAL_SECONDS = int(os.environ.get("SWEEP_INTERVAL_SECONDS", "600"))
LOCK_PATH = "/fim/lock"


def log(message):
    # the program has no output, qBittorrent runs it detached: the log of the container is the stdout of the process 1
    try:
        with open("/proc/1/fd/1", "w") as out:
            out.write(f"fim: {message}\n")
    except OSError:
        print(f"fim: {message}", file=sys.stderr)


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


def main(torrent_id):
    torrents = json.loads(api("torrents/info", {"hashes": torrent_id}))
    if not torrents or torrents[0]["category"] not in CATEGORIES:
        return
    torrent = torrents[0]
    category = torrent["category"]
    if not files_to_sum(torrent_id):
        return

    # one torrent at a time, the files are read over the network
    with open(LOCK_PATH, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        todo = files_to_sum(torrent_id)  # the hook or the sweep may have done them while this one waited
        if not todo:
            return
        try:
            api("torrents/createCategory", {"category": category + HOLD, "savePath": ""}, post=True)
        except urllib.error.HTTPError as e:
            if e.code != 409:  # exists
                raise
        api("torrents/setCategory", {"hashes": torrent_id, "category": category + HOLD}, post=True)
        try:
            for name in todo:
                try:
                    root, ext = os.path.splitext(name)
                    new = f"{root}-{sum_of(os.path.join(torrent['save_path'], name))}{ext}"
                    api("torrents/renameFile", {"hash": torrent_id, "oldPath": name, "newPath": new}, post=True)
                    log(f"{torrent['name']}: {name} -> {new}")
                except (subprocess.CalledProcessError, IndexError, urllib.error.URLError) as e:
                    log(f"{torrent['name']}: {name}: not renamed: {e}")
        finally:
            # whatever happened the apps import the torrent
            api("torrents/setCategory", {"hashes": torrent_id, "category": category}, post=True)


def release_stuck_torrents():
    # no hook hashes while this holds the lock: a torrent still in a hold category was left there by one that was killed
    with open(LOCK_PATH, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        held_categories = [category + HOLD for category in CATEGORIES]
        for torrent in json.loads(api("torrents/info", {})):
            if torrent["category"] in held_categories:
                api("torrents/setCategory", {"hashes": torrent["hash"], "category": torrent["category"][: -len(HOLD)]}, post=True)
                log(f"{torrent['name']}: released from {torrent['category']}")


def sweep():
    release_stuck_torrents()
    for torrent in json.loads(api("torrents/info", {"filter": "completed"})):
        if torrent["category"] not in CATEGORIES:
            continue
        try:
            main(torrent["hash"])
        except Exception as e:  # the next torrent is still done
            log(f"{torrent['name']}: {e!r}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--sweep"]:
        while True:
            try:
                sweep()
            except Exception as e:  # qBittorrent is not up yet, or restarts
                log(f"sweep: {e!r}")
            time.sleep(SWEEP_INTERVAL_SECONDS)
    try:
        main(sys.argv[1])
    except Exception as e:  # nothing reads the status of the program
        log(f"{sys.argv[1:]}: {e!r}")
        sys.exit(1)
