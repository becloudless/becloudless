set -eu
# the replica of the StatefulSet (`edge-tunnel-<N>`) gives the address in the tunnel network and the key
ordinal=${HOSTNAME##*-}
# (the host ordinal + 1 of `tunnel.cidr`)
case $ordinal in
{{- range $i := until (int .Values.tunnel.replicas) }}
  {{ $i }}) address={{ include "app-edge.replicaAddress" (dict "root" $ "index" $i) }} ;;
{{- end }}
  *) echo "no address in the tunnel network for the replica $ordinal (tunnel.replicas)" >&2; exit 1 ;;
esac

ip link show wg0 > /dev/null 2>&1 || ip link add wg0 type wireguard
ip address replace "$address/{{ .Values.tunnel.prefixLength }}" dev wg0
# the first replica takes the key of the Secret, the replica N derives its own from it (the Secret is the seed of all the keys)
if [ "$ordinal" = 0 ]; then
  wg set wg0 private-key /wireguard/privatekey
else
  printf '%s%d' "$(cat /wireguard/privatekey)" "$ordinal" | sha256sum | cut -c1-64 | xxd -r -p | base64 | wg set wg0 private-key /dev/stdin
fi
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
echo "replica $ordinal: address $address, public key $(wg show wg0 public-key)"
{{- if $egress }}
# what leaves with the address of the tunnel (the SOCKS5 proxy of `egress`) goes through the tunnel; everything else keeps the routes of the cluster
ip route replace default dev wg0 table 51820
ip rule show | grep -q "from $address lookup 51820" || ip rule add from "$address" lookup 51820
{{- end }}

# What comes from the edge nodes is forwarded to nginx (the ClusterIP of the Service `edge-proxy`, translated by Cilium to one of its pods), from
# the address of this pod (the reverse path, and the only source Cilium lets out of the pod). In chains of their own: a restart of the container
# (same network namespace) starts them again.
proxy() { getent hosts edge-proxy | awk '{print $1; exit}'; }
until proxyIP=$(proxy) && [ -n "$proxyIP" ]; do echo "waiting for the Service edge-proxy" >&2; sleep 2; done
podIP=$(ip -4 -o address show dev eth0 | awk '{split($4, a, "/"); print a[1]; exit}')
iptables -t nat -N EDGE-IN 2> /dev/null || iptables -t nat -F EDGE-IN
iptables -t nat -N EDGE-OUT 2> /dev/null || iptables -t nat -F EDGE-OUT
iptables -t nat -C PREROUTING -i wg0 -j EDGE-IN 2> /dev/null || iptables -t nat -A PREROUTING -i wg0 -j EDGE-IN
iptables -t nat -C POSTROUTING -o eth0 -j EDGE-OUT 2> /dev/null || iptables -t nat -A POSTROUTING -o eth0 -j EDGE-OUT
{{- $tcpOffset := int .Values.tcpPortOffset }}
for port in 8443 9080{{ range $name, $svc := .Values.tcp }} {{ add (int $svc.port) $tcpOffset }}{{ end }}; do
  iptables -t nat -A EDGE-IN -d "$address" -p tcp --dport "$port" -j DNAT --to-destination "$proxyIP"
done
{{- $udpOffset := int .Values.udpPortOffset }}
{{- if .Values.udp }}
for port in{{ range $name, $svc := .Values.udp }} {{ add (int $svc.port) $udpOffset }}{{ end }}; do
  iptables -t nat -A EDGE-IN -d "$address" -p udp --dport "$port" -j DNAT --to-destination "$proxyIP"
done
{{- end }}
iptables -t nat -A EDGE-OUT -d "$proxyIP" -j SNAT --to-source "$podIP"

# a new ClusterIP (the Service recreated) restarts the container, which forwards to it
while sleep 30; do
  current=$(proxy || true)
  if [ -n "$current" ] && [ "$current" != "$proxyIP" ]; then
    echo "the Service edge-proxy moved from $proxyIP to $current" >&2
    exit 1
  fi
done
