#!/bin/bash
# Sets the media profiles of Pinchflat from the files `/profiles/*.json`, once it answers: a profile is created when no profile has its `name`,
# and updated when a setting of the file differs. The files only have the settings they manage, the others keep their value (the defaults of
# Pinchflat for a new profile). A change made in the UI to a managed setting is reverted.
set -u

api=http://127.0.0.1:$PORT/api/media_profiles

call() { # method path [body]
  curl -sS --fail-with-body -m 30 -u "$BASIC_AUTH_USERNAME:$BASIC_AUTH_PASSWORD" -X "$1" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

sync_profile() {
  local file=$1 wanted name existing body
  wanted=$(jq -c . "$file") || return 1
  name=$(jq -r '.name' <<< "$wanted")
  existing=$(call GET "" | jq -c --arg n "$name" '[.data[] | select(.name == $n)][0] // empty') || return 1
  body=$(jq -nc --argjson p "$wanted" '{media_profile: $p}')
  if [ -z "$existing" ]; then
    call POST "" "$body" > /dev/null && echo "profile $name is created"
  elif jq -e --argjson w "$wanted" '. as $e | $w | to_entries | all(.[]; $e[.key] == .value)' <<< "$existing" > /dev/null; then
    echo "profile $name is set"
  else
    call PUT "/$(jq -r '.id' <<< "$existing")" "$body" > /dev/null && echo "profile $name is updated"
  fi
}

while true; do
  failed=0
  for file in /profiles/*.json; do
    sync_profile "$file" || { echo "profile $file: not set"; failed=1; }
  done
  if [ $failed = 1 ]; then sleep 30; else sleep 600; fi
done
