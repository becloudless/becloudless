#!/bin/bash
# Adds a music video of the favorite tracks of the Jellyfin users to Pinchflat. One run:
#  1. logs in to Jellyfin as the account `favorites` (an administrator, the only way to read the favorites of the other users) and lists the
#     favorite tracks (`Audio`) of every user;
#  2. skips a track that has a music video in Jellyfin, or whose Jellyfin id is in the description of a source of Pinchflat (`[jf:<id>]`, the
#     only state: nothing is stored here, and removing the source of a video from Pinchflat makes it come back while the track is a favorite);
#  3. searches the video on YouTube (yt-dlp) and keeps the best candidate: its title has the title of the track, it is not a lyrics video, a live,
#     a cover..., its duration is near the one of the track, and a score tells how sure the match is (see `MIN_SCORE`);
#  4. creates a source for it in Pinchflat, with the media profile $PROFILE (the video is downloaded like any source).
# A track without a good candidate is searched again at the next run. $DRY_RUN=true only logs what would be created.
set -u

: "${MIN_SCORE:=3}"   # channel of the artist: 3, `official` in the title: 2, `video` or `clip` in the title: 1, channel `...VEVO`: 1
: "${MAX_NEW:=20}"    # sources created by a run, at most
: "${DRY_RUN:=false}"

# the same normalization for the titles, the artists and the channels: lower case letters and digits, separated by one space
defs='
def n: ascii_downcase | gsub("[^a-z0-9]+"; " ") | gsub("^ +| +$"; "");
def ns: n | gsub(" "; "");
def short: split(" - ")[0] | gsub("\\([^)]*\\)|\\[[^\\]]*\\]"; " ") | n;
'

jf() { curl -fsS -m 60 -H "Authorization: $auth" "$@"; }
pf() { curl -sS --fail-with-body -m 60 -u "$BASIC_AUTH_USERNAME:$BASIC_AUTH_PASSWORD" "$@"; }

base='MediaBrowser Client="Favorites", Device="Pinchflat", DeviceId="pinchflat-favorites", Version="1.0"'
login=$(curl -fsS -m 30 -X POST -H "Authorization: $base" -H 'Content-Type: application/json' \
  --data "$(jq -nc --arg u "$JELLYFIN_USER" --arg p "$JELLYFIN_PASSWORD" '{Username: $u, Pw: $p}')" "$JELLYFIN_URL/Users/AuthenticateByName") || { echo "jellyfin: login failed"; exit 1; }
auth="$base, Token=\"$(jq -r '.AccessToken' <<< "$login")\""
me=$(jq -r '.User.Id' <<< "$login")
trap 'jf -X POST "$JELLYFIN_URL/Sessions/Logout" > /dev/null' EXIT

profile_id=$(pf "$PINCHFLAT_URL/api/media_profiles" | jq -r --arg n "$PROFILE" '[.data[] | select(.name == $n)][0].id // empty') || { echo "pinchflat: profiles not read"; exit 1; }
[ -n "$profile_id" ] || { echo "pinchflat: no media profile $PROFILE"; exit 1; }
sources=$(pf "$PINCHFLAT_URL/api/sources" | jq -c '.data') || { echo "pinchflat: sources not read"; exit 1; }

favorites=$(for user in $(jf "$JELLYFIN_URL/Users" | jq -r '.[].Id'); do
  jf -G "$JELLYFIN_URL/Items" --data-urlencode "UserId=$user" --data-urlencode Filters=IsFavorite --data-urlencode IncludeItemTypes=Audio \
    --data-urlencode Recursive=true
done | jq -sc '[.[].Items[]] | unique_by(.Id)') || { echo "jellyfin: favorites not read"; exit 1; }
videos=$(jf -G "$JELLYFIN_URL/Items" --data-urlencode "UserId=$me" --data-urlencode IncludeItemTypes=MusicVideo --data-urlencode Recursive=true | jq -c '.Items') \
  || { echo "jellyfin: music videos not read"; exit 1; }
echo "$(jq 'length' <<< "$favorites") favorite tracks, $(jq 'length' <<< "$videos") music videos in jellyfin, $(jq 'length' <<< "$sources") sources in pinchflat"

