#!/usr/bin/env bash
# The age key decrypting the sops files of the Flux Kustomizations of this namespace: the Secret `$SECRET` (`age.agekey`) is created
# once and kept (an existing one is used as is, never changed: replacing it means encrypting every file again), and its recipient (the
# public key) is published in the ConfigMap `$RECIPIENT_CONFIGMAP` for the `.sops.yaml` of the repository (`bcl kube sops-sync`, see the feature sopsAge of the chart app-bcl).
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

key=/work/age.agekey

if kubectl -n "$NAMESPACE" get secret "$SECRET" -o 'jsonpath={.data.age\.agekey}' > /work/encoded 2> /work/error; then
  base64 -d /work/encoded > "$key" || fail "The key age.agekey of the Secret $NAMESPACE/$SECRET is not base64"
  [[ -s "$key" ]] || fail "The Secret $NAMESPACE/$SECRET has no key age.agekey"
else
  grep -q NotFound /work/error || fail "$(cat /work/error)"
  # a classic X25519 key: sops (and Flux) can not use the post-quantum ones of age-keygen without the age-plugin-pq
  age-keygen -pq=false -o "$key" 2> /dev/null
  kubectl -n "$NAMESPACE" create secret generic "$SECRET" --from-file=age.agekey="$key" --dry-run=client -o yaml |
    kubectl label --local -f - app.kubernetes.io/managed-by=sops-age -o yaml |
    kubectl create -f - > /dev/null
  echo "Created the Secret $NAMESPACE/$SECRET"
fi

recipient=$(age-keygen -y "$key") || fail "The Secret $NAMESPACE/$SECRET is not an age key"
[[ -n "$recipient" ]] || fail "No recipient in the Secret $NAMESPACE/$SECRET"

kubectl -n "$NAMESPACE" create configmap "$RECIPIENT_CONFIGMAP" --from-literal=recipient="$recipient" --dry-run=client -o yaml |
  kubectl apply --server-side --field-manager=sops-age -f - > /dev/null
echo "Recipient: $recipient"
