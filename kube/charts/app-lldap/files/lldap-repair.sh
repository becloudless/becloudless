#!/usr/bin/env bash
# See the comment of `lldap-repair` in the values of the chart app-lldap.
set -uo pipefail

NAMESPACE=${NAMESPACE:-lldap}
DEPLOYMENT=${DEPLOYMENT:-lldap}
WINDOW=${WINDOW:-300}        # seconds of log of the first check
MIN_ERRORS=${MIN_ERRORS:-10} # lines with the error in the window: less is not a stuck pool (a failover of the database makes a few)
RECHECK=${RECHECK:-60}       # seconds between the two checks: the errors have to go on
MIN_AGE=${MIN_AGE:-600}      # seconds: a pod younger than that is not restarted, the database may just be down
DRY_RUN=${DRY_RUN:-false}
POOL_ERROR='Connection pool timed out'

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# The label selector of the pods of lldap.
pod_selector() {
  kubectl -n "$NAMESPACE" get deploy "$DEPLOYMENT" -o json \
    | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")'
}

# The number of lines of the log of all the pods of lldap of the last `$1` seconds with the error of the pool
# (`logs deploy/...` only reads one pod).
pool_errors() {
  local out
  out=$(kubectl -n "$NAMESPACE" logs -l "$selector" --since="${1}s" --tail=-1 --max-log-requests=20 2>&1) || return 1
  grep -c "$POOL_ERROR" <<<"$out" || true
}

# The age in seconds of the youngest running container of lldap, empty when none is running.
youngest_age() {
  kubectl -n "$NAMESPACE" get pods -l "$selector" -o json \
    | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | .status.containerStatuses[]?
        | .state.running.startedAt // empty | (now - fromdateiso8601)] | min // empty | floor'
}

selector=$(pod_selector) || { log "cannot read the deployment $DEPLOYMENT"; exit 1; }
age=$(youngest_age) || { log "cannot read the pods of $DEPLOYMENT"; exit 1; }
if [ -z "$age" ]; then
  log "no running pod of $DEPLOYMENT"
  exit 0
fi
if [ "$age" -lt "$MIN_AGE" ]; then
  log "$DEPLOYMENT runs for ${age}s only, less than ${MIN_AGE}s: not checked"
  exit 0
fi

errors=$(pool_errors "$WINDOW") || { log "cannot read the log of $DEPLOYMENT"; exit 1; }
if [ "$errors" -lt "$MIN_ERRORS" ]; then
  log "$errors lines with the error of the pool in the last ${WINDOW}s, less than $MIN_ERRORS: ok"
  exit 0
fi
log "$errors lines with the error of the pool in the last ${WINDOW}s, checking again in ${RECHECK}s"

sleep "$RECHECK"
errors=$(pool_errors "$RECHECK") || { log "cannot read the log of $DEPLOYMENT"; exit 1; }
if [ "$errors" -eq 0 ]; then
  log "no error of the pool in the last ${RECHECK}s: recovered"
  exit 0
fi

ctx="deployment $DEPLOYMENT"
if [ "$DRY_RUN" = true ]; then
  log "$ctx: $errors lines with the error of the pool in the last ${RECHECK}s, DRY RUN, would restart it"
  exit 0
fi
log "$ctx: $errors lines with the error of the pool in the last ${RECHECK}s, the pool is stuck, restarting it"
if ! kubectl -n "$NAMESPACE" rollout restart "deploy/$DEPLOYMENT"; then
  log "$ctx: cannot restart it"
  exit 1
fi
kubectl create -f - <<EOF || true
apiVersion: v1
kind: Event
metadata:
  generateName: lldap-repair-
  namespace: $NAMESPACE
type: Warning
reason: LldapRestarted
message: "lldap was restarted: its pool of connections to the database was stuck ($errors lines with the error in the log of the last ${RECHECK}s), the connections are dead since the database was restarted"
involvedObject: {apiVersion: apps/v1, kind: Deployment, name: $DEPLOYMENT, namespace: $NAMESPACE}
source: {component: lldap-repair}
EOF
