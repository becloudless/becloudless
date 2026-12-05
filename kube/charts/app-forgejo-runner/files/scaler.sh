#!/usr/bin/env bash
set -euo pipefail
# See the comment at the top of the values of the chart app-forgejo-runner.
# env: FORGEJO_URL ADMIN_USER ADMIN_PASSWORD LABELS NAMESPACE MAX_RUNNERS POLL_INTERVAL
# A failed command ends the script: the container is restarted by Kubernetes.

auth=$(mktemp)
printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$ADMIN_USER" "$ADMIN_PASSWORD" | base64 -w0)" > "$auth"
api() { curl -sS --fail --max-time 20 -H "@$auth" -H 'Content-Type: application/json' "$@"; }
kube() { kubectl -n "$NAMESPACE" "$@"; }
log() { echo "$(date -u +%T) $*"; }

# the name of the Job, of its secret and of the runner of a job of Forgejo: the handle identifies one attempt of the job
runner_name() { printf 'forgejo-runner-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-12)"; }

# registers an ephemeral runner, and starts the Job that runs `one-job` for this handle with its identity
create_runner() { # handle, name
  local handle=$1 name=$2 runner uid
  runner=$(jq -n --arg name "$name" --arg handle "$handle" '{name: $name, description: ("job " + $handle), ephemeral: true}' |
    api -d @- "$FORGEJO_URL/api/v1/admin/actions/runners")
  jq -n --arg name "$name" --arg uuid "$(jq -er .uuid <<< "$runner")" --arg token "$(jq -er .token <<< "$runner")" \
    '{apiVersion: "v1", kind: "Secret", metadata: {name: $name, labels: {"runner.bcl.tf/runner": "true"}}, stringData: {uuid: $uuid, token: $token}}' |
    kube apply -f - > /dev/null
  uid=$(kube get cronjob forgejo-runner -o json | jq --arg name "$name" --arg handle "$handle" '
    {apiVersion: "batch/v1", kind: "Job",
     metadata: {name: $name, labels: {"runner.bcl.tf/job": "true"}, annotations: {"runner.bcl.tf/handle": $handle}},
     spec: (.spec.jobTemplate.spec
       | .template.spec.containers |= map(if .name == "runner" then .env = ((.env // []) + [{name: "HANDLE", value: $handle}]) else . end)
       | .template.spec.volumes |= map(if .name == "runner" then .secret.secretName = $name else . end))}' |
    kube create -f - -o jsonpath='{.metadata.uid}')
  # the secret goes with the Job
  jq -n --arg name "$name" --arg uid "$uid" '{metadata: {ownerReferences: [{apiVersion: "batch/v1", kind: "Job", name: $name, uid: $uid}]}}' |
    kube patch secret "$name" --type merge --patch-file /dev/stdin > /dev/null
}

reconcile() {
  local waiting jobs active handle name state
  # `null` when no job waits
  waiting=$(api "$FORGEJO_URL/api/v1/admin/actions/runners/jobs?labels=$LABELS" | jq -r '.[]? | select(.status == "waiting") | .handle')
  jobs=$(kube get jobs -l runner.bcl.tf/job=true -o json)
  active=$(jq '[.items[] | select((.status.succeeded // 0) == 0 and (.status.failed // 0) == 0)] | length' <<< "$jobs")
  for handle in $waiting; do
    name=$(runner_name "$handle")
    # a Job that failed (the node, the daemon) is replaced after a while: its logs are kept for that time
    state=$(jq -r --arg name "$name" '.items[] | select(.metadata.name == $name) |
      if (.status.failed // 0) > 0 then (if (now - (.metadata.creationTimestamp | fromdate)) > 120 then "replace" else "failed" end)
      else "started" end' <<< "$jobs")
    case "$state" in
      "")
        if [ "$active" -ge "$MAX_RUNNERS" ]; then log "$MAX_RUNNERS runners are running, the job $handle waits"; break; fi
        log "job $handle: starting $name"
        create_runner "$handle" "$name"
        active=$((active + 1)) ;;
      replace)
        log "job $handle: $name failed, deleting it to start another one"
        kube delete job "$name" --wait=false > /dev/null ;;
    esac
  done
}

# the objects left by a scaler that stopped in the middle: a secret without its Job, and an ephemeral runner never used (Forgejo
# removes the runner that ran its job) without its Job
garbage_collect() {
  local names name page runners orphans id
  names=$(kube get jobs -l runner.bcl.tf/job=true -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  for name in $(kube get secrets -l runner.bcl.tf/runner=true -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
    if ! grep -qx "$name" <<< "$names"; then
      log "the secret $name has no Job, deleting it"
      kube delete secret "$name" > /dev/null
    fi
  done
  orphans=""
  page=1
  while :; do
    runners=$(api "$FORGEJO_URL/api/v1/admin/actions/runners?limit=50&page=$page")
    [ "$(jq length <<< "$runners")" -gt 0 ] || break
    orphans+=$(jq -r '.[] | select(.ephemeral and (.name | startswith("forgejo-runner-"))) | "\(.id) \(.name)"' <<< "$runners")$'\n'
    page=$((page + 1))
  done
  while read -r id name; do
    [ -n "$id" ] || continue
    if ! grep -qx "$name" <<< "$names"; then
      log "the runner $name has no Job, deleting it"
      api -X DELETE "$FORGEJO_URL/api/v1/admin/actions/runners/$id" > /dev/null
    fi
  done <<< "$orphans"
}

cycle=0
while true; do
  reconcile
  cycle=$((cycle + 1))
  if [ $((cycle % 12)) -eq 0 ]; then garbage_collect; fi
  sleep "$POLL_INTERVAL"
done
