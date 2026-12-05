set -eu
ip link show wg0 > /dev/null 2>&1 || ip link add wg0 type wireguard
ip address replace {{ .Values.tunnel.address }}/{{ .Values.tunnel.prefixLength }} dev wg0
wg set wg0 private-key /wireguard/privatekey
{{- $listenPort := .Values.tunnel.listenPort }}
{{- $root := . }}
{{- range $name, $node := .Values.nodes }}
{{- if $node.publicKey }}
wg set wg0 peer {{ $node.publicKey }} endpoint {{ $node.address }}:{{ $listenPort }} allowed-ips {{ $node.tunnelAddress | default (include "app-edge.tunnelAddress" (dict "root" $root "name" $name)) }}/32 persistent-keepalive 25
{{- end }}
{{- end }}
ip link set wg0 mtu 1380 up
exec sleep infinity
