#!/usr/bin/env bash
set -euo pipefail
# See the comment of `tuwunel-adminsync` in the values of the chart app-tuwunel.
# env: LLDAP_URL LLDAP_USERNAME LLDAP_PASSWORD GROUP USERS_GROUP ROOM_ALIAS ROOM_NAME MATRIX_URL SERVER_NAME BOT AS_TOKEN PROTECTED (the users never changed, separated by spaces)

hdr=$(mktemp)
printf 'Authorization: Bearer %s\n' "$AS_TOKEN" > "$hdr"
api() { curl -sS --fail --max-time 20 -H "@$hdr" "$@"; }
uri() { jq -rn --arg v "$1" '$v|@uri'; }

# an error of lldap, or a missing group, stops here: nothing is changed
token=$(jq -n '{username: env.LLDAP_USERNAME, password: env.LLDAP_PASSWORD}' |
  curl -sS --fail --max-time 20 -H 'Content-Type: application/json' -d @- "$LLDAP_URL/auth/simple/login" | jq -er .token)
groups=$(jq -n '{query: "query { groups { displayName users { id } } }"}' |
  curl -sS --fail --max-time 20 -H 'Content-Type: application/json' -H "Authorization: Bearer $token" -d @- "$LLDAP_URL/api/graphql")
jq -e --arg g "$GROUP" '.data.groups | map(.displayName) | index($g) != null' <<< "$groups" > /dev/null
members=$(jq -r --arg g "$GROUP" '.data.groups[] | select(.displayName == $g) | .users[].id' <<< "$groups" | sort)

room=$(api "$MATRIX_URL/_matrix/client/v3/directory/room/$(uri "#admins:$SERVER_NAME")" | jq -er .room_id)
admins=$(api "$MATRIX_URL/_matrix/client/v3/rooms/$(uri "$room")/joined_members" |
  jq -r --arg s ":$SERVER_NAME" '.joined | keys[] | select(startswith("@") and endswith($s)) | .[1:-($s | length)]' | sort)

protected=" $BOT $PROTECTED "
say() { # a command of the admin room
  jq -n --arg b "!admin $1" '{msgtype: "m.text", body: $b}' |
    api -X PUT -H 'Content-Type: application/json' -d @- \
      "$MATRIX_URL/_matrix/client/v3/rooms/$(uri "$room")/send/m.room.message/$(date +%s%N)-$RANDOM" > /dev/null
  echo "$1"
}

for u in $members; do
  [[ "$protected" == *" $u "* ]] && continue
  grep -qxF "$u" <<< "$admins" && continue
  # a user that never logged in has no account yet: it gets the right the minute after its first login
  api -o /dev/null "$MATRIX_URL/_matrix/client/v3/profile/$(uri "@$u:$SERVER_NAME")" 2> /dev/null || continue
  say "users make-user-admin $u"
done

for u in $admins; do
  [[ "$protected" == *" $u "* ]] && continue
  grep -qxF "$u" <<< "$members" && continue
  say "users revoke-admin $u"
done

# The default room: created by the bot while its alias is free, private (invite only, not in the room directory), encrypted, and
# with the history shared (a new member reads what was said before it joined). An existing room is left as it is.
alias="#$ROOM_ALIAS:$SERVER_NAME"
if ! default=$(api "$MATRIX_URL/_matrix/client/v3/directory/room/$(uri "$alias")" 2> /dev/null | jq -er .room_id); then
  default=$(jq -n --arg a "$ROOM_ALIAS" --arg n "$ROOM_NAME" '{room_alias_name: $a, name: $n, preset: "private_chat", visibility: "private",
      initial_state: [
        {type: "m.room.encryption", state_key: "", content: {algorithm: "m.megolm.v1.aes-sha2"}},
        {type: "m.room.history_visibility", state_key: "", content: {history_visibility: "shared"}}]}' |
    api -X POST -H 'Content-Type: application/json' -d @- "$MATRIX_URL/_matrix/client/v3/createRoom" | jq -er .room_id)
  echo "created $alias"
fi

# The members of `$USERS_GROUP` with an account and no membership event in the room (a user that left has one, and is not joined
# again) are invited by the bot, then joined by the admin room: the room is invite only, so tuwunel can not join them at their
# registration, and `force-join-room` refuses a room that is not public unless the user is invited.
known=$(api "$MATRIX_URL/_matrix/client/v3/rooms/$(uri "$default")/members" |
  jq -r --arg s ":$SERVER_NAME" '.chunk[] | select(.content.membership != "invite") | .state_key | select(startswith("@") and endswith($s)) | .[1:-($s | length)]' | sort)
everyone=$(jq -r --arg g "$USERS_GROUP" '.data.groups[] | select(.displayName == $g) | .users[].id' <<< "$groups" | sort)
for u in $everyone; do
  [[ "$protected" == *" $u "* ]] && continue
  grep -qxF "$u" <<< "$known" && continue
  api -o /dev/null "$MATRIX_URL/_matrix/client/v3/profile/$(uri "@$u:$SERVER_NAME")" 2> /dev/null || continue
  jq -n --arg u "@$u:$SERVER_NAME" '{user_id: $u}' |
    api -X POST -H 'Content-Type: application/json' -d @- "$MATRIX_URL/_matrix/client/v3/rooms/$(uri "$default")/invite" > /dev/null 2>&1 || true
  say "users force-join-room $u $default"
done
