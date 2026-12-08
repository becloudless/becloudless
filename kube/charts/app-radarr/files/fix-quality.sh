#!/bin/bash
# Gives a quality to the files of the library that have the quality `Unknown`, from their name (the parse of Radarr, as for a download).
# Radarr takes any release for an upgrade of such a file, whatever its quality, and downloads it again.
# Run it in the container `connect` (the API is the one of the pod):
#   kubectl -n radarr exec deploy/radarr -c connect -- bash /scripts/fix-quality.sh
# DRY_RUN=1 only lists what would be done. The files whose name gives no quality are listed and left as they are.
set -u

api=http://127.0.0.1:${PORT:-7878}/api/v3
key=$API_KEY

call() { # method path [body]
  curl -fsS -m 120 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

fixed=0 left=0
while read -r entry; do
  [ -n "$entry" ] || continue
  name=$(jq -r .name <<< "$entry")
  file=$(jq -r .id <<< "$entry")
  quality=$(call GET "/parse?title=$(jq -rn --arg n "$name" '$n|@uri')" | jq -c '.parsedMovieInfo.quality // empty')
  if [ -z "$quality" ] || [ "$(jq -r .quality.id <<< "$quality")" = 0 ]; then
    echo "no quality: $name"
    left=$((left + 1))
    continue
  fi
  echo "$(jq -r .quality.name <<< "$quality"): $name"
  [ "${DRY_RUN:-}" = 1 ] && continue
  body=$(call GET "/moviefile/$file" | jq -c --argjson q "$quality" '.quality = $q') || continue
  call PUT "/moviefile/$file" "$body" > /dev/null || { echo "not updated: $name"; continue; }
  fixed=$((fixed + 1))
done < <(call GET /movie | jq -c '.[] | select(.hasFile and .movieFile.quality.quality.id == 0) | {id: .movieFile.id, name: .movieFile.relativePath}')
echo "$fixed files updated, $left without quality"
