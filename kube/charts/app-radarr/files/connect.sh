#!/bin/bash
# Connects the app to the media of the cluster, once it answers: its root folders are $ROOT_FOLDERS (space separated, the first one is the default
# one: the folders of the library it manages, in the export of the library) and its download client is qBittorrent ($QBITTORRENT_URL, the
# category $CATEGORY, its downloads are in another export, a copy of the server imports them). Its naming ($NAMING, a JSON merged in the naming
# config) is `{Original Filename}`: an imported file keeps the name it has in the downloads, with the checksum that the hook of
# qBittorrent put in it (with the renaming off the app names it after the release, without the checksum).
# It also imports the downloads that Radarr can not parse (see `unparsed`).
set -u

api=http://127.0.0.1:$PORT/api/v3
key=$API_KEY

call() { # method path [body]
  curl -fsS -m 30 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

root_folders() {
  local folder existing failed=0
  existing=$(call GET /rootfolder) || return 1
  for folder in $ROOT_FOLDERS; do
    if jq -e --arg p "$folder" 'any(.[]; .path == $p)' <<< "$existing" > /dev/null; then
      echo "root folder $folder exists"
    elif call POST /rootfolder "$(jq -nc --arg p "$folder" '{path: $p}')" > /dev/null; then
      echo "root folder $folder is added"
    else
      echo "root folder $folder: not added"
      failed=1
    fi
  done
  return $failed
}

download_client() {
  local host=${QBITTORRENT_URL#*//} existing body
  host=${host%%/*}
  existing=$(call GET /downloadclient | jq -c '[.[] | select(.implementation == "QBittorrent")][0] // empty') || return 1
  if [ -n "$existing" ]; then
    body=$existing
  else
    body=$(call GET /downloadclient/schema | jq -c '[.[] | select(.implementation == "QBittorrent")][0] | .name = "qBittorrent" | .enable = true | .removeCompletedDownloads = true | .removeFailedDownloads = true') || return 1
  fi
  # the pods of the cluster are let in without a login (the web UI is behind the forward auth of Authelia)
  body=$(jq -c --arg h "${host%%:*}" --arg p "${host##*:}" --arg c "$CATEGORY" --arg f "$CATEGORY_FIELD" '.fields |= map(
    if .name == "host" then .value = $h elif .name == "port" then .value = ($p | tonumber) elif .name == "useSsl" then .value = false
    elif .name == $f then .value = $c else . end)' <<< "$body")
  if [ -n "$existing" ]; then
    if [ "$(jq -c '.fields' <<< "$existing")" = "$(jq -c '.fields' <<< "$body")" ]; then
      echo "the download client is set"
      return 0
    fi
    call PUT "/downloadclient/$(jq -r '.id' <<< "$existing")?forceSave=true" "$body" > /dev/null && echo "the download client is updated"
  else
    call POST "/downloadclient?forceSave=true" "$body" > /dev/null && echo "the download client is added"
  fi
}

naming() {
  local existing wanted
  existing=$(call GET /config/naming) || return 1
  wanted=$(jq -c --argjson n "$NAMING" '. * $n' <<< "$existing")
  if [ "$wanted" = "$(jq -c . <<< "$existing")" ]; then
    echo "the naming is set"
    return 0
  fi
  call PUT "/config/naming/$(jq -r '.id' <<< "$existing")" "$wanted" > /dev/null && echo "the naming is updated"
}

# The release of a single file is often named without a year, a quality or a language (`BASIC INSTINCT_remux.mkv`): Radarr can not parse the
# name and blocks the import (`Unable to parse file`), although it grabbed the release for a movie and knows its quality and languages (the
# ones of the queue item). Those downloads are imported by a manual import of the files of the download, with the movie, the quality and the
# languages of the grab, and the id of the download (the item of the queue and the torrent are handled as for any import). The same for a
# release grabbed for a movie picked by its id (interactive search, a request), whose name gives another movie or none: Radarr 7 blocks it
# (`Found matching movie via grab history, but release was matched to movie by ID. Manual Import required.`, a French title for example).
# Not imported, a download is never removed by `free-space` of app-qbittorrent and fills the downloads. The mode `auto` is
# the one of the download client: a copy, the torrent keeps seeding. A download is tried once by start of the container (a failed import of a
# file of 70 GB is not tried again every minute).
tried=
unparsed() {
  local queue item dl movie files id title
  queue=$(call GET "/queue?pageSize=200") || return 1
  while read -r item; do
    dl=$(jq -r .downloadId <<< "$item")
    case " $tried " in *" $dl "*) continue ;; esac
    tried="$tried $dl"
    movie=$(jq -r .movieId <<< "$item")
    title=$(jq -r .title <<< "$item")
    files=$(call GET "/manualimport?downloadId=$dl&movieId=$movie&filterExistingFiles=false" | jq -c --argjson i "$item" --arg d "$dl" \
      '[.[] | {path, movieId: $i.movieId, quality: $i.quality, languages: $i.languages, releaseGroup, indexerFlags: (.indexerFlags // 0), downloadId: $d}]') || continue
    if [ "$(jq length <<< "$files")" = 0 ]; then echo "unparsed $title: no file"; continue; fi
    echo "unparsed $title: import of $(jq length <<< "$files") file(s) as the movie $movie, $(jq -r '.[0].quality.quality.name' <<< "$files")"
    id=$(call POST /command "$(jq -nc --argjson f "$files" '{name: "ManualImport", importMode: "auto", files: $f}')" | jq -r .id) || continue
    until [[ "$(call GET "/command/$id" | jq -r .status)" =~ ^(completed|failed|aborted|cancelled|orphaned)$ ]]; do sleep 5; done
    echo "unparsed $title: $(call GET "/command/$id" | jq -r '"\(.status) \(.result)"')"
  done < <(jq -c '.records[] | select(.movieId != null and .downloadId != null and any(.statusMessages[]?.messages[]?; . == "Unable to parse file" or endswith("matched to movie by ID. Manual Import required."))) | {title, movieId, downloadId, quality, languages}' <<< "$queue")
}

# the root folders, the download client and the naming are checked every 10 minutes (every 30 seconds until they are set), the queue every minute,
# the languages and the qualities of the files every hour (see `fix-media-info.sh`)
n=0
next_media_info=$SECONDS
while true; do
  failed=0
  if [ $n = 0 ]; then
    root_folders || { echo "root folders: not all set"; failed=1; }
    download_client || { echo "download client: not set"; failed=1; }
    naming || { echo "naming: not set"; failed=1; }
  fi
  [ $failed = 1 ] || unparsed || echo "unparsed: the queue is not read"
  if [ $failed = 0 ] && [ $SECONDS -ge $next_media_info ]; then
    bash /scripts/fix-media-info.sh || echo "media info: failed"
    next_media_info=$((SECONDS + 3600))
  fi
  if [ $failed = 1 ]; then n=0; sleep 30; else n=$(( (n + 1) % 10 )); sleep 60; fi
done
