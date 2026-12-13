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

# The body is sent by stdin, and the big JSON are given to jq by `--slurpfile <(printf ...)`: an argument of a command is limited to 128 KiB
# ("Argument list too long"), a folder of hundreds of files is more than that.
call() { # method path [body]
  curl -fsS -m 120 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data-binary @-} "$api$2" <<< "${3:-}"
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

# The titles of the names of the files are often not the ones of TMDB: a prefix (`5-`, `REMUX BD3D`), a subtitle (`Title - Sci-Fi`), a
# translation in parentheses (`Du Sang ... (Lone Survivor)`), a year of a month off, a French title TMDB does not know. These variations
# of the title are tried in turn (the year, +-1, is the check), the first movie found is the one. A last pass accepts a year up to 3 off
# (the year of a stand-up show is the one of the recording or of the DVD), the closest first.
# The release tags (`2160p`, `BluRay`, `REMUX`, `MULTi`, `VFF`...) that the parser leaves in the title when the name has no year, and the
# year glued to a tag (`2023Multi`).
tagwords='2160p|1080p|720p|480p|4k|uhd|bluray|bdrip|brrip|remux|bd3d|hevc|avc|x264|x265|h264|h265|multi|vff|vfi|vf2|vfq|truefrench|french|fr|vostfr|vof|vo|vf|dv|hdr10?|dts|truehd|atmos|web|webrip|webdl|hdtv|dvdrip|dvdr|dvd|divx|xvid|hdrip|hddvd|hddvdrip|r5|ts|telesync|limited|unrated|proper|repack|rerip|ac3|md|1cd|sortie|bivx'

