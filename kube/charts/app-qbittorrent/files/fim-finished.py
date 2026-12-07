#!/usr/bin/env python3
# Run by qBittorrent when a torrent finishes (`[AutoRun]` of its configuration), see the header of the values of the chart app-qbittorrent.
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


def main(torrent_id):
    torrents = json.loads(api("torrents/info", {"hashes": torrent_id}))
    if not torrents or torrents[0]["category"] not in CATEGORIES:
        return
    torrent = torrents[0]
    category = torrent["category"]
    files = [f["name"] for f in json.loads(api("torrents/files", {"hash": torrent_id}))]
    todo = [f for f in files if FILES.search(f) and not SUM.search(os.path.splitext(f)[0])]
    if not todo:
        return

    # one torrent at a time, the files are read over the network
    with open("/fim/lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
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


if __name__ == "__main__":
    try:
        main(sys.argv[1])
    except Exception as e:  # nothing reads the status of the program
        log(f"{sys.argv[1:]}: {e!r}")
        sys.exit(1)
