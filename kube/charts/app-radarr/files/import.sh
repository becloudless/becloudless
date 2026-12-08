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

# 1. the movies of the files that match none of the library: found by TMDB (added when not in the library yet), and remembered for the
# import: the title of the file is often not the one of the library (`Stalingrad.2001...` is `Stalingrad, la plus grande bataille...`),
# Radarr does not match such a file by itself. The mapping is kept in a variable (no temp file: the image of the container has a $TMPDIR
# that does not exist), the loop is not in a subshell for that.
# The files whose listing has the quality `Unknown` are in the loop too, with their movie: the import would keep it, and Radarr would
# grab any release as an upgrade of it, whatever its quality. Their quality and languages are the ones parsed from the name of the file.
ids='{}'
while read -r entry; do
  file=$(jq -r .path <<< "$entry")
  known=$(jq -r '.movieId // empty' <<< "$entry")
  name=$(basename "$file")
  info=$(call GET "/parse?title=$(jq -rn --arg n "$name" '$n|@uri')") || continue
  parsed=$(jq -c '{quality: .parsedMovieInfo.quality, languages: .parsedMovieInfo.languages}' <<< "$info")
  if [ -n "$known" ]; then
    ids=$(jq -c --arg p "$file" --argjson i "$known" --argjson q "$parsed" '.[$p] = $q + {id: $i}' <<< "$ids")
    continue
  fi
  title=$(jq -r '.parsedMovieInfo.movieTitle // empty' <<< "$info")
  year=$(jq -r '.parsedMovieInfo.year // empty' <<< "$info")
  tmdb=$(jq -r '.parsedMovieInfo.tmdbId // empty' <<< "$info")
  if [ -n "$tmdb" ] && [ "$tmdb" != 0 ]; then term="tmdb:$tmdb"; else term="$title${year:+ $year}"; fi
  if [ -z "$title" ] && [ -z "$tmdb" ]; then echo "no title: $name"; continue; fi
  found=$(call GET "/movie/lookup?term=$(jq -rn --arg t "$term" '$t|@uri')" | jq -c --arg y "$year" '
    (if $y == "" then . else map(select(.year == ($y|tonumber))) end)[0] // empty')
  if [ -z "$found" ]; then echo "no movie for \"$term\": $name"; continue; fi
  id=$(jq -r '.tmdbId' <<< "$found")
  movie=$(call GET "/movie?tmdbId=$id" | jq -c '.[0] // empty')
  if [ -z "$movie" ]; then
    echo "add $(jq -r '"\(.title) (\(.year)) tmdb \(.tmdbId)"' <<< "$found") <- $name"
    [ "${DRY_RUN:-}" = 1 ] && continue
    movie=$(call POST /movie "$(jq -c --argjson p "$profile" --arg r "$root" '.qualityProfileId = $p | .rootFolderPath = $r | .monitored = true | .addOptions = {searchForMovie: false}' <<< "$found")") || { echo "not added: $name"; continue; }
  else
    echo "$(jq -r '"\(.title) (\(.year))"' <<< "$movie") <- $name"
  fi
  ids=$(jq -c --arg p "$file" --argjson i "$(jq -c .id <<< "$movie")" --argjson q "$parsed" '.[$p] = $q + {id: $i}' <<< "$ids")
done < <(list | jq -c '.[] | select(.movie == null or .quality.quality.id == 0) | {path, movieId: .movie.id}')

# 2. the import of the files whose movie is known: by Radarr, or found above
[ "${DRY_RUN:-}" = 1 ] && exit 0
files=$(list | jq -c --argjson ids "$ids" '[.[] | ($ids[.path] // {}) as $m | (.movie.id // $m.id) as $id | select($id != null and (.movie == null or (.rejections | length == 0))) | {path, movieId: $id, quality: (if .quality.quality.id == 0 then ($m.quality // .quality) else .quality end), languages: (if (.languages | length) == 0 or .quality.quality.id == 0 then ($m.languages // .languages) else .languages end), releaseGroup, indexerFlags}]')
echo "$(jq length <<< "$files") files to import"
if [ "$(jq length <<< "$files")" != 0 ]; then
  id=$(call POST /command "$(jq -nc --arg m "$mode" --argjson f "$files" '{name: "ManualImport", importMode: $m, files: $f}')" | jq -r .id)
  until [[ "$(call GET "/command/$id" | jq -r .status)" =~ ^(completed|failed|aborted|cancelled|orphaned)$ ]]; do sleep 5; done
  echo "command $id: $(call GET "/command/$id" | jq -r '"\(.status) \(.result)"')"
fi
list | jq -r '.[] | "left: \(.path) (\(if .movie then (.rejections | map(.reason) | join(", ")) else "no movie" end))"'
