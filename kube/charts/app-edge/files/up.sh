set -eu
ip link show wg0 > /dev/null 2>&1 || ip link add wg0 type wireguard
ip address replace {{ .Values.tunnel.address }}/{{ .Values.tunnel.prefixLength }} dev wg0
wg set wg0 private-key /wireguard/privatekey
{{- $listenPort := .Values.tunnel.listenPort }}
{{- $egress := .Values.egress.node }}
{{- $root := . }}
{{- range $name, $node := .Values.nodes }}
{{- if $node.publicKey }}
{{- $tunnelAddress := $node.tunnelAddress | default (include "app-edge.tunnelAddress" (dict "root" $root "name" $name)) }}
{{- /* the egress node also takes the answers from the whole internet (the NAT of the node sends them back by the tunnel) */}}
wg set wg0 peer {{ $node.publicKey }} endpoint {{ $node.address }}:{{ $listenPort }} allowed-ips {{ $tunnelAddress }}/32{{ if eq $name $egress }},0.0.0.0/0{{ end }} persistent-keepalive 25
{{- end }}
{{- end }}
ip link set wg0 mtu 1380 up
{{- if $egress }}
# what leaves with the address of the tunnel (the SOCKS5 proxy of `egress`) goes through the tunnel; everything else keeps the routes of the cluster
ip route replace default dev wg0 table 51820
ip rule show | grep -q "from {{ .Values.tunnel.address }} lookup 51820" || ip rule add from {{ .Values.tunnel.address }} lookup 51820
{{- end }}
exec sleep infinity
