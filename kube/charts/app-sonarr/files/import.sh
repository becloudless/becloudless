#!/bin/bash
# Imports in bulk the series of a folder (default `/data/downloads`) that Sonarr does not know yet: each folder of it (or a file at its top) is a
# series, found on TheTVDB from its name (as the search of the UI does), added to the library in the root folder given as argument (quality profile:
# $QUALITY_PROFILE_ID or the first one, nothing monitored, no search), then its episodes are imported (moved, or copied with MODE=copy) with the
# naming of the app. What is not recognized is listed and left where it is.
# Run it in the container `connect` (the paths are the ones seen by Sonarr):
#   kubectl -n sonarr exec deploy/sonarr -c connect -- bash /scripts/import.sh <root folder> [folder]
# DRY_RUN=1 only lists what would be done, ONLY=<text> keeps the entries whose name has it, LIMIT=<n> stops after n entries.
# A file is never imported over an episode that has a file already (REPLACE=1 does, the old file is deleted), nor two files for the same episode of a
# run: the series of a folder is the one found from its NAME, never the one Sonarr guesses for the files of the folder.
set -u

api=http://127.0.0.1:${PORT:-8989}/api/v3
key=$API_KEY
root=${1:-}
folder=${2:-/data/downloads}
folder=${folder%/}
mode=${MODE:-move}

# The body is sent by stdin: the arguments of a command are limited to 128 KiB ("Argument list too long"), and a series has hundreds of episodes.
call() { # method path [body]
  curl -fsS -m 120 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data-binary @-} "$api$2" <<< "${3:-}"
}

uri() { jq -rn --arg s "$1" '$s|@uri'; }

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

