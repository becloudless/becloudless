{{- /*
What depends on the lists of the values, set in the values before the loader of the library reads them:
  - the replicas of the StatefulSet `edge-tunnel`: one for `tunnel.address` and one for each of `tunnel.extraAddresses`;
  - the ports of the Service `edge-proxy` (what the pods of `edge-tunnel` forward from the edge nodes): `tcp-<port>` and `udp-<port>` for each
    `tcp` and `udp` service (the port of nginx, `tcpPortOffset`/`udpPortOffset` + `port`);
  - for each `tcp` service with `lan: true`: the port `lan-<port>` of the LoadBalancer Service `edge` (`port` to `lanPortOffset` + `port`) and
    the ingress `lan` of the policy `edge` (the LAN and the cluster).
*/}}
{{- define "app-edge.features.generated" }}
  {{- $resources := $.Values.resources | default dict }}
  {{- $release := (($resources.fluxHelmReleases | default dict).edge | default dict) }}
  {{- $releaseResources := (($release.values | default dict).resources | default dict) }}

  {{- $tunnel := get ($releaseResources.statefulSets | default dict) "edge-tunnel" | default dict }}
  {{- $_ := set $tunnel "replicas" (add1 (len ($.Values.tunnel.extraAddresses | default list))) }}

  {{- $services := $releaseResources.services | default dict }}
  {{- $proxy := get $services "edge-proxy" | default dict }}
  {{- $proxyPorts := $proxy.ports | default dict }}
  {{- $lb := get $services "edge" | default dict }}
  {{- $lbPorts := $lb.ports | default dict }}
  {{- $lanPorts := list }}
  {{- range $name, $svc := $.Values.tcp }}
    {{- $port := add (int $svc.port) (int $.Values.tcpPortOffset) }}
    {{- $_ := set $proxyPorts (printf "tcp-%d" $port) (dict "port" $port "targetPort" $port) }}
    {{- if $svc.lan }}
      {{- $lanPort := add (int $svc.port) (int $.Values.lanPortOffset) }}
      {{- $_ := set $lbPorts (printf "lan-%d" (int $svc.port)) (dict "port" (int $svc.port) "targetPort" $lanPort) }}
      {{- $lanPorts = append $lanPorts $lanPort }}
    {{- end }}
  {{- end }}
  {{- range $name, $svc := $.Values.udp }}
    {{- $port := add (int $svc.port) (int $.Values.udpPortOffset) }}
    {{- $_ := set $proxyPorts (printf "udp-%d" $port) (dict "port" $port "targetPort" $port "protocol" "UDP") }}
  {{- end }}
  {{- $_ := set $proxy "ports" $proxyPorts }}
  {{- $_ := set $lb "ports" $lbPorts }}

  {{- if $lanPorts }}
    {{- $policies := $resources.ciliumNetworkPolicies | default dict }}
    {{- $policy := get $policies "edge" | default dict }}
    {{- $ingress := $policy.ingress | default dict }}
    {{- $_ := set $ingress "lan" (dict "fromEntities" (list "world" "cluster") "toPorts" $lanPorts) }}
    {{- $_ := set $policy "ingress" $ingress }}
  {{- end }}
{{- end }}
