{{- /*
The push gateways of the clients (`pushGateways` of the values): the host names of the servers tuwunel sends the push notifications to (the clients
register the address of their gateway, the notification only carries the id of the event). The egress to them is generated here, in the network
policy `tuwunel` (port 443, by name): `push`, and `push-cluster` for a gateway served by the cluster itself (the `ntfy` app: its public address is the
gateway for the pods). The hosts are templates (`ntfy.{{ .Values.app.domain }}` by default). No gateway, no push notification.
*/}}
{{- define "app-tuwunel.features.pushGateways" }}
  {{- $gateways := $.Values.pushGateways }}
  {{- if $gateways }}
    {{- if not (kindIs "slice" $gateways) }}
      {{- fail "pushGateways must be a list of host names" }}
    {{- end }}
    {{- $resources := $.Values.resources | default dict }}
    {{- $policies := $resources.ciliumNetworkPolicies | default dict }}
    {{- $policy := get $policies "tuwunel" | default dict }}
    {{- $egress := $policy.egress | default dict }}
    {{- $fqdns := dict }}
    {{- range $gateway := $gateways }}
      {{- $host := $gateway }}
      {{- if kindIs "string" $gateway }}{{- $host = tpl $gateway $ }}{{- end }}
      {{- if not (and (kindIs "string" $host) (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$" $host)) }}
        {{- fail (printf "pushGateways must be host names (lowercase), not %v" $host) }}
      {{- end }}
      {{- $_ := set $fqdns ($host | replace "." "-") (dict "matchName" $host) }}
    {{- end }}
    {{- $_ := set $egress "push" (dict "toFQDNs" $fqdns "toPorts" (list 443)) }}
    {{- $_ := set $egress "push-cluster" (dict "toEntities" (list "ingress") "toPorts" (list 443)) }}
    {{- $_ := set $policy "egress" $egress }}
    {{- $_ := set $policies "tuwunel" $policy }}
    {{- $_ := set $resources "ciliumNetworkPolicies" $policies }}
    {{- $_ := set $.Values "resources" $resources }}
  {{- end }}
{{- end }}
