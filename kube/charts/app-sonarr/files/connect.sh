#!/bin/bash
# Connects the app to the media of the cluster, once it answers: its root folders are $ROOT_FOLDERS (space separated, the first one is the default
# one: the folders of the library it manages, in the export of the library) and its download client is qBittorrent ($QBITTORRENT_URL, the
# category $CATEGORY, its downloads are in another export, a copy of the server imports them). Its naming ($NAMING, a JSON merged in the naming
# config) is `{Original Filename}`: an imported file keeps the name it has in the downloads, with the checksum that the hook of
# qBittorrent put in it (with the renaming off the app names it after the release, without the checksum).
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

next_media_info=$SECONDS
while true; do
  failed=0
  root_folders || { echo "root folders: not all set"; failed=1; }
  download_client || { echo "download client: not set"; failed=1; }
  naming || { echo "naming: not set"; failed=1; }
  # the languages and the qualities of the files every hour (see `fix-media-info.sh`)
  if [ $failed = 0 ] && [ $SECONDS -ge $next_media_info ]; then
    bash /scripts/fix-media-info.sh || echo "media info: failed"
    next_media_info=$((SECONDS + 3600))
  fi
  if [ $failed = 1 ]; then sleep 30; else sleep 600; fi
done
