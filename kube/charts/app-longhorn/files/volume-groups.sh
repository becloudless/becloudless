#!/usr/bin/env bash
# See the header of the values of the chart app-longhorn.
set -uo pipefail

NAMESPACE=${NAMESPACE:-longhorn-system}
GROUPS_BY_VOLUME=${GROUPS_BY_VOLUME:-} # JSON object: the recurring job group by volume name, `<namespace>/<pvc>`, `<namespace>/*` or StorageClass
DRY_RUN=${DRY_RUN:-false}
PREFIX=recurring-job-group.longhorn.io/

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# <volume> <reason> <message>: an event on the Longhorn volume
event() {
  kubectl create -f - <<EOF || true
apiVersion: v1
kind: Event
metadata:
  generateName: volume-groups-
  namespace: $NAMESPACE
type: Normal
reason: $2
message: "$3"
involvedObject: {apiVersion: longhorn.io/v1beta2, kind: Volume, name: $1, namespace: $NAMESPACE}
source: {component: volume-groups}
EOF
}

[ -n "$GROUPS_BY_VOLUME" ] || GROUPS_BY_VOLUME='{}'
if ! jq -e 'type == "object" and all(.[]; type == "string" and test("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$"))' <<<"$GROUPS_BY_VOLUME" >/dev/null; then
  log "volumeBackupGroups must be an object of group names, by volume name, <namespace>/<pvc>, <namespace>/* or StorageClass: $GROUPS_BY_VOLUME"
  exit 1
fi
if [ "$(jq length <<<"$GROUPS_BY_VOLUME")" -eq 0 ]; then
  log "no backup group configured, nothing to do"
  exit 0
fi

jobs=$(kubectl -n "$NAMESPACE" get recurringjobs.longhorn.io -o json) || { log "cannot list the recurring jobs"; exit 1; }
# a group that no recurring job uses would leave its volumes without any backup nor snapshot: a typo must not do that
unknown=$(jq -r --slurpfile jobs <(printf '%s' "$jobs") '
  ([$jobs[0].items[].spec.groups // [] | .[]] | unique) as $known
  | [.[] | select(. as $g | $known | index($g) | not)] | unique | join(" ")' <<<"$GROUPS_BY_VOLUME")
if [ -n "$unknown" ]; then
  log "groups used by no recurring job: $unknown, nothing is changed"
  exit 1
fi

volumes=$(kubectl -n "$NAMESPACE" get volumes.longhorn.io -o json) || { log "cannot list the volumes"; exit 1; }
pvs=$(kubectl get persistentvolumes -o json) || { log "cannot list the persistent volumes"; exit 1; }

# One line for each volume that is not only in its wanted group: `<volume> <resourceVersion> <current groups> <wanted group>`
# (tab separated, `-` for no group). The volume name wins over `<namespace>/<pvc>`, then `<namespace>/*`, then the StorageClass;
# the volumes that match nothing are not listed (Longhorn puts the volumes without any recurring job label in `default`).
changes=$(jq -r --argjson want "$GROUPS_BY_VOLUME" --arg prefix "$PREFIX" --slurpfile pvs <(printf '%s' "$pvs") '
  ($pvs[0].items | map({key: .metadata.name, value: (.spec.storageClassName // "")}) | from_entries) as $class
  | .items[]
  | select(.metadata.deletionTimestamp == null)
  | .metadata.name as $name
  | (.status.kubernetesStatus // {}) as $k
  | ($k.pvName // "") as $pv
  | ($class[if $pv != "" then $pv else $name end] // "") as $sc
  | ($k.namespace // "") as $ns
  | ($want[$name]
     // (if $ns != "" and ($k.pvcName // "") != "" then $want[$ns + "/" + $k.pvcName] else null end)
     // (if $ns != "" then $want[$ns + "/*"] else null end)
     // (if $sc != "" then $want[$sc] else null end)) as $g
  | select($g != null)
  | [.metadata.labels // {} | to_entries[] | select(.key | startswith($prefix)) | .key | ltrimstr($prefix)] as $current
  | select($current != [$g])
  | [$name, .metadata.resourceVersion, (if $current == [] then "-" else $current | join(",") end), $g] | @tsv' <<<"$volumes" | sort) || { log "cannot compute the changes"; exit 1; }
if [ -z "$changes" ]; then
  log "the volumes are in their backup group"
  exit 0
fi
log "volumes to change (volume, resourceVersion, current groups, wanted group):"
echo "$changes"

status=0
while IFS=$'\t' read -r volume version current wanted; do
  ctx="volume $volume: group $current -> $wanted"
  if [ "$DRY_RUN" = true ]; then
    log "$ctx: DRY RUN, would change it"
    continue
  fi
  log "$ctx: changing it"
  # `test`: the volume is only changed if it was not changed since it was checked; `~1` is the `/` of the label in a JSON pointer
  patch=$(jq -cn --arg version "$version" --arg current "$current" --arg wanted "$wanted" --arg prefix "$PREFIX" '
    [{op: "test", path: "/metadata/resourceVersion", value: $version}]
    + [if $current == "-" then empty else $current | split(",")[] | {op: "remove", path: ("/metadata/labels/" + ($prefix + . | gsub("/"; "~1")))} end]
    + [{op: "add", path: ("/metadata/labels/" + ($prefix + $wanted | gsub("/"; "~1"))), value: "enabled"}]')
  # a volume has labels (the ones of Longhorn): `/metadata/labels` exists
  if ! kubectl -n "$NAMESPACE" patch volumes.longhorn.io "$volume" --type=json -p "$patch"; then
    log "$ctx: cannot change it"
    status=1
    continue
  fi
  event "$volume" VolumeBackupGroupChanged "the recurring job group was changed from $current to $wanted (volumeBackupGroups of the app longhorn)"
done <<<"$changes"
exit $status
