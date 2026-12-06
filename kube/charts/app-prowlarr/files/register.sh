#!/bin/bash
set -u

api=http://127.0.0.1:9696/api/v1
key=$PROWLARR_API_KEY

call() { # method path [body]
  curl -fsS -m 30 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

register() { # implementation url
  local impl=$1 url=$2 var="${1^^}_API_KEY" existing body
  local apikey=${!var}
  existing=$(call GET /applications | jq -c --arg n "$impl" '[.[] | select(.implementation == $n)][0] // empty') || return 1
  if [ -n "$existing" ]; then
    body=$existing
  else
    body=$(call GET /applications/schema | jq -c --arg n "$impl" '[.[] | select(.implementation == $n)][0] | .name = $n | .syncLevel = "fullSync" | .tags = []') || return 1
  fi
  body=$(jq -c --arg p "$PROWLARR_URL" --arg u "$url" --arg k "$apikey" '.fields |= map(
    if .name == "prowlarrUrl" then .value = $p elif .name == "baseUrl" then .value = $u elif .name == "apiKey" then .value = $k else . end)' <<< "$body")
  if [ -n "$existing" ]; then
    # only changed when the address or the API key is not the expected one
    if [ "$(jq -c '.fields' <<< "$existing")" = "$(jq -c '.fields' <<< "$body")" ]; then
      echo "$impl is registered"
      return 0
    fi
    call PUT "/applications/$(jq -r '.id' <<< "$existing")" "$body" > /dev/null && echo "$impl is updated"
  else
    call POST /applications "$body" > /dev/null && echo "$impl is registered"
  fi
}

while true; do
  failed=0
  for app in $APPS; do
    register "${app%%=*}" "${app#*=}" || { echo "$app: not registered"; failed=1; }
  done
  if [ $failed = 1 ]; then sleep 30; else sleep 600; fi
done
