#!/usr/bin/env bash
# See the header of the values of the chart app-cnpg.
set -uo pipefail

MIN_AGE=${MIN_AGE:-1200} # seconds a replica has to be unready (or ready and not streaming) before it is cloned again
DRY_RUN=${DRY_RUN:-false}
LOST_WAL='has already been removed'
# the replica streams through its replication slot, and the slot is `lost` (the primary kept more WAL than `max_slot_wal_keep_size`
# for it): postgres of the replica loops on `can no longer access replication slot`, the same as a lost WAL
LOST_SLOT='can no longer access replication slot'
# pg_rewind of the instance manager, when the replica was a primary that wrote past the point where the new primary forked off
DIVERGED='could not find common ancestor of the source and target cluster'
# the same, when the timelines are found to have diverged but the WAL before the fork point is not there (`could not restore file`,
# so the archive did not have it either): pg_rewind can not run, and fails on each attempt of the instance manager
REWIND_NO_WAL='pg_rewind: error: could not find previous WAL record'
# crash recovery of the replica (started by pg_rewind) panics on a replication slot file half written by an unclean shutdown
CORRUPT_SLOT='replication slot file .* has wrong magic number'
# crash recovery of the replica panics when the checkpoint record of its own WAL is unreadable (the end of the WAL written before an
# unclean shutdown of the volume is lost or garbage): `could not locate a valid checkpoint record` (PANIC), or `could not locate required
# checkpoint record` (FATAL, `invalid xl_info in checkpoint record`) when the replica restarts in a backup recovery
CORRUPT_WAL='could not locate (a valid|required) checkpoint record'
# the instance manager refuses to start postgres when the volume has no free space for the WAL (the volume was filled by the
# WAL kept for a replica that lagged, with `wal_keep_size` or a replication slot too big for it)
NO_WAL_SPACE='no free disk space for WALs'
# the walreceiver of a replica is streaming (logged once START_REPLICATION is accepted by the primary)
STREAMING='started streaming WAL from primary'

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

