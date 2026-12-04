#!/usr/bin/env bash
set -euo pipefail
# Prepares the configuration of matrix-alertmanager-receiver (see the top of the values of the chart app-alertmanager-matrix).
# env: HOMESERVER SERVER_NAME AS_TOKEN USERNAME DEVICE_ID ROOM_ALIAS ROOM_NAME USERS (localparts, separated by spaces)

uri() { jq -rn --arg v "$1" '$v|@uri'; }
as() { curl -sS --fail-with-body --max-time 20 -H "Authorization: Bearer $AS_TOKEN" "$@"; }

# The room of the alerts: created by the bot while its alias is free (an appservice only creates the aliases of its namespace, and the token
# of the registration acts as the bot), private (invite only, not in the room directory) and NOT encrypted: the receiver can not send encrypted
# messages. An existing room is left as it is.
alias="#$ROOM_ALIAS:$SERVER_NAME"
if ! room=$(as "$HOMESERVER/_matrix/client/v3/directory/room/$(uri "$alias")" 2> /dev/null | jq -er .room_id); then
  room=$(jq -n --arg a "$ROOM_ALIAS" --arg n "$ROOM_NAME" '{room_alias_name: $a, name: $n, preset: "private_chat", visibility: "private"}' |
    as -X POST -H 'Content-Type: application/json' -d @- "$HOMESERVER/_matrix/client/v3/createRoom" | jq -er .room_id)
  echo "created $alias"
fi

# The users with no membership event in the room (a user that left has one, and is not invited again) are invited. A user that never logged in
# has no account yet: it is invited at the next start.
known=$(as "$HOMESERVER/_matrix/client/v3/rooms/$(uri "$room")/members" | jq -r '.chunk[].state_key')
for u in $USERS; do
  user="@$u:$SERVER_NAME"
  grep -qxF "$user" <<< "$known" && continue
  jq -n --arg u "$user" '{user_id: $u}' |
    as -X POST -H 'Content-Type: application/json' -d @- "$HOMESERVER/_matrix/client/v3/rooms/$(uri "$room")/invite" > /dev/null ||
    echo "could not invite $user"
done

# The access token of the bot: the login of an application service with its token (the user is in its namespace, tuwunel creates it). The device
# is always the same one, so the token of the last start is the only one.
token=$(jq -n --arg user "$USERNAME" --arg device "$DEVICE_ID" \
  '{type: "m.login.application_service", identifier: {type: "m.id.user", user: $user}, device_id: $device}' |
  as -X POST -H 'Content-Type: application/json' -d @- "$HOMESERVER/_matrix/client/v3/login" | jq -er .access_token)

# The configuration of the receiver: the file of the chart, with the user, the token and the room (`room` is the name in the URL of the webhook).
umask 077
USER_ID="@$USERNAME:$SERVER_NAME" TOKEN="$token" ROOM="$room" yq \
  '.matrix.user-id = strenv(USER_ID) | .matrix.access-token = strenv(TOKEN) | .matrix.room-mapping.room = strenv(ROOM)' \
  /config/config.yaml > /work/config.yaml
