{{- /*
The servers this one federates with (`federation` of the values): the key is the id of the server, the value its server name, which is its host
(`matrix.<domain>` of its cluster). The names allowed to the federation and the delegation are in the environment of tuwunel (values.yaml);
the egress to each server is generated here, in the network policy `tuwunel` (port 443, by name: the addresses are the ones of its cluster):
`federation-<id>`.
*/}}
{{- define "app-tuwunel.features.federation" }}
  {{- $federation := $.Values.federation }}
  {{- if $federation }}
    {{- if not (kindIs "map" $federation) }}
      {{- fail "federation must be a map, keyed by the id of the server: its server name is the value" }}
    {{- end }}
    {{- $resources := $.Values.resources | default dict }}
    {{- $policies := $resources.ciliumNetworkPolicies | default dict }}
    {{- $policy := get $policies "tuwunel" | default dict }}
    {{- $egress := $policy.egress | default dict }}
    {{- range $id := keys $federation | sortAlpha }}
      {{- $name := get $federation $id }}
      {{- if not (and (kindIs "string" $name) (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$" $name)) }}
        {{- fail (printf "federation.%s must be a server name (a host name, lowercase), not %v" $id $name) }}
      {{- end }}
      {{- $_ := set $egress (printf "federation-%s" $id) (dict "toFQDNs" (dict $id (dict "matchName" $name)) "toPorts" (list 443)) }}
    {{- end }}
    {{- $_ := set $policy "egress" $egress }}
    {{- $_ := set $policies "tuwunel" $policy }}
    {{- $_ := set $resources "ciliumNetworkPolicies" $policies }}
    {{- $_ := set $.Values "resources" $resources }}
  {{- end }}
{{- end }}