now=$(date +%s)
repaired=" "
candidates=$(kubectl get pods -A -l cnpg.io/podRole=instance -o json | jq -r --argjson now "$now" --argjson min "$MIN_AGE" '
  .items[]
  | select((.metadata.labels["cnpg.io/instanceRole"] // .metadata.labels.role) == "replica")
  | select(.metadata.deletionTimestamp == null)
  | ([.status.conditions[]? | select(.type == "Ready")][0]) as $ready
  | ([.metadata.creationTimestamp, $ready.lastTransitionTime] | map(select(. != null) | fromdateiso8601) | max) as $since
  | select($now - $since >= $min)
  | [.metadata.namespace, .metadata.name, .metadata.labels["cnpg.io/cluster"], ($now - $since), ($ready.status == "True")] | @tsv') || exit 1

if [ -z "$candidates" ]; then
  log "no replica older than ${MIN_AGE}s in its state"
  exit 0
fi

while IFS=$'\t' read -r ns pod cluster age is_ready; do
  id="$ns/$cluster"
  if [ "$is_ready" = true ]; then state="ready for ${age}s"; else state="unready for ${age}s"; fi
  ctx="$ns/$pod ($state)"
  case "$repaired" in *" $id "*) log "$ctx: another instance of $id was cloned again by this run, next time"; continue;; esac

  cluster_json=$(kubectl -n "$ns" get clusters.postgresql.cnpg.io "$cluster" -o json) || { log "$ctx: cluster $cluster not found"; continue; }
  if [ "$(jq -r '.metadata.annotations["cnpg.bcl.tf/replica-repair"] // ""' <<<"$cluster_json")" = false ]; then
    log "$ctx: disabled by the annotation of the cluster"; continue
  fi
  primary=$(jq -r '.status.currentPrimary // ""' <<<"$cluster_json")
  if [ -z "$primary" ] || [ "$primary" = "$pod" ]; then
    log "$ctx: no other primary ($primary)"; continue
  fi
  primary_ready=$(kubectl -n "$ns" get pod "$primary" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if [ "$primary_ready" != True ]; then
    log "$ctx: the primary $primary is not ready, nothing is deleted without a healthy copy"; continue
  fi

  # not piped to `grep -q`: it exits first, and pipefail fails
  if [ "$is_ready" = true ]; then
    # A ready replica serves reads, so it is only broken when it does not stream: a lost WAL or slot in the last MIN_AGE
    # seconds with no streaming started after the last of them. Postgres only starts after the other errors, so they are not looked for.
    pg_log=$(kubectl -n "$ns" logs "$pod" -c postgres --since="${MIN_AGE}s" 2>/dev/null)
    last_lost=$(grep -nE "$LOST_WAL|$LOST_SLOT" <<<"$pg_log" | tail -n1 | cut -d: -f1)
    last_streaming=$(grep -n "$STREAMING" <<<"$pg_log" | tail -n1 | cut -d: -f1)
    if [ -z "$last_lost" ] || [ "${last_streaming:-0}" -gt "$last_lost" ]; then
      log "$ctx: ready, and no lost WAL or slot without streaming after it in its log, not a reason to clone it again"; continue
    fi
  else
    pg_log=$(kubectl -n "$ns" logs "$pod" -c postgres --tail=3000 2>/dev/null)
  fi
  if [ "$is_ready" = true ]; then
    reason="it is ready but does not stream anymore, the WAL it needs was removed from the primary"
    if jq -e '(.spec.backup.barmanObjectStore != null) or ([.spec.plugins[]? | select(.isWALArchiver == true)] | length > 0)' <<<"$cluster_json" >/dev/null; then
      log "$ctx: the cluster has a WAL archive, the replica can recover from it"; continue
    fi
  elif grep -q "$DIVERGED" <<<"$pg_log"; then
    # the WAL archive does not help: the data of the replica is not a prefix of the history of the primary
    reason="its data diverged from the primary (pg_rewind finds no common ancestor of the timelines)"
  elif grep -q "$REWIND_NO_WAL" <<<"$pg_log"; then
    # the archive was already tried by pg_rewind (`could not restore file`): the WAL of the fork point is lost
    reason="its data diverged from the primary and pg_rewind can not find the WAL of the fork point"
  elif grep -q "$CORRUPT_SLOT" <<<"$pg_log"; then
    # local files of the replica: the WAL archive does not help, postgres panics before it replays anything
    reason="a replication slot file of its data directory is corrupted (postgres panics in crash recovery)"
  elif grep -qE "$CORRUPT_WAL" <<<"$pg_log"; then
    # also local: the checkpoint record is read from the WAL of the replica itself, the archive is not used to find it
    reason="the checkpoint record of its own WAL is unreadable (postgres panics in crash recovery)"
  elif grep -q "$NO_WAL_SPACE" <<<"$pg_log"; then
    # the volume of the replica itself is full: the WAL archive does not free it, only a new volume does
    reason="its volume has no free space for the WAL (the instance manager does not start postgres)"
  elif grep -q "$LOST_WAL" <<<"$pg_log" || grep -q "$LOST_SLOT" <<<"$pg_log"; then
    if jq -e '(.spec.backup.barmanObjectStore != null) or ([.spec.plugins[]? | select(.isWALArchiver == true)] | length > 0)' <<<"$cluster_json" >/dev/null; then
      log "$ctx: the cluster has a WAL archive, the replica can recover from it"; continue
    fi
    reason="the WAL it needs was removed from the primary"
  else
    log "$ctx: neither a lost WAL or slot, a diverged timeline, a corrupted slot or WAL nor a full WAL volume in its log, not a reason to clone it again"; continue
  fi

  if [ "$DRY_RUN" = true ]; then
    log "$ctx: DRY RUN, would clone again from $primary (delete the PVCs and the pod): $reason"; continue
  fi
  log "$ctx: $reason, cloning it again from the primary $primary (delete the PVCs and the pod)"
  kubectl -n "$ns" delete pvc -l "cnpg.io/cluster=$cluster,cnpg.io/instanceName=$pod" --wait=false || continue
  kubectl -n "$ns" delete pod "$pod" --wait=false || continue
  repaired="$repaired$id "
  kubectl create -f - <<EOF || true
apiVersion: v1
kind: Event
metadata:
  generateName: replica-repair-
  namespace: $ns
type: Warning
reason: ReplicaRecloned
message: "$pod was cloned again from $primary: $reason ($state)"
involvedObject: {apiVersion: postgresql.cnpg.io/v1, kind: Cluster, name: $cluster, namespace: $ns}
source: {component: replica-repair}
EOF
done <<<"$candidates"
