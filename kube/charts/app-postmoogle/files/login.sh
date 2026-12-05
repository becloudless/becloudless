#!/usr/bin/env bash
set -euo pipefail
# The access token of the bot: the login of an application service with its token (the user is in its namespace, tuwunel creates it).
# The device is always the same one, so the keys of its encryption in the database stay valid, and the token of the last start
# is the only one. The bot reads it in `.env` of its working directory (the file loaded by its environment library: the image has no shell).
# env: HOMESERVER AS_TOKEN USERNAME DEVICE_ID
token=$(jq -n --arg user "$USERNAME" --arg device "$DEVICE_ID" \
  '{type: "m.login.application_service", identifier: {type: "m.id.user", user: $user}, device_id: $device}' |
  curl -sS --fail-with-body --max-time 20 -H "Authorization: Bearer $AS_TOKEN" -H 'Content-Type: application/json' -d @- \
    "$HOMESERVER/_matrix/client/v3/login" | jq -er .access_token)
umask 077
printf 'POSTMOOGLE_TOKEN=%s\n' "$token" > /work/.env
