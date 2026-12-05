#!/usr/bin/env bash
# See the header of the values of the chart app-longhorn.
set -uo pipefail

NAMESPACE=${NAMESPACE:-longhorn-system}
REPLICAS=${REPLICAS:-} # JSON object: the number of replicas by StorageClass or by volume name
DRY_RUN=${DRY_RUN:-false}

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# <volume> <reason> <message>: an event on the Longhorn volume
event() {
  kubectl create -f - <<EOF || true
apiVersion: v1
kind: Event
metadata:
  generateName: volume-replicas-
  namespace: $NAMESPACE
type: Normal
reason: $2
message: "$3"
involvedObject: {apiVersion: longhorn.io/v1beta2, kind: Volume, name: $1, namespace: $NAMESPACE}
source: {component: volume-replicas}
EOF
}

[ -n "$REPLICAS" ] || REPLICAS='{}'
if ! jq -e 'type == "object" and all(.[]; type == "number" and . >= 1 and . == floor)' <<<"$REPLICAS" >/dev/null; then
  log "volumeReplicas must be an object of integers >= 1, by StorageClass or by volume name: $REPLICAS"
  exit 1
fi
if [ "$(jq length <<<"$REPLICAS")" -eq 0 ]; then
  log "no number of replicas configured, nothing to do"
  exit 0
fi

volumes=$(kubectl -n "$NAMESPACE" get volumes.longhorn.io -o json) || { log "cannot list the volumes"; exit 1; }
pvs=$(kubectl get persistentvolumes -o json) || { log "cannot list the persistent volumes"; exit 1; }

# One line for each volume that has not the wanted number of replicas: `<volume> <StorageClass> <current> <wanted> <robustness>`
# (tab separated, `-` for a volume without StorageClass: `read` would drop an empty field). The name of the volume wins over
# its StorageClass, the volumes of the other classes are not listed.
# (the PVs go through a file descriptor: as an argument of jq (`--argjson`) they hit the limit of the size of an argument, 128 KiB,
# on a cluster with many volumes: "Argument list too long")
changes=$(jq -r --argjson want "$REPLICAS" --slurpfile pvs <(printf '%s' "$pvs") '
  ($pvs[0].items | map({key: .metadata.name, value: (.spec.storageClassName // "")}) | from_entries) as $class
  | .items[]
  | select(.metadata.deletionTimestamp == null)
  | .metadata.name as $name
  | (.status.kubernetesStatus.pvName // "") as $pv
  | ($class[if $pv != "" then $pv else $name end] // "") as $sc
  | ($want[$name] // $want[$sc]) as $n
  | select($n != null and .spec.numberOfReplicas != $n)
  | [$name, (if $sc == "" then "-" else $sc end), .spec.numberOfReplicas, $n, (.status.robustness // "")] | @tsv' <<<"$volumes" | sort) || { log "cannot compute the changes"; exit 1; }
if [ -z "$changes" ]; then
  log "the volumes have the wanted number of replicas"
  exit 0
fi
log "volumes to change (volume, StorageClass, current, wanted, robustness):"
echo "$changes"

# a replica is added when no volume is degraded, then the volume that got it is: one rebuild at a time
degraded=$(jq '[.items[] | select(.status.robustness == "degraded")] | length' <<<"$volumes")

status=0
while IFS=$'\t' read -r volume class current wanted robustness; do
  ctx="volume $volume (StorageClass '$class'): $current -> $wanted replicas"
  if [ "$robustness" = faulted ]; then
    log "$ctx: the volume is faulted, skipped"
    continue
  fi
  if [ "$wanted" -gt "$current" ] && [ "$degraded" -gt 0 ]; then
    log "$ctx: $degraded volume(s) degraded, no replica is added until they are healthy"
    continue
  fi
  if [ "$DRY_RUN" = true ]; then
    log "$ctx: DRY RUN, would change it"
    continue
  fi
  log "$ctx: changing it"
  # `test`: the volume is only changed if it still has the number of replicas that was checked
  if ! kubectl -n "$NAMESPACE" patch volumes.longhorn.io "$volume" --type=json \
    -p "[{\"op\":\"test\",\"path\":\"/spec/numberOfReplicas\",\"value\":$current},{\"op\":\"replace\",\"path\":\"/spec/numberOfReplicas\",\"value\":$wanted}]"; then
    log "$ctx: cannot change it"
    status=1
    continue
  fi
  [ "$wanted" -le "$current" ] || degraded=$((degraded + 1))
  event "$volume" VolumeReplicasChanged "the number of replicas was changed from $current to $wanted (volumeReplicas of the app longhorn)"
done <<<"$changes"
exit $status