created=0
failed=0
while read -r track <&3; do
  # the tracks: id, title, artists (the first one is searched), duration in seconds
  # the artists: as named by Jellyfin, then `First Last` for a `Last, First` one
  track=$(jq -c '{id: .Id, title: .Name, duration: ((.RunTimeTicks // 0) / 10000000),
    artists: (((.Artists // []) + ((.AlbumArtists // []) | map(.Name))) | (. + map(select(test(", ")) | split(", ") | reverse | join(" ")))
      | reduce .[] as $a ([]; if any(.[]; . == $a) then . else . + [$a] end))}' <<< "$track")
  id=$(jq -r '.id' <<< "$track")
  label=$(jq -r '"\(.artists[0] // "?") - \(.title)"' <<< "$track")

  if jq -e --arg tag "[jf:$id]" 'any(.[]; ((.custom_name // "") + " " + (.description // "")) | contains($tag))' <<< "$sources" > /dev/null; then
    continue
  fi
  if jq -e --argjson t "$track" "$defs"'
      ($t.title | short) as $title | any(.[]; (.Name // "") as $name |
        ($title != "" and ($name | n | contains($title))) and ([$t.artists[] | ns] | any(. != "" and ($name | ns | contains(.)))))' <<< "$videos" > /dev/null; then
    continue
  fi
  if [ "$created" -ge "$MAX_NEW" ]; then
    echo "$label: left for the next run (MAX_NEW=$MAX_NEW)"
    continue
  fi

  query="$(jq -r '.artists[0] // ""' <<< "$track") $(jq -r '.title' <<< "$track") official video"
  results=$(HOME=/tmp yt-dlp --no-cache-dir --flat-playlist -J "ytsearch10:$query" 2> /dev/null < /dev/null) || { echo "$label: search failed"; failed=1; continue; }
  best=$(jq -c --argjson t "$track" --argjson min "$MIN_SCORE" "$defs"'
    ($t.title | short) as $title
    | (["lyrics", "lyric", "audio", "live", "cover", "remix", "karaoke", "reaction", "instrumental", "nightcore", "slowed", "reverb", "sped up", "8d", "tutorial", "lesson", "piano", "acoustic", "concert", "rehearsal", "performance", "session", "interview", "teaser", "trailer", "making of", "behind the scenes", "snippet", "preview"]
      | map(select(. as $w | ($t.title | ascii_downcase | contains($w)) | not)) | join("|")) as $words
    | [.entries[] | select(.id and .title and .duration)
        | (.title | n) as $vt | ((.channel // .uploader // "") | ns) as $ch
        | select($title != "" and ($vt | contains($title)))
        | select(($t.artists | map(ns) | map(select(. != ""))) as $arts | $arts == [] or any($arts[]; . as $a | ($ch | contains($a)) or ($vt | ns | contains($a))))
        | select($words == "" or (($vt | test("\\b(" + $words + ")\\b")) | not))
        | select($t.duration == 0 or (.duration >= $t.duration * 0.8 - 10 and .duration <= $t.duration * 1.5 + 30))
        | {id, title, channel: (.channel // .uploader), duration, url: "https://www.youtube.com/watch?v=\(.id)",
           score: ((if any($t.artists[]; ns as $a | $a != "" and ($ch | contains($a))) then 3 else 0 end)
                 + (if (.title | ascii_downcase | contains("official")) then 2 else 0 end)
                 + (if ($vt | test("\\b(video|clip|mv)\\b")) then 1 else 0 end)
                 + (if ($ch | test("vevo$")) then 1 else 0 end))}]
    | map(select(.score >= $min)) | sort_by(-.score) | .[0] // empty' <<< "$results") || { echo "$label: results not read"; failed=1; continue; }
  if [ -z "$best" ]; then
    echo "$label: no video found"
    continue
  fi
  url=$(jq -r '.url' <<< "$best")
  found="$(jq -r '"\(.title) (\(.channel), score \(.score))"' <<< "$best")"

  # the same video can already be a source (another track, or added by hand)
  if jq -e --arg v "$(jq -r '.id' <<< "$best")" 'any(.[]; (.original_url // "") | contains($v))' <<< "$sources" > /dev/null; then
    echo "$label: $found is already a source"
    continue
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "$label: would add $url $found"
    continue
  fi
  tag="$label [jf:$id]"
  body=$(jq -nc --arg u "$url" --argjson p "$profile_id" --arg t "$tag" \
    '{source: {original_url: $u, media_profile_id: $p, custom_name: $t, custom_name_locked: true, description: $t, description_locked: true}}')
  if response=$(pf -X POST -H 'Content-Type: application/json' --data "$body" "$PINCHFLAT_URL/api/sources"); then
    created=$((created + 1))
    echo "$label: added $url $found"
    # the tag is the state: warn when Pinchflat did not keep it, the track would be added again
    jq -e --arg t "[jf:$id]" '((.custom_name // "") + " " + (.description // "")) | contains($t)' <<< "$response" > /dev/null || echo "$label: the source does not keep its tag"
    sources=$(jq -c --argjson s "$response" '. + [$s]' <<< "$sources")
  else
    echo "$label: source not created: $response"
    failed=1
  fi
  sleep 2
done 3< <(jq -c '.[]' <<< "$favorites")

echo "$created sources created"
exit $failed
