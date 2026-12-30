#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

managed_by=forgejo-flux-source
repo_url="$FORGEJO_URL/api/v1/repos/$FORGEJO_REPOSITORY"

admin_user=$(cat /credentials/username)
admin_password=$(cat /credentials/password)
[[ -n "$admin_user" && -n "$admin_password" ]] || fail "The Forgejo admin credential is empty"
auth=$(printf '%s:%s' "$admin_user" "$admin_password" | base64 -w0)
api() {
  curl --silent --show-error --fail --max-time 15 \
    --header @<(printf 'Authorization: Basic %s\n' "$auth") \
    --header 'Content-Type: application/json' "$@"
}
# Every page of a Forgejo list, as one array
api_list() {
  local all='[]' page items
  for ((page=1; ; page++)); do
    items=$(api "$1?limit=50&page=$page")
    jq -e 'type == "array"' <<< "$items" >/dev/null || fail "Expected a list from Forgejo"
    if [[ $(jq length <<< "$items") == 0 ]]; then break; fi
    all=$(jq -c --argjson previous "$all" '$previous + .' <<< "$items")
  done
  printf '%s' "$all"
}

sa=/var/run/secrets/kubernetes.io/serviceaccount
kube() {
  curl --silent --show-error --max-time 15 --cacert "$sa/ca.crt" \
    --header @<(printf 'Authorization: Bearer %s\n' "$(cat "$sa/token")") \
    --header 'Content-Type: application/json' --write-out '\n%{http_code}' "$@"
}
secrets_url="https://kubernetes.default.svc/api/v1/namespaces/$SOURCE_NAMESPACE/secrets"

### The Secret of the GitRepository: the deploy key and the host key of forgejo-ssh, kept from the first run
scanned_hosts=$(cat /work/known_hosts)
[[ -n "$scanned_hosts" ]] || fail "Could not read the host key of forgejo-ssh"

response=$(kube "$secrets_url/$SOURCE_SECRET")
code=${response##*$'\n'}
body=${response%$'\n'*}
case "$code" in
  404)
    response=$(jq -n --arg name "$SOURCE_SECRET" --arg namespace "$SOURCE_NAMESPACE" --arg managedBy "$managed_by" \
        --rawfile identity /work/identity --rawfile publicKey /work/identity.pub --rawfile knownHosts /work/known_hosts '
      {apiVersion: "v1", kind: "Secret", type: "Opaque",
       metadata: {name: $name, namespace: $namespace, labels: {"app.kubernetes.io/managed-by": $managedBy}},
       data: {identity: ($identity | @base64), "identity.pub": ($publicKey | @base64), known_hosts: ($knownHosts | @base64)}}
    ' | kube --request POST --data-binary @- "$secrets_url")
    [[ "${response##*$'\n'}" == 201 ]] || fail "Could not create the Secret $SOURCE_NAMESPACE/$SOURCE_SECRET: ${response##*$'\n'}"
    public_key=$(cat /work/identity.pub)
    echo "Created the Secret $SOURCE_NAMESPACE/$SOURCE_SECRET"
    ;;
  200)
    [[ $(jq -r '.metadata.labels["app.kubernetes.io/managed-by"] // empty' <<< "$body") == "$managed_by" ]] ||
      fail "The Secret $SOURCE_NAMESPACE/$SOURCE_SECRET is not managed by $managed_by"
    public_key=$(jq -r '.data["identity.pub"] // empty | @base64d' <<< "$body")
    known_hosts=$(jq -r '.data.known_hosts // empty | @base64d' <<< "$body")
    [[ -n "$public_key" && -n $(jq -r '.data.identity // empty' <<< "$body") ]] ||
      fail "The Secret $SOURCE_NAMESPACE/$SOURCE_SECRET has no key: delete it to generate a new one"
    [[ "$known_hosts" == "$scanned_hosts" ]] ||
      fail "The host key of forgejo-ssh changed: delete the Secret $SOURCE_NAMESPACE/$SOURCE_SECRET to trust the new one"
    ;;
  *) fail "Could not read the Secret $SOURCE_NAMESPACE/$SOURCE_SECRET: $code" ;;
esac