deaccent() { # text: without the accents of the French (TMDB does not find `président` for `Y a-t-il un flic pour sauver le president`)
  local w=$1 p
  for p in é:e è:e ê:e ë:e à:a â:a ä:a î:i ï:i ô:o ö:o ù:u û:u ü:u ç:c É:E È:E Ê:E À:A Â:A Î:I Ô:O Ù:U Û:U Ç:C; do w=${w//${p%:*}/${p#*:}}; done
  printf '%s\n' "$w"
}

exact() { # title: an exact candidate, with and without the accents
  [ -n "$1" ] || return 0
  printf '=%s\n' "$1"
  printf '=%s\n' "$(deaccent "$1")"
}

cut_at_tag() { # title: the exact candidate of the words before the first release tag, the `-` and `_` being separators (`13 jours-VF-DVDrip`)
  local v=$1 w c= found= words
  read -ra words <<< "$(tr '_-' '  ' <<< "$v")"
  for w in "${words[@]}"; do
    if [[ ${w,,} =~ ^(($tagwords)|(19|20)[0-9]{2}[a-z]+|[a-z]+(19|20)[0-9]{2})$ ]]; then found=1; break; fi
    c=${c:+$c }$w
  done
  [ -z "$found" ] || exact "$c"
}

# `~title` is a part of the title (words dropped): TMDB searches loosely, the movie has to contain it. `=title` is the title cut at the
# first release tag: without a year to check it, the movie has to be called exactly that (its title or an alternative one), the most
# popular first (`Troie` finds `Le cheval de Troie du Kremlin` otherwise). Two words at least and 4 characters: a single word (`pure`,
# `chain`, `hero`, a tag of a release group left in the name) matches a wrong movie more often than the right one, and the file would be
# moved under it; those names are left for a rename with `{tmdb-<id>}`.
candidates() { # title year: the variations, one per line
  local t b r s g w i inner
  t=$(tr -s ' ' <<< "$1" | sed -E 's/ t[0-9]{2}$//') # `Rocky V_t00`: the track suffix of MakeMKV
  b=$(sed 's/([^)]*)//g; s/ *([^)]*$//; s/-[0-9]*$//; s/  */ /g; s/^ //; s/ $//' <<< "$t")
  # the resolution glued to the title or after it, and what follows (`8mile-1080p`, `batman31080`, `hero1080multi`); the prefix of a site
  # (`[www Cpasbien me] `) and of a release group (`fork-insidious`, `fhd-graduate`)
  r=$(sed -E 's/[ _-]*(2160|1080|720|480)p?([^0-9].*)?$//I' <<< "$b")
  s=$(sed -E 's/^\[[^]]*\] *//' <<< "$r")
  g=$(sed -E 's/^[^ -]+-//' <<< "$s")
  {
    # `Drunken Master II aka Combats de Maitre`: each name alone first, TMDB finds a sequel with the whole (`Drunken Master III`)
    if [[ $t == *' aka '* ]]; then sed -E 's/ aka .*//I' <<< "$t"; sed -E 's/.* aka //I' <<< "$t"; fi
    printf '%s\n' "$t"
    # the release tags that are not cut off by the parser when there is no year (`Gad Elmaleh Decalages FRENCH DVDRiP`)
    w=$t; while [[ ${w,,} =~ ^(.*)\ (french|truefrench|vostfr|multi|vff|vfi|dvdrip|dvdr|bdrip|brrip|webrip|web|hdtv|bluray|720p|1080p|2160p|h264|x264|x265)$ ]]; do w=${w:0:${#BASH_REMATCH[1]}}; done
    [ "$w" = "$t" ] || printf '%s\n' "$w"
    deaccent "$t"
    inner=$(sed -n 's/.*(\([^)]*\)).*/\1/p' <<< "$t"); [ -z "$inner" ] || printf '%s\n' "$inner"
    printf '%s\n' "$b"
    sed 's/^[0-9]*-//' <<< "$t"
    sed 's/ - .*//' <<< "$t"
    sed -E 's/ (et|and) / \& /I' <<< "$b" # `Hitman Et Bodyguard` is `Hitman & Bodyguard` on TMDB
    for w in "$b" "$s" "$g"; do cut_at_tag "$w"; done
    for w in "$r" "$s" "$g"; do exact "$w"; done
    w=$b; for i in 1 2 3 4; do w=${w#* }; [[ $w = *' '* ]] || break; printf '~%s\n' "$w"; done
    w=$b; while [[ $w = *' '*' '* ]] || { [ -n "${2:-}" ] && [[ $w = *' '* ]]; }; do w=${w% *}; printf '~%s\n' "$w"; done # the editions (`Irreversible Version Integrale`): two words at least, one when a year checks the movie
  } | awk 'NF && !seen[$0]++'
}

find_movie() { # title year: the first TMDB movie of the variations of the title (of that year, +-1, when there is one)
  local cand term found part exact tol
  for tol in 1 3; do
    [ -n "$2" ] || [ $tol = 1 ] || break # no year: nothing more to try
    while read -r cand; do
      part=; exact=
      [[ $cand != '~'* ]] || { part=${cand#\~}; cand=$part; [ $tol = 1 ] || continue; }
      [[ $cand != '='* ]] || { exact=${cand#=}; cand=$exact; }
      for term in "$cand${2:+ $2}" "$cand"; do # with the year TMDB filters on it, and a year a month off finds nothing
        found=$(call GET "/movie/lookup?term=$(jq -rn --arg t "$term" '$t|@uri')" | jq -c --arg y "$2" --arg p "$part" --arg x "$exact" --arg c "$cand" --argjson tol $tol '
          def norm: ascii_downcase | gsub("[^a-z0-9]"; "");
          def named($n): ((.title | norm) == ($n | norm)) or ([.alternateTitles[]?.title | norm] | index($n | norm) != null);
          (if $y == "" then (if $x == "" then . else map(select(($x | norm | length) >= 4 and ($x | [splits(" +")] | length) >= 2 and named($x))) | sort_by(-.popularity) end)
           else (($y|tonumber) as $n
             # the movie called like the candidate wins, up to 3 years off (the year of a file is often wrong: `Catch Me If You Can 2004`
             # is 2002), over a loose match of the year (`Stalingrad 2001` is `Enemy at the Gates`, not a documentary of that year)
             | map(select(((.year - $n | fabs) <= $tol) or (((.year - $n | fabs) <= 3) and ((.title | norm) == ($c | norm)))))
             | map(select(($c | test("[A-Za-z]")) or (named($c) and ((.year - $n | fabs) == 0)))) # a title of digits (`1984`) finds any movie of the year
             | sort_by([(if named($c) then 0 else 1 end), ((.year - $n) | fabs), -.popularity])) end)
          | (if $p == "" then . else map(select(($p | norm | length) >= 8 and ((.title | norm) | contains($p | norm)))) end)[0] // empty')
        [ -z "$found" ] || { printf '%s\n' "$found"; return; }
      done
    done < <(candidates "$1" "$2")
  done
}

# 1. the movie of each file: the one Radarr parses from its name, else found by TMDB (added when not in the library yet), and remembered for the
# import: the title of the file is often not the one of the library (`Stalingrad.2001...` is `Stalingrad, la plus grande bataille...`).
# The mapping is kept in a variable (no temp file: the image of the container has a $TMPDIR that does not exist), the loop is not in a
# subshell for that. The quality and the languages of a file are the ones parsed from its name when the listing has the quality `Unknown`: the
# import would keep it, and Radarr would grab any release as an upgrade of it, whatever its quality.
# The movie of a file is the one Radarr parses from its NAME or the one found on TMDB, never the one of the listing of the folder (Radarr parses the
# name of the folder: every file of a folder called `OLD` was the movie `Old (2021)`, each one replacing the previous one). A movie that has a file
# already is left (REPLACE=1 replaces it, the old file is deleted: the recycle bin is not set), and so is a second file of the same movie in a run.
ids='{}'
assigned=
claim() { # tmdb id, has a file, name: 1 when the movie must not get this file
  if [ "$2" = true ] && [ "${REPLACE:-}" != 1 ]; then echo "the movie has a file already, left (REPLACE=1 replaces it): $3"; return 1; fi
  case " $assigned " in *" $1 "*) echo "another file of this run is the movie, left: $3"; return 1 ;; esac
  assigned="$assigned $1"
}
while read -r entry; do
  file=$(jq -r .path <<< "$entry")
  name=$(basename "$file")
  info=$(call GET "/parse?title=$(jq -rn --arg n "$name" '$n|@uri')") || continue
  parsed=$(jq -c '{quality: .parsedMovieInfo.quality, languages: .parsedMovieInfo.languages}' <<< "$info")
  known=$(jq -r '.movie.id // empty' <<< "$info")
  if [ -n "$known" ]; then
    movie=$(call GET "/movie/$known") || continue
    claim "$(jq -r .tmdbId <<< "$movie")" "$(jq -r '.hasFile // false' <<< "$movie")" "$name" || continue
    echo "$(jq -r '"\(.title) (\(.year))"' <<< "$movie") <- $name"
    ids=$(jq -c --arg p "$file" --argjson i "$known" --argjson q "$parsed" '.[$p] = $q + {id: $i}' <<< "$ids")
    continue
  fi
  # The movie of the name of the file, else of the folder that holds it when it is a release folder in the one given as argument: the
  # file of a release is often only a tag (`fhd-antichrist.1080p.mkv` in `Antichrist.MULTi.1080p.BluRay.x264-FHD`).
  dir=$(dirname "$file"); dname=
  [ "$dir" = "${folder%/}" ] || dname=$(basename "$dir")
  found=
  for src in "$name" "$dname"; do
    [ -n "$src" ] || continue
    if [ "$src" = "$name" ]; then srcinfo=$info; else srcinfo=$(call GET "/parse?title=$(jq -rn --arg n "$src" '$n|@uri')") || continue; fi
    title=$(jq -r '.parsedMovieInfo.movieTitle // empty' <<< "$srcinfo")
    year=$(jq -r '.parsedMovieInfo.year // empty' <<< "$srcinfo")
    [ "$year" != 0 ] || year= # Radarr gives 0 for no year
    tmdb=$(jq -r '.parsedMovieInfo.tmdbId // empty' <<< "$srcinfo")
    # no title found by Radarr (`Ex_Machina-bf4ce8c7.mkv`): the name without the extension, the checksum and the separators
    [ -n "$title" ] || title=$(sed -E 's/\.[^.]*$//; s/-[0-9a-f]{8}$//; s/[._]+/ /g' <<< "$src")
    # a year glued to a tag (`2023Multi`) is not parsed by Radarr
    [ -n "$year" ] || year=$(sed -nE 's/.*(^|[ ._])((19|20)[0-9]{2})[A-Za-z].*/\2/p' <<< "$title")
    # a year at the start (`1962 Dr. No MULTI 1080p`): the year of the movie, not a part of its title
    if [ -z "$year" ] && [[ $title =~ ^((19|20)[0-9]{2})[\ ._-]+(.+)$ ]]; then year=${BASH_REMATCH[1]}; title=${BASH_REMATCH[3]}; fi
    if [ -n "$tmdb" ] && [ "$tmdb" != 0 ]; then
      term="tmdb:$tmdb"
      found=$(call GET "/movie/lookup?term=$term" | jq -c '.[0] // empty')
    else
      term="$title${year:+ $year}"
      found=$(find_movie "$title" "$year")
    fi
    if [ -n "$found" ]; then
      # the quality and the languages of the name that matched: the folder says `BluRay`, the tag of the file does not
      [ "$src" = "$name" ] || parsed=$(jq -c '{quality: .parsedMovieInfo.quality, languages: .parsedMovieInfo.languages}' <<< "$srcinfo")
      break
    fi
  done
  if [ -z "$found" ]; then echo "no movie for \"$term\": $name"; continue; fi
  id=$(jq -r '.tmdbId' <<< "$found")
  movie=$(call GET "/movie?tmdbId=$id" | jq -c '.[0] // empty')
  claim "$id" "$(jq -r '.hasFile // false' <<< "${movie:-null}")" "$name" || continue
  if [ -z "$movie" ]; then
    echo "add $(jq -r '"\(.title) (\(.year)) tmdb \(.tmdbId)"' <<< "$found") <- $name"
    [ "${DRY_RUN:-}" = 1 ] && continue
    movie=$(call POST /movie "$(jq -c --argjson p "$profile" --arg r "$root" '.qualityProfileId = $p | .rootFolderPath = $r | .monitored = true | .addOptions = {searchForMovie: false}' <<< "$found")") || { echo "not added: $name"; continue; }
  else
    echo "$(jq -r '"\(.title) (\(.year))"' <<< "$movie") <- $name"
  fi
  ids=$(jq -c --arg p "$file" --argjson i "$(jq -c .id <<< "$movie")" --argjson q "$parsed" '.[$p] = $q + {id: $i}' <<< "$ids")
done < <(list | jq -c '.[] | {path}')

# 2. the import of the files whose movie is known: by Radarr, or found above
[ "${DRY_RUN:-}" = 1 ] && exit 0
files=$(list | jq -c --slurpfile ids <(printf '%s' "$ids") '[.[] | ($ids[0][.path]) as $m | select($m != null) | {path, movieId: $m.id, quality: (if .quality.quality.id == 0 then ($m.quality // .quality) else .quality end), languages: (if (.languages | length) == 0 or .quality.quality.id == 0 then ($m.languages // .languages) else .languages end), releaseGroup, indexerFlags}]')
echo "$(jq length <<< "$files") files to import"
if [ "$(jq length <<< "$files")" != 0 ]; then
  id=$(call POST /command "$(jq -c --arg m "$mode" '{name: "ManualImport", importMode: $m, files: .}' <<< "$files")" | jq -r .id)
  until [[ "$(call GET "/command/$id" | jq -r .status)" =~ ^(completed|failed|aborted|cancelled|orphaned)$ ]]; do sleep 5; done
  echo "command $id: $(call GET "/command/$id" | jq -r '"\(.status) \(.result)"')"
fi
list | jq -r '.[] | "left: \(.path)"'
