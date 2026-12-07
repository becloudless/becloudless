#!/bin/bash
# Imports in bulk the movies of a folder (default `/data/downloads`) that Radarr does not know yet: for each file the movie is found
# from its name (TMDB, as the search of the UI does), added to the library in the root folder given as argument (quality
# profile: $QUALITY_PROFILE_ID or the first one, monitored, no search), then the file is imported (moved, or copied with MODE=copy)
# with the naming of the app. The files that match no movie are listed and left where they are.
# Run it in the container `connect` (the paths are the ones seen by Radarr):
#   kubectl -n radarr exec deploy/radarr -c connect -- bash /scripts/import.sh <root folder> [folder]
# DRY_RUN=1 only lists what would be done.
set -u

api=http://127.0.0.1:${PORT:-7878}/api/v3
key=$API_KEY
root=${1:-}
folder=${2:-/data/downloads}
mode=${MODE:-move}

call() { # method path [body]
  curl -fsS -m 120 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

list() {
  call GET "/manualimport?folder=$(jq -rn --arg f "$folder" '$f|@uri')&filterExistingFiles=true"
}

roots=$(call GET /rootfolder | jq -r '.[].path') || exit 1
if ! grep -qxF -- "${root%/}" <<< "$roots"; then
  echo "usage: import.sh <root folder> [folder]" >&2
  echo "the root folders:" >&2
  sed 's/^/  /' <<< "$roots" >&2
  exit 2
fi
root=${root%/}
profile=${QUALITY_PROFILE_ID:-$(call GET /qualityprofile | jq -r '.[0].id')}
echo "folder $folder, library $root, quality profile $profile, mode $mode"

# A move needs to write in the folder of the file: if it can not, Radarr copies the whole file, fails to delete the source, and deletes
# the copy (hours of copy for nothing). The NFS server maps every request to the user `media`: a folder not owned by it (made by root)
# is not writable. The test is a real write, the mode bits seen by the client say nothing.
if [ "$mode" = move ]; then
  failed=0
  while read -r dir; do
    if ! { touch "$dir/.import-test" && rm "$dir/.import-test"; } 2> /dev/null; then
      echo "not writable (a move would fail): $dir ($(stat -c '%U:%G %a' "$dir" 2>&1))" >&2
      failed=1
    fi
  done < <(list | jq -r '.[].path | rtrimstr("/") | sub("/[^/]*$"; "")' | sort -u)
  if [ $failed = 1 ]; then
    echo "make them owned by the user media, or MODE=copy (the sources stay)" >&2
    exit 1
  fi
fi

# 1. the movies of the files that match none of the library
list | jq -c '.[] | select(.movie == null) | .path' | while read -r file; do
  file=$(jq -r . <<< "$file")
  name=$(basename "$file")
  info=$(call GET "/parse?title=$(jq -rn --arg n "$name" '$n|@uri')") || continue
  title=$(jq -r '.parsedMovieInfo.movieTitle // empty' <<< "$info")
  year=$(jq -r '.parsedMovieInfo.year // empty' <<< "$info")
  tmdb=$(jq -r '.parsedMovieInfo.tmdbId // empty' <<< "$info")
  if [ -n "$tmdb" ] && [ "$tmdb" != 0 ]; then term="tmdb:$tmdb"; else term="$title${year:+ $year}"; fi
  if [ -z "$title" ] && [ -z "$tmdb" ]; then echo "no title: $name"; continue; fi
  found=$(call GET "/movie/lookup?term=$(jq -rn --arg t "$term" '$t|@uri')" | jq -c --arg y "$year" '
    (if $y == "" then . else map(select(.year == ($y|tonumber))) end)[0] // empty')
  if [ -z "$found" ]; then echo "no movie for \"$term\": $name"; continue; fi
  id=$(jq -r '.tmdbId' <<< "$found")
  if call GET "/movie?tmdbId=$id" | jq -e 'length > 0' > /dev/null; then continue; fi
  echo "add $(jq -r '"\(.title) (\(.year)) tmdb \(.tmdbId)"' <<< "$found") <- $name"
  [ "${DRY_RUN:-}" = 1 ] && continue
  call POST /movie "$(jq -c --argjson p "$profile" --arg r "$root" '.qualityProfileId = $p | .rootFolderPath = $r | .monitored = true | .addOptions = {searchForMovie: false}' <<< "$found")" > /dev/null || echo "not added: $name"
done

# 2. the import of the files whose movie is known now
[ "${DRY_RUN:-}" = 1 ] && exit 0
files=$(list | jq -c '[.[] | select(.movie != null and (.rejections | length == 0)) | {path, movieId: .movie.id, quality, languages, releaseGroup, indexerFlags}]')
echo "$(jq length <<< "$files") files to import"
if [ "$(jq length <<< "$files")" != 0 ]; then
  id=$(call POST /command "$(jq -nc --arg m "$mode" --argjson f "$files" '{name: "ManualImport", importMode: $m, files: $f}')" | jq -r .id)
  until [[ "$(call GET "/command/$id" | jq -r .status)" =~ ^(completed|failed|aborted|cancelled|orphaned)$ ]]; do sleep 5; done
  echo "command $id: $(call GET "/command/$id" | jq -r '"\(.status) \(.result)"')"
fi
list | jq -r '.[] | "left: \(.path) (\(if .movie then (.rejections | map(.reason) | join(", ")) else "no movie" end))"'
