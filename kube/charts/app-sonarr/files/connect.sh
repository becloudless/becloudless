#!/bin/bash
# Connects the app to the media of the cluster, once it answers: its root folder is $ROOT_FOLDER (the library, in the media shared with
# the download client, so the imports are hardlinks) and its download client is qBittorrent ($QBITTORRENT_URL, the category $CATEGORY).
set -u

api=http://127.0.0.1:$PORT/api/v3
key=$API_KEY

call() { # method path [body]
  curl -fsS -m 30 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

root_folder() {
  if call GET /rootfolder | jq -e --arg p "$ROOT_FOLDER" 'any(.[]; .path == $p)' > /dev/null; then
    echo "root folder $ROOT_FOLDER exists"
    return 0
  fi
  call POST /rootfolder "$(jq -nc --arg p "$ROOT_FOLDER" '{path: $p}')" > /dev/null && echo "root folder $ROOT_FOLDER is added"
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

while true; do
  failed=0
  root_folder || { echo "root folder: not set"; failed=1; }
  download_client || { echo "download client: not set"; failed=1; }
  if [ $failed = 1 ]; then sleep 30; else sleep 600; fi
done
