#!/usr/bin/env bash
# Sizes the CloudNativePG clusters from their VPA, see the header of the values of the chart app-vpa.
set -uo pipefail

DRY_RUN=${DRY_RUN:-false}
MAX_RESIZES=${MAX_RESIZES:-1} # clusters resized by run, each resize restarts all the instances of the cluster
MIN_MEMORY=${MIN_MEMORY:-128Mi}
MANAGER=cnpg-resources
HEALTHY='Cluster in healthy state'

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

if ! kubectl api-resources --api-group=postgresql.cnpg.io -o name 2>/dev/null | grep -qx clusters.postgresql.cnpg.io; then
  log "no CloudNativePG, nothing to do"
  exit 0
fi

dry_run=()
[ "$DRY_RUN" = true ] && dry_run=(--dry-run=server)

clusters=$(kubectl get clusters.postgresql.cnpg.io -A -o json) || exit 1

# One VPA by cluster, `Off`: the recommender computes the requests of the instances (the Cluster has the scale subresource), nothing
# evicts them. It is deleted with the cluster (ownerReference).
vpas=$(jq --arg manager "$MANAGER" --arg minMemory "$MIN_MEMORY" '{apiVersion: "v1", kind: "List", items: [.items[]
  | select(.metadata.deletionTimestamp == null)
  | {
      apiVersion: "autoscaling.k8s.io/v1",
      kind: "VerticalPodAutoscaler",
      metadata: {
        name: "cnpg-\(.metadata.name)",
        namespace: .metadata.namespace,
        labels: {"app.kubernetes.io/managed-by": $manager, "cnpg.io/cluster": .metadata.name},
        ownerReferences: [{apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", name: .metadata.name, uid: .metadata.uid}]
      },
      spec: {
        targetRef: {apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", name: .metadata.name},
        updatePolicy: {updateMode: "Off"},
        resourcePolicy: {containerPolicies: [{containerName: "postgres", controlledResources: ["cpu", "memory"], minAllowed: {memory: $minMemory}}]}
      }
    }]}' <<<"$clusters") || exit 1
if [ "$(jq '.items | length' <<<"$vpas")" -gt 0 ]; then
  kubectl apply --server-side --field-manager="$MANAGER" --force-conflicts "${dry_run[@]}" -f - <<<"$vpas" >/dev/null || exit 1
fi

recommendations=$(kubectl get verticalpodautoscalers.autoscaling.k8s.io -A -l "app.kubernetes.io/managed-by=$MANAGER" -o json) || exit 1

# The decision, by cluster, as a TSV: namespace, name, action (resize or the reason not to), current and new requests.
# A cluster is resized when it has no request, or when a request is out of the bounds of the VPA (its lower and upper bounds, as the
# updater of the VPA does for the pods), to the target. Within the bounds, it is kept: a resize restarts the instances.
decisions=$(jq -r --arg manager "$MANAGER" --arg healthy "$HEALTHY" --argjson vpas "$recommendations" '
  def qty: tostring | capture("^(?<n>[0-9.]+)(?<u>[a-zA-Z]*)$")
    | (.n | tonumber) * ({"": 1, "m": 0.001, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
                          "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776}[.u]);
  def mebi: (qty / 1048576 | ceil | tostring) + "Mi";
  def show: "cpu=\(.cpu // "none") memory=\(.memory // "none")";
  ($vpas.items | map({key: "\(.metadata.namespace)/\(.metadata.labels["cnpg.io/cluster"])",
    value: (.status.recommendation.containerRecommendations // [] | map(select(.containerName == "postgres")) | .[0])}) | from_entries) as $recs
  | .items[]
  | select(.metadata.deletionTimestamp == null)
  | .metadata.namespace as $ns | .metadata.name as $name
  | (.spec.resources.requests // {}) as $requests
  | $recs["\($ns)/\($name)"] as $rec
  | ([.metadata.managedFields[]? | select(.manager != $manager and .fieldsV1["f:spec"]["f:resources"] != null) | .manager] | unique) as $owners
  | (if .metadata.annotations["vpa.bcl.tf/skip"] == "true" then "skip: annotation vpa.bcl.tf/skip"
     elif ($owners | length) > 0 then "skip: spec.resources is set by \($owners | join(","))"
     elif $rec == null or $rec.target == null then "wait: no recommendation yet"
     else
       ([("cpu", "memory") as $r
         | select($requests[$r] == null
             or ($requests[$r] | qty) < ($rec.lowerBound[$r] | qty)
             or ($requests[$r] | qty) > ($rec.upperBound[$r] | qty))
         | $r]) as $out
       | if ($out | length) == 0 then "keep: within the bounds"
         elif .status.phase != $healthy or .status.readyInstances != .spec.instances then "wait: not healthy (\(.status.phase // "unknown"), \(.status.readyInstances // 0)/\(.spec.instances) ready)"
         elif ($requests | length) == 0 then "resize-0: no request"
         else "resize-1: \($out | join(",")) out of [\($rec.lowerBound | show)] - [\($rec.upperBound | show)]"
         end
     end) as $action
  | [$ns, $name, $action, ($requests | show),
     (if $rec.target then ({cpu: $rec.target.cpu, memory: ($rec.target.memory | mebi)} | tojson) else "" end)]
  | @tsv' <<<"$clusters") || exit 1

resized=0
# the clusters without requests first (BestEffort or only the LimitRange default)
while IFS=$'\t' read -r ns name action current target; do
  ctx="$ns/$name ($current)"
  case "$action" in
    resize-*) ;;
    *) log "$ctx: ${action}"; continue ;;
  esac
  reason=${action#resize-?: }
  new=$(jq -r '"cpu=\(.cpu) memory=\(.memory)"' <<<"$target")
  if [ "$resized" -ge "$MAX_RESIZES" ]; then
    log "$ctx: $reason, $MAX_RESIZES cluster(s) already resized by this run, next time"; continue
  fi
  if [ "$DRY_RUN" = true ]; then
    log "$ctx: DRY RUN, $reason, would resize to $new"
  else
    log "$ctx: $reason, resizing to $new (the instances restart)"
  fi
  jq -n --arg ns "$ns" --arg name "$name" --argjson requests "$target" \
    '{apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: {name: $name, namespace: $ns}, spec: {resources: {requests: $requests}}}' \
    | kubectl apply --server-side --field-manager="$MANAGER" "${dry_run[@]}" -f - >/dev/null || continue
  resized=$((resized + 1))
  [ "$DRY_RUN" = true ] && continue
  kubectl create -f - <<EOF >/dev/null || true
apiVersion: v1
kind: Event
metadata:
  generateName: cnpg-resources-
  namespace: $ns
type: Normal
reason: ResourcesResized
message: "requests $current -> $new: $reason"
involvedObject: {apiVersion: postgresql.cnpg.io/v1, kind: Cluster, name: $name, namespace: $ns}
source: {component: cnpg-resources}
EOF
done < <(sort -t$'\t' -k3,3 <<<"$decisions")