### The read-only deploy key. Forgejo wants unique titles per repository: the title holds the hash of the key.
public_key=$(awk '{print $1 " " $2}' <<< "$public_key")
key_title="$managed_by-$(printf '%s' "$public_key" | sha256sum | cut -c1-12)"
keys=$(api_list "$repo_url/keys")
if jq -e --arg key "$public_key" --arg prefix "$managed_by-" '
    any(.[]; (.key | split(" ")[0:2] | join(" ")) == $key and (.title | startswith($prefix) | not))' <<< "$keys" >/dev/null; then
  fail "An unmanaged deploy key of $FORGEJO_REPOSITORY is the key of the Secret"
fi
key_id=$(jq -r --arg key "$public_key" --arg title "$key_title" '
  map(select(.title == $title and .read_only and (.key | split(" ")[0:2] | join(" ")) == $key)) | first | .id // empty
' <<< "$keys")
if [[ -z "$key_id" ]]; then
  key_id=$(jq -n --arg title "$key_title" --arg key "$public_key" '{title: $title, key: $key, read_only: true}' |
    api --data-binary @- "$repo_url/keys" | jq -er '.id | select(type == "number" and . > 0)') ||
    fail "Could not create the deploy key"
  echo "Registered the deploy key"
fi
for stale_id in $(jq -r --argjson keep "$key_id" --arg prefix "$managed_by-" '
    .[] | select(.id != $keep and (.title | startswith($prefix))) | .id' <<< "$keys"); do
  [[ "$stale_id" =~ ^[0-9]+$ ]] || fail "Forgejo returned an invalid deploy key ID"
  status=$(api -X DELETE -o /dev/null -w '%{http_code}' "$repo_url/keys/$stale_id")
  [[ "$status" == 204 ]] || fail "Unexpected response removing a stale managed deploy key: $status"
  echo "Removed a stale managed deploy key"
done

### The push hook, to the Receiver
hook_prefix=http://webhook-receiver.flux-system.svc.cluster.local/hook/
# A fragment identifies our hooks in Forgejo without changing the request URI Flux matches.
marker="#managed=$managed_by"

token=$(cat /webhook/token)
[[ -n "$token" ]] || fail "The generated Flux webhook token is empty"
digest=$(printf '%s' "$token" "$RECEIVER_NAME" "$RECEIVER_NAMESPACE" | sha256sum)
bare_url="$hook_prefix${digest%% *}"
hook_url="$bare_url$marker"

hooks=$(api_list "$repo_url/hooks")
if jq -e --arg url "$bare_url" 'any(.[]; .url == $url)' <<< "$hooks" >/dev/null; then
  fail "An unmanaged Forgejo hook already targets this Receiver; remove it to hand over to $managed_by"
fi
managed=$(jq -c --arg prefix "$hook_prefix" --arg marker "$marker" '
  map(select(.url | startswith($prefix) and endswith($marker) and
    (ltrimstr($prefix) | rtrimstr($marker) | test("^[0-9a-f]{64}$"))))
' <<< "$hooks")

hook_id=$(jq -r --arg url "$hook_url" --arg branch "$GIT_BRANCH" '
  map(select(.url == $url and .type == "forgejo" and .content_type == "json" and
    .branch_filter == $branch and .events == ["push"] and .active)) | first | .id // empty
' <<< "$managed")
if [[ -z "$hook_id" ]]; then
  # Forgejo v15 cannot PATCH the signing secret. Create the replacement before deleting a stale hook.
  hook_id=$(printf '%s' "$token" | jq -Rs --arg url "$hook_url" --arg branch "$GIT_BRANCH" '
    {type: "forgejo", active: true, events: ["push"], branch_filter: $branch,
     config: {url: $url, content_type: "json", secret: .}}
  ' | api --data-binary @- "$repo_url/hooks" | jq -er '.id | select(type == "number" and . > 0)') ||
    fail "Could not create the Forgejo webhook"
  echo "Registered the Forgejo webhook"
fi

for stale_id in $(jq -r --argjson keep "$hook_id" '.[] | select(.id != $keep) | .id' <<< "$managed"); do
  [[ "$stale_id" =~ ^[0-9]+$ ]] || fail "Forgejo returned an invalid webhook ID"
  status=$(api -X DELETE -o /dev/null -w '%{http_code}' "$repo_url/hooks/$stale_id")
  [[ "$status" == 204 ]] || fail "Unexpected response removing a stale managed Forgejo webhook: $status"
  echo "Removed a stale managed Forgejo webhook"
done
