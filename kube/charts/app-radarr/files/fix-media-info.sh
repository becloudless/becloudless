#!/bin/bash
# Gives a language and a quality to the files of the library that have them `Unknown`. The same script for Radarr and Sonarr ($CATEGORY says which one
# it runs in): the apps take them from the name of the file, and `{Original Filename}` keeps names without any tag (`MULTi` is not a language).
# The app takes any release for an upgrade of such a file and downloads it again.
#  - the languages are the audio tracks of the file (`mediaInfo`, read by the app on import);
#  - the quality is the one the app parses from the name (as for a download), else the resolution of the video with the source $GUESS_SOURCE
#    (`Bluray`: the name gives none, the file has no other trace of it; empty: the quality is not guessed).
# Run by `connect.sh` every hour, or by hand in the container `connect`: `kubectl -n <app> exec deploy/<app> -c connect -- bash /scripts/fix-media-info.sh`.
# DRY_RUN=1 only lists what would be done.
set -u

api=http://127.0.0.1:$PORT/api/v3
key=$API_KEY
guess_source=${GUESS_SOURCE-Bluray}

call() { # method path [body]
  curl -fsS -m 300 -X "$1" -H "X-Api-Key: $key" -H 'Content-Type: application/json' ${3:+--data "$3"} "$api$2"
}

# the codes of the audio tracks that MediaInfo gives (ISO 639-2) and the names of the languages of the apps
language_names='{"fre":"French","fra":"French","eng":"English","jpn":"Japanese","ger":"German","deu":"German","ita":"Italian","spa":"Spanish","por":"Portuguese",
  "rus":"Russian","chi":"Chinese","zho":"Chinese","kor":"Korean","dut":"Dutch","nld":"Dutch","swe":"Swedish","pol":"Polish","ara":"Arabic","hin":"Hindi",
  "tur":"Turkish","cze":"Czech","ces":"Czech","hun":"Hungarian","dan":"Danish","nor":"Norwegian","fin":"Finnish","gre":"Greek","ell":"Greek","heb":"Hebrew",
  "tha":"Thai","vie":"Vietnamese","ukr":"Ukrainian","rum":"Romanian","ron":"Romanian","cat":"Catalan","bul":"Bulgarian","ice":"Icelandic","isl":"Icelandic",
  "per":"Persian","fas":"Persian","ind":"Indonesian","tam":"Tamil","tel":"Telugu"}'

case ${CATEGORY:-} in
  radarr)
    endpoint=/moviefile
    parsed='.parsedMovieInfo.quality'
    list_files() { call GET /movie | jq -c '.[] | select(.hasFile) | .movieFile'; }
    ;;
  sonarr)
    endpoint=/episodefile
    parsed='.parsedEpisodeInfo.quality'
    list_files() {
      local series
      for series in $(call GET /series | jq -r '.[].id'); do call GET "/episodefile?seriesId=$series" | jq -c '.[]'; done
    }
    ;;
  *) echo "CATEGORY: radarr or sonarr expected"; exit 1 ;;
esac

languages=$(call GET /language) || exit 1
qualities=$(call GET /qualitydefinition | jq -c '[.[].quality]') || exit 1

# the changes of a file: {id, name, languages?, resolutionQuality?}; the file is read as it is in the library (the list may be old when its turn comes)
changes() {
  jq -c --argjson names "$language_names" --argjson languages "$languages" --argjson qualities "$qualities" --arg source "$guess_source" '
    def audio_codes: (.mediaInfo.audioLanguages // "") | split("/") | map(select(. != "" and . != "und")) | unique;
    def video_width: ((.mediaInfo.resolution // "") | split("x")[0] | tonumber?) // 0;
    def resolution_quality_name:
      video_width as $w
      | if $source == "" or $w == 0 then null
        elif $w < 1200 then "DVD"
        elif $w < 1800 then "\($source)-720p"
        elif $w < 3200 then "\($source)-1080p"
        else "\($source)-2160p" end;
    select(.id != null)
    | (.languages | length == 0 or any(.[]; .id == 0)) as $unknown_language
    | (.quality.quality.id == 0) as $unknown_quality
    | select($unknown_language or $unknown_quality)
    | {id, name: .relativePath,
       languages: (if $unknown_language then [audio_codes[] | $names[.] // empty | . as $n | $languages[] | select(.name == $n) | {id, name}] | unique_by(.id) else [] end),
       resolutionQuality: (if $unknown_quality then (resolution_quality_name as $q | [$qualities[] | select(.name == $q)][0]) else null end),
       unknownQuality: $unknown_quality}'
}

updated=0 left=0
while read -r change; do
  [ -n "$change" ] || continue
  id=$(jq -r .id <<< "$change")
  name=$(jq -r .name <<< "$change")
  file=$(call GET "$endpoint/$id") || { echo "not read: $name"; continue; }
  new_languages=$(jq -c '.languages | if length == 0 then null else . end' <<< "$change")
  new_quality=null
  if [ "$(jq -r .unknownQuality <<< "$change")" = true ]; then
    parsed_quality=$(call GET "/parse?title=$(jq -rn --arg n "$name" '$n|@uri')" | jq -c "$parsed"' // empty')
    if [ -n "$parsed_quality" ] && [ "$(jq -r .quality.id <<< "$parsed_quality")" != 0 ]; then
      new_quality=$parsed_quality
    else
      new_quality=$(jq -c '.resolutionQuality | if . == null then null else {quality: ., revision: {version: 1, real: 0, isRepack: false}} end' <<< "$change")
    fi
  fi
  body=$(jq -c --argjson l "$new_languages" --argjson q "$new_quality" \
    'if $l != null then .languages = $l else . end | if $q != null then .quality = $q else . end' <<< "$file")
  if [ "$body" = "$(jq -c . <<< "$file")" ]; then
    echo "nothing known: $name"
    left=$((left + 1))
    continue
  fi
  echo "$(jq -r '"\(.quality.quality.name) \([.languages[].name] | join("+"))"' <<< "$body"): $name"
  [ "${DRY_RUN:-}" = 1 ] && continue
  call PUT "$endpoint/$id" "$body" > /dev/null || { echo "not updated: $name"; continue; }
  updated=$((updated + 1))
done < <(list_files | changes)
echo "$updated files updated, $left left as they are"
