{{- /*
An IPv4 address as an integer. Argument: the address.
*/}}
{{- define "app-edge.ipToInt" -}}
{{- $o := splitList "." . }}
{{- add (mul (int (index $o 0)) 16777216) (mul (int (index $o 1)) 65536) (mul (int (index $o 2)) 256) (int (index $o 3)) }}
{{- end }}

{{- /*
An integer as an IPv4 address. Argument: the integer.
*/}}
{{- define "app-edge.intToIp" -}}
{{- $n := int64 . }}
{{- printf "%d.%d.%d.%d" (mod (div $n 16777216) 256) (mod (div $n 65536) 256) (mod (div $n 256) 256) (mod $n 256) }}
{{- end }}

{{- /*
The host `number` of the network of `address`/`prefixLength`, like `cidrhost` of terraform (`10.99.60.0`, 24, 1 is 10.99.60.1).
Arguments: `address`, `prefixLength` and `number`.
*/}}
{{- define "app-edge.cidrHost" -}}
{{- $ip := int64 (include "app-edge.ipToInt" .address) }}
{{- $size := int64 (include "app-edge.cidrSize" .prefixLength) }}
{{- if or (lt (int .number) 0) (ge (int64 .number) $size) }}
  {{- fail (printf "no host %d in %s/%d" (int .number) .address (int .prefixLength)) }}
{{- end }}
{{- include "app-edge.intToIp" (add (sub $ip (mod $ip $size)) (int .number)) }}
{{- end }}

{{- /*
The address of the replica `index` (0, 1, ...) of `edge-tunnel`: the host index + 1 of `tunnel.cidr`, like `bcl.edge.destinations.<name>.cidr`
of the edge nodes (10.99.60.0/24: 10.99.60.1, 10.99.60.2, ...). Arguments: `root` (the context of the chart) and `index`.
*/}}
{{- define "app-edge.replicaAddress" -}}
{{- $cidr := required "tunnel.cidr: the block of the cluster in the tunnel network (bcl.edge.destinations.<name>.cidr of the edge nodes)" .root.Values.tunnel.cidr }}
{{- $parts := splitList "/" $cidr }}
{{- $prefix := int (index $parts 1) }}
{{- if ge (add1 (int .index)) (int (sub (include "app-edge.cidrSize" $prefix) 1)) }}
  {{- fail (printf "tunnel.replicas: %d replicas do not fit in %s" (int .root.Values.tunnel.replicas) $cidr) }}
{{- end }}
{{- include "app-edge.cidrHost" (dict "address" (index $parts 0) "prefixLength" $prefix "number" (add1 (int .index))) }}
{{- end }}

{{- /*
The number of addresses of a prefix length. Argument: the prefix length.
*/}}
{{- define "app-edge.cidrSize" -}}
{{- $size := int64 1 }}
{{- range until (int (sub 32 (int .))) }}
  {{- $size = mul $size 2 }}
{{- end }}
{{- $size }}
{{- end }}

{{- /*
The address of an edge node in the tunnel network when `nodes.<name>.tunnelAddress` is not set: the number at the end of its name
is the host number in the tunnel network (`tunnel.cidr` with `tunnel.prefixLength`: `edge1` in 10.99.0.0/16 is 10.99.0.1), like the default of
`bcl.edge.address` of the NixOS module.
Arguments: `root` (the context of the chart) and `name`.
*/}}
{{- define "app-edge.tunnelAddress" -}}
{{- $suffix := regexFind "[0-9]+$" .name }}
{{- if not $suffix }}
  {{- fail (printf "the edge node %q has no tunnelAddress and no number at the end of its name to get one from" .name) }}
{{- end }}
{{- $cidr := required "tunnel.cidr: the block of the cluster in the tunnel network (bcl.edge.destinations.<name>.cidr of the edge nodes)" .root.Values.tunnel.cidr }}
{{- include "app-edge.cidrHost" (dict "address" (index (splitList "/" $cidr) 0) "prefixLength" .root.Values.tunnel.prefixLength "number" (atoi $suffix)) }}
{{- end }}

{{- /*
The targets of the relay of the outgoing mails: `<tunnel address>:2525` of each edge node with a public key, separated by commas (the forward of
gost). Argument: the context of the chart.
*/}}
{{- define "app-edge.relayTargets" -}}
{{- $root := . }}
{{- $targets := list }}
{{- range $name, $node := .Values.nodes }}
  {{- if $node.publicKey }}
    {{- $targets = append $targets (printf "%s:2525" ($node.tunnelAddress | default (include "app-edge.tunnelAddress" (dict "root" $root "name" $name)))) }}
  {{- end }}
{{- end }}
{{- join "," $targets }}
{{- end }}
