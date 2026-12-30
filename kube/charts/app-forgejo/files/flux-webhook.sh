#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

hook_prefix=http://webhook-receiver.flux-system.svc.cluster.local/hook/
# A fragment identifies our hooks in Forgejo without changing the request URI Flux matches.
marker='#managed=forgejo-flux-webhook'
api_url="$FORGEJO_URL/api/v1/repos/$FORGEJO_REPOSITORY/hooks"

token=$(cat /webhook/token)
[[ -n "$token" ]] || fail "The generated Flux webhook token is empty"
digest=$(printf '%s' "$token" "$RECEIVER_NAME" "$RECEIVER_NAMESPACE" | sha256sum)
bare_url="$hook_prefix${digest%% *}"
hook_url="$bare_url$marker"

admin_user=$(cat /credentials/username)
admin_password=$(cat /credentials/password)
[[ -n "$admin_user" && -n "$admin_password" ]] || fail "The Forgejo admin credential is empty"
auth=$(printf '%s:%s' "$admin_user" "$admin_password" | base64 -w0)
api() {
  curl --silent --show-error --fail --max-time 15 \
    --header @<(printf 'Authorization: Basic %s\n' "$auth") \
    --header 'Content-Type: application/json' "$@"
}

managed='[]'
for ((page=1; ; page++)); do
  hooks=$(api "$api_url?limit=50&page=$page")
  count=$(jq -er 'if type == "array" then length else error("Expected a list of Forgejo hooks") end' <<< "$hooks")
  if (( count == 0 )); then break; fi
  if jq -e --arg url "$bare_url" 'any(.[]; .url == $url)' <<< "$hooks" >/dev/null; then
    fail "An unmanaged Forgejo hook already targets this Receiver; remove it to hand over to forgejo-flux-webhook"
  fi
  managed=$(jq -c --argjson previous "$managed" --arg prefix "$hook_prefix" --arg marker "$marker" '
    $previous + map(select(.url | startswith($prefix) and endswith($marker) and
      (ltrimstr($prefix) | rtrimstr($marker) | test("^[0-9a-f]{64}$"))))
  ' <<< "$hooks")
done

hook_id=$(jq -r --arg url "$hook_url" --arg branch "$GIT_BRANCH" '
  map(select(.url == $url and .type == "forgejo" and .content_type == "json" and
    .branch_filter == $branch and .events == ["push"] and .active)) | first | .id // empty
' <<< "$managed")
if [[ -z "$hook_id" ]]; then
  # Forgejo v15 cannot PATCH the signing secret. Create the replacement before deleting a stale hook.
  hook_id=$(printf '%s' "$token" | jq -Rs --arg url "$hook_url" --arg branch "$GIT_BRANCH" '
    {type: "forgejo", active: true, events: ["push"], branch_filter: $branch,
     config: {url: $url, content_type: "json", secret: .}}
  ' | api --data-binary @- "$api_url" | jq -er '.id | select(type == "number" and . > 0)') ||
    fail "Could not create the Forgejo webhook"
  echo "Registered the Forgejo webhook"
fi

stale_ids=$(jq -r --argjson keep "$hook_id" '.[] | select(.id != $keep) | .id' <<< "$managed")
for stale_id in $stale_ids; do
  [[ "$stale_id" =~ ^[0-9]+$ ]] || fail "Forgejo returned an invalid webhook ID"
  status=$(api -X DELETE -o /dev/null -w '%{http_code}' "$api_url/$stale_id")
  [[ "$status" == 204 ]] || fail "Unexpected response removing a stale managed Forgejo webhook: $status"
  echo "Removed a stale managed Forgejo webhook"
done
