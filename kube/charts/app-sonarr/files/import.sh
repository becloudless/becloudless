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

# the highest season in the names of an entry (its folders and files): the show of that name that has fewer seasons is another one (`Bull` 2000)
max_season() { # entry
  { basename "$1"; [ -d "$1" ] && find "$1" -type f -printf '%f\n'; } | grep -oiE '(^|[^a-z0-9])s[0-9]{1,2}([ex][0-9]+|[^a-z0-9]|$)' | grep -oE '[0-9]+' | sed -E 's/^0+//' | sort -n | tail -1
}

# the series of TheTVDB that is called like the title (its name or an alternative one, with or without its year, or the title is the end of its name:
# `Agent Carter` is `Marvel's Agent Carter`), of that year (+-1) when there is one, with the seasons of the files, the best rated first
find_series() { # title year max-season
  call GET "/series/lookup?term=$(uri "$1${2:+ $2}")" | jq -c --arg t "$1" --arg y "$2" --arg s "${3:-0}" '
    def norm: ascii_downcase | gsub("[&+]"; "and") | gsub("[^a-z0-9]"; "") | sub("(19|20)[0-9]{2}$"; "");
    def names: [.title] + [.alternateTitles[]?.title];
    def named($n): (names | map(norm) | index($n | norm)) != null;
    def ends($n): ($n | norm | length) >= 6 and (.title | norm | endswith($n | norm)) and ((.title | norm | length) - ($n | norm | length) <= 12);
    def seasons: [.seasons[]?.seasonNumber] | max // 0;
    def begins($n): ($n | norm | length) >= 6 and (.title | norm | startswith($n | norm)) and ((.title | norm | length) - ($n | norm | length) <= 20);
    . as $all
    | ([$all[] | select(named($t))] | if length > 0 then . else [$all[] | select(ends($t))] end | if length > 0 then . else [$all[] | select(begins($t))] end)
    | map(select($y == "" or (((.year - ($y | tonumber)) | fabs) <= 1)))
    | . as $c | ($c | map(select(seasons >= ($s | tonumber)))) as $f | (if ($f | length) > 0 then $f else $c end)
    | sort_by(-(.ratings.votes // 0))[0] // empty'
}

# the library, as a map tvdb id => id, to not add a series twice
library=$(call GET /series | jq -c 'map({key: (.tvdbId | tostring), value: .id}) | from_entries') || exit 1

# the season and the episodes of a file name that Sonarr does not parse to an episode of the series (it just got added, its episodes are not there yet,
# or the name has `Livre IV - Ep97` or `Part01`): `S01E01.E02` is season 1, episodes 1 and 2; `Livre IV ... Ep97` is season 4, episode 97
season_episodes() { # file name: "season|episode episode..."
  local base=$1 s season eps roman
  s=$(grep -oiE 's[0-9]{1,2}(e[0-9]+|[ ._-]e[0-9]+)+' <<< "$base" | head -1)
  if [ -n "$s" ]; then
    season=$(sed -E 's/^[sS]0*([0-9]+).*/\1/' <<< "$s")
    eps=$(grep -oiE 'e[0-9]+' <<< "$s" | sed -E 's/^[eE]0*//' | tr '\n' ' ')
  elif s=$(grep -oE '(^|[^0-9a-zA-Z])[sS]?[0-9]{1,2}x[0-9]{2,3}([^0-9]|$)' <<< "$base" | head -1) && [ -n "$s" ]; then # `1x01`, `s02x01`
    season=$(sed -E 's/^[^0-9]*0*([0-9]+)x.*/\1/' <<< "$s")
    eps=$(sed -E 's/^[^0-9]*[0-9]+x0*([0-9]+).*/\1/' <<< "$s")
  elif s=$(grep -oiE '(^|[^0-9a-zA-Z])[0-9]{1,2}e[0-9]{2,3}([^0-9]|$)' <<< "$base" | head -1) && [ -n "$s" ]; then # `Les.Experts.02E01.Title`: no `S`
    season=$(sed -E 's/^[^0-9]*0*([0-9]+)[eE].*/\1/' <<< "$s")
    eps=$(sed -E 's/^[^0-9]*[0-9]+[eE]0*([0-9]+).*/\1/' <<< "$s")
  else
    roman=$(grep -oiE '(livre|book|saison|season)[ ._-]*([ivx]+|[0-9]+)' <<< "$base" | head -1 | sed -E 's/^[a-zA-Z]+[ ._-]*//')
    eps=$(grep -oiE '(ep|episode|part|partie)[ ._-]*[0-9]+' <<< "$base" | head -1 | grep -oE '[0-9]+$' | sed -E 's/^0+//')
    [ -n "$roman" ] && [ -n "$eps" ] || return 1
    case ${roman^^} in
      I) season=1 ;; II) season=2 ;; III) season=3 ;; IV) season=4 ;; V) season=5 ;; VI) season=6 ;; VII) season=7 ;; VIII) season=8 ;; IX) season=9 ;; X) season=10 ;;
      *[!0-9]*) return 1 ;; *) season=$((10#$roman)) ;;
    esac
  fi
  printf '%s|%s\n' "$season" "$eps"
}

# `<series>/Starsky et Hutch Saison 1/01 Pilote-e9e9b8fa.mkv`: the episode is the number the name starts with, the season is the one in the name of its folder
numbered_episode() { # file path: "season|episode"
  local base dir re='(saison|season)[ ._-]*([0-9]{1,2})([^0-9]|$)'
  base=$(basename "$1")
  dir=$(basename "$(dirname "$1")")
  [[ ${base,,} =~ ^((episode|ep)[\ ._-]*)?([0-9]{1,3})([^0-9a-zA-Z]|$) ]] || return 1
  local episode=$((10#${BASH_REMATCH[3]}))
  [[ ${dir,,} =~ $re ]] || return 1
  printf '%s|%s\n' "$((10#${BASH_REMATCH[2]}))" "$episode"
}

# `101.Cosmos.A.Spacetime.Odyssey...`: the name starts with the season (one digit) and the episode (two digits)
prefixed_episode() { # file path: "season|episode"
  [[ $(basename "$1") =~ ^([0-9])([0-9]{2})[\ ._-] ]] || return 1
  printf '%s|%s\n' "${BASH_REMATCH[1]}" "$((10#${BASH_REMATCH[2]}))"
}

# `PO - 01-01&02 - Title`: the initials of the series, then the season and the episodes joined by `&`
dashed_episode() { # file path: "season|episode episode..."
  [[ $(basename "$1") =~ ^[A-Za-z]+\ -\ ([0-9]{1,2})-([0-9]{2}(\&[0-9]{2})*)\ -\  ]] || return 1
  local eps=${BASH_REMATCH[2]}
  printf '%s|%s\n' "$((10#${BASH_REMATCH[1]}))" "$(tr '&' ' ' <<< "$eps" | sed -E 's/(^| )0+([0-9])/\1\2/g')"
}

assigned=
imported=0 skipped=0 unknown=0 count=0
while read -r entry; do
  [ -n "$entry" ] || continue
  name=$(basename "$entry")
  [ -z "${ONLY:-}" ] || [[ $name == *"$ONLY"* ]] || continue
  count=$((count + 1))
  [ -z "${LIMIT:-}" ] || [ $count -le "$LIMIT" ] || break

  IFS='|' read -r year title < <(title_and_year "$name")
  if [ -z "$year" ] && [ -d "$entry" ]; then # `Doctor.Who` has the year in the names of its files
    first=$(find "$entry" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.avi' -o -iname '*.m4v' \) -printf '%f\n' | sort | head -1)
    [ -z "$first" ] || IFS='|' read -r year _ < <(title_and_year "$first")
  fi
  found=$(find_series "$title" "$year" "$(max_season "$entry")")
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
    if [ -z "$parsed" ] && { se=$(season_episodes "$base") || se=$(numbered_episode "$file") || se=$(prefixed_episode "$file") || se=$(dashed_episode "$file"); }; then
      if [ -z "${eplist:-}" ] || [ "${eplist_id:-}" != "$id" ]; then
        eplist=
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do # a series just added gets its episodes from TheTVDB a little later
          eplist=$(call GET "/episode?seriesId=$id") || eplist=
          [ "$(jq 'length' <<< "${eplist:-[]}")" != 0 ] && break
          sleep 5
        done
        eplist_id=$id
      fi
      matching=$(jq -c --argjson s "${se%%|*}" --arg n "${se#*|}" '($n | split(" ") | map(select(. != "") | tonumber)) as $e | [.[] | select(.seasonNumber == $s and (.episodeNumber as $x | $e | index($x) != null))]' <<< "${eplist:-[]}")
      attempt=$(call GET "/parse?title=$(uri "$base")") || attempt=
      if [ -n "$attempt" ] && [ "$(jq length <<< "$matching")" != 0 ]; then parsed=$(jq -c --argjson e "$matching" '.episodes = $e' <<< "$attempt"); fi
    fi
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