# A move needs to write in the folder of the file: if it can not, Sonarr copies the whole file, fails to delete the source, and deletes the copy.
# The NFS server maps every request to the user `media`: a folder not owned by it is not writable. The test is a real write.
if [ "$mode" = move ] && [ "${DRY_RUN:-}" != 1 ]; then
  failed=0
  while read -r dir; do
    if ! { touch "$dir/.import-test" && rm "$dir/.import-test"; } 2> /dev/null; then
      echo "not writable (a move would fail): $dir ($(stat -c '%U:%G %a' "$dir" 2>&1))" >&2
      failed=1
    fi
  done < <(find "$folder" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.avi' -o -iname '*.m4v' -o -iname '*.ts' -o -iname '*.wmv' \) -printf '%h\n' | sort -u)
  if [ $failed = 1 ]; then
    echo "make them owned by the user media, or MODE=copy (the sources stay)" >&2
    exit 1
  fi
fi

# The words of a release name that end the title: a season, a language, a quality, a source, a codec.
tagwords='s[0-9]{1,2}([ex][0-9]+)*|saisons?|seasons?|complete|compl[eè]te|integrale|int[eé]grale|multi|vff|vfi|vf2|vfq|truefrench|french|vostfr|vof|vo|2160p|1080p|720p|480p|4k|uhd|hdr10?|dv|bluray|bdrip|brrip|remux|web|webrip|webdl|web-dl|hdtv|dvdrip|dvd|x26[45]|h26[45]|hevc|avc|aac|ac3|dts|ddp|nf|amzn|dsnp'

# title and year of a name: `Ally.McBeal.1997.COMPLETE.MULTi...` is `Ally McBeal` 1997, `Alphas (2011)   (FRA) (1080p)` is `Alphas` 2011
title_and_year() { # name: "year|title"
  local name=$1 words w title= year= parts
  [[ $name =~ \.(mkv|mp4|avi|m4v|ts|wmv)$ ]] && name=${name%.*}
  parts=$(sed -E 's/[._]+/ /g; s/\(([0-9]{4})\)/ \1 /g; s/\([^)]*\)//g; s/\[[^]]*\]//g' <<< "$name")
  read -ra words <<< "$parts"
  for w in "${words[@]}"; do
    if [[ ${w,,} =~ ^($tagwords)$ ]] && [ -n "$title" ]; then break; fi
    if [[ $w =~ ^(19|20)[0-9]{2}$ ]] && [ -n "$title" ]; then year=$w; break; fi # the year ends the title
    title=${title:+$title }$w
  done
  printf '%s|%s\n' "$year" "$title"
}

# the series of TheTVDB that is called like the title (its name or an alternative one), of that year (+-1) when there is one, the best rated first
find_series() { # title year
  call GET "/series/lookup?term=$(uri "$1${2:+ $2}")" | jq -c --arg t "$1" --arg y "$2" '
    def norm: ascii_downcase | gsub("[^a-z0-9]"; "");
    def named($n): ((.title | norm) == ($n | norm)) or ([.alternateTitles[]?.title | norm] | index($n | norm) != null);
    [.[] | select(named($t)) | select($y == "" or (((.year - ($y | tonumber)) | fabs) <= 1))]
    | sort_by(-(.ratings.votes // 0))[0] // empty'
}

# the library, as a map tvdb id => id, to not add a series twice
library=$(call GET /series | jq -c 'map({key: (.tvdbId | tostring), value: .id}) | from_entries') || exit 1

assigned=
imported=0 skipped=0 unknown=0 count=0
while read -r entry; do
  [ -n "$entry" ] || continue
  name=$(basename "$entry")
  [ -z "${ONLY:-}" ] || [[ $name == *"$ONLY"* ]] || continue
  count=$((count + 1))
  [ -z "${LIMIT:-}" ] || [ $count -le "$LIMIT" ] || break

  IFS='|' read -r year title < <(title_and_year "$name")
  found=$(find_series "$title" "$year")
  if [ -z "$found" ]; then echo "no series for \"$title\"${year:+ ($year)}: $name"; unknown=$((unknown + 1)); continue; fi
  tvdb=$(jq -r .tvdbId <<< "$found")
  label=$(jq -r '"\(.title) (\(.year)) tvdb \(.tvdbId)"' <<< "$found")

  id=$(jq -r --arg k "$tvdb" '.[$k] // empty' <<< "$library")
  if [ -z "$id" ]; then
    echo "add $label <- $name"
    [ "${DRY_RUN:-}" = 1 ] && continue
    added=$(call POST /series "$(jq -c --argjson p "$profile" --arg r "$root" '.qualityProfileId = $p | .rootFolderPath = $r | .seasonFolder = true | .monitored = false | .addOptions = {monitor: "none", searchForMissingEpisodes: false, searchForCutoffUnmetEpisodes: false}' <<< "$found")") || { echo "not added: $name"; continue; }
    id=$(jq -r .id <<< "$added")
    library=$(jq -c --arg k "$tvdb" --argjson i "$id" '.[$k] = $i' <<< "$library")
  else
    echo "$label (in the library) <- $name"
  fi

  # the files of the entry, one by one: Sonarr parses the name of the file, and when that gives no episode of the series (`S01x01 - Title.mkv` has no
  # title) the name with the title of the series in front (the title twice makes no series for a name that has it)
  files='[]'
  while read -r file; do
    [ -n "$file" ] || continue
    base=$(basename "$file")
    parsed=
    for candidate in "$base" "$(jq -r .title <<< "$found") $base"; do
      attempt=$(call GET "/parse?title=$(uri "$candidate")") || continue
      if [ "$(jq -r '.series.id // empty' <<< "$attempt")" = "$id" ] && [ "$(jq '.episodes | length' <<< "$attempt")" != 0 ]; then parsed=$attempt; break; fi
    done
    if [ -z "$parsed" ]; then
      echo "  no episode: $base"
      skipped=$((skipped + 1))
      continue
    fi
    ids=$(jq -c '[.episodes[].id]' <<< "$parsed")
    if [ "$(jq 'any(.episodes[]; .hasFile)' <<< "$parsed")" = true ] && [ "${REPLACE:-}" != 1 ]; then
      echo "  the episode has a file already, left (REPLACE=1 replaces it): $base"
      skipped=$((skipped + 1))
      continue
    fi
    case " $assigned " in *" e$(jq -r '.[0]' <<< "$ids") "*) echo "  another file of this run is the episode, left: $base"; skipped=$((skipped + 1)); continue ;; esac
    assigned="$assigned e$(jq -r '.[0]' <<< "$ids")"
    # the quality of Sonarr for a name with no tag of quality is a guess by the extension (`HDTV-720p` for a `.mkv`): unknown is better
    if grep -qiE '(2160|1080|720|576|480)p|blu-?ray|bdrip|brrip|web|hdtv|dvd|remux|x26[45]|hevc|xvid|divx' <<< "$base"; then
      quality=$(jq -c '.parsedEpisodeInfo.quality' <<< "$parsed")
    else
      quality='{"quality": {"id": 0, "name": "Unknown", "source": "unknown", "resolution": 0}, "revision": {"version": 1, "real": 0, "isRepack": false}}'
    fi
    files=$(jq -c --arg p "$file" --argjson s "$id" --argjson e "$ids" --argjson q "$quality" --argjson l "$(jq -c '.parsedEpisodeInfo.languages // []' <<< "$parsed")" --arg g "$(jq -r '.parsedEpisodeInfo.releaseGroup // ""' <<< "$parsed")" \
      '. + [{path: $p, seriesId: $s, episodeIds: $e, quality: $q, languages: $l, releaseGroup: $g, indexerFlags: 0, releaseType: "unknown"}]' <<< "$files")
    echo "  $(jq -r '"S\(.parsedEpisodeInfo.seasonNumber)E\(.parsedEpisodeInfo.episodeNumbers | join("-"))"' <<< "$parsed") <- $base"
  done < <(if [ -d "$entry" ]; then find "$entry" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.avi' -o -iname '*.m4v' -o -iname '*.ts' -o -iname '*.wmv' \) | sort; else printf '%s\n' "$entry"; fi)

  [ "${DRY_RUN:-}" = 1 ] && continue
  [ "$(jq length <<< "$files")" != 0 ] || continue
  command=$(call POST /command "$(jq -c --arg m "$mode" '{name: "ManualImport", importMode: $m, files: .}' <<< "$files")" | jq -r .id) || { echo "  import not started: $name"; continue; }
  until [[ "$(call GET "/command/$command" | jq -r .status)" =~ ^(completed|failed|aborted|cancelled|orphaned)$ ]]; do sleep 5; done
  echo "  command $command: $(call GET "/command/$command" | jq -r '"\(.status) \(.result)"')"
  imported=$((imported + $(jq length <<< "$files")))
done < <(find "$folder" -mindepth 1 -maxdepth 1 \( -type d -o -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.avi' -o -iname '*.m4v' \) | sort)
echo "$imported files imported, $skipped left, $unknown entries without series"
