#!/usr/bin/env bash
set -euo pipefail
# See the comment of `mailu-adminsync` in the values of the chart app-mailu.
# env: LLDAP_URL LLDAP_USERNAME LLDAP_PASSWORD ADMIN_GROUP MEMBER_GROUP API_URL API_TOKEN DOMAIN PROTECTED (separated by spaces)

# an error of lldap, or a missing group, stops here: nothing is changed
token=$(jq -n '{username: env.LLDAP_USERNAME, password: env.LLDAP_PASSWORD}' |
  curl -sS --fail --max-time 20 -H 'Content-Type: application/json' -d @- "$LLDAP_URL/auth/simple/login" | jq -er .token)
groups=$(jq -n '{query: "query { groups { displayName users { id } } }"}' |
  curl -sS --fail --max-time 20 -H 'Content-Type: application/json' -H "Authorization: Bearer $token" -d @- "$LLDAP_URL/api/graphql")
for g in "$ADMIN_GROUP" "$MEMBER_GROUP"; do
  jq -e --arg g "$g" '.data.groups | map(.displayName) | index($g) != null' <<< "$groups" > /dev/null
done
admins=$(jq -r --arg g "$ADMIN_GROUP" '.data.groups[] | select(.displayName == $g) | .users[].id' <<< "$groups")
members=$(jq -r --arg g "$MEMBER_GROUP" '.data.groups[] | select(.displayName == $g) | .users[].id' <<< "$groups")

api() { curl -sS --max-time 20 -H "Authorization: Bearer $API_TOKEN" "$@"; }
user=$(mktemp)
protected=" $PROTECTED "
for u in $members; do
  [[ "$protected" == *" $u "* ]] && continue
  email="$u@$DOMAIN"
  code=$(api -o "$user" -w '%{http_code}' "$API_URL/user/$email")
  case "$code" in
    200) ;;
    400|404) echo "$email: no account ($code)"; continue ;;
    *) echo "unexpected status $code for $email"; exit 1 ;;
  esac
  if grep -qxF "$u" <<< "$admins"; then want=true; else want=false; fi
  [ "$(jq -r '.global_admin' "$user")" = "$want" ] && continue
  api --fail -X PATCH -H 'Content-Type: application/json' -d "{\"global_admin\":$want}" "$API_URL/user/$email" > /dev/null
  echo "$email: global_admin=$want"
done
