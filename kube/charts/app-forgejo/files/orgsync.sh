#!/usr/bin/env bash
set -euo pipefail
# See the comment of `forgejo-orgsync` in the values of the chart app-forgejo.
# env: FORGEJO_URL ADMIN_USER ADMIN_PASSWORD ORG OWNERS MEMBERS (separated by spaces)

hdr=$(mktemp)
printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$ADMIN_USER" "$ADMIN_PASSWORD" | base64 -w0)" > "$hdr"
api() { curl -sS --max-time 20 -H "@$hdr" -H 'Content-Type: application/json' "$@"; }
code() { api -o /dev/null -w '%{http_code}' "$@"; }

# the organization, created owned by the admin
c=$(code "$FORGEJO_URL/api/v1/orgs/$ORG")
case "$c" in
  200) ;;
  404) jq -n --arg o "$ORG" '{username: $o, visibility: "private"}' | api --fail -d @- "$FORGEJO_URL/api/v1/orgs" > /dev/null
       echo "organization $ORG created" ;;
  *) echo "unexpected status $c for the organization $ORG"; exit 1 ;;
esac

# the teams: `Owners` is made with the organization, `Members` is ours
teams=$(api --fail "$FORGEJO_URL/api/v1/orgs/$ORG/teams")
team_id() { jq -r --arg n "$1" '.[] | select(.name == $n) | .id' <<< "$teams"; }
owners_id=$(team_id Owners)
members_id=$(team_id Members)
if [ -z "$members_id" ]; then
  members_id=$(jq -n '{name: "Members", description: "the members of the organization", permission: "write", includes_all_repositories: true, can_create_org_repo: false,
      units_map: {"repo.code": "write", "repo.issues": "write", "repo.pulls": "write", "repo.releases": "write", "repo.wiki": "write", "repo.projects": "write", "repo.packages": "write", "repo.actions": "write"}}' |
    api --fail -d @- "$FORGEJO_URL/api/v1/orgs/$ORG/teams" | jq -er .id)
  echo "team Members created"
fi
[ -n "$owners_id" ]

# a user with no account yet (never logged in) waits: it is added by the run after its first login
add() { # team id, user
  local c
  c=$(code "$FORGEJO_URL/api/v1/users/$2")
  case "$c" in
    200) ;;
    404) echo "$2: no account yet"; return 0 ;;
    *) echo "unexpected status $c for the user $2"; exit 1 ;;
  esac
  c=$(code "$FORGEJO_URL/api/v1/teams/$1/members/$2")
  case "$c" in
    200) return 0 ;;
    404) api --fail -X PUT "$FORGEJO_URL/api/v1/teams/$1/members/$2" > /dev/null
         echo "$2 added to the team $1" ;;
    *) echo "unexpected status $c for the member $2"; exit 1 ;;
  esac
}
for u in $OWNERS; do add "$owners_id" "$u"; done
for u in $MEMBERS; do add "$members_id" "$u"; done
