{{- /*
The scale of the apps, `app.scaling`: the tiers `standard` (most of the apps) and `critical` (the pods every app, or the recovery of the
cluster, depends on: the entry point, the authentication, the DNS, the admission webhooks that fail closed), each with `replicas` (the
stateless parts) and `dbReplicas` (the instances of the databases).

`nodes` is the number of nodes that run the workloads. The values a cluster does not set are computed from it:
  - `standard`: 1 and 1 (a cluster with the memory for it sets more);
  - `critical.replicas`: min(nodes, 3), so that one node down still leaves a spare;
  - `critical.dbReplicas`: min(nodes, 2) (CNPG fails over without a quorum, a third instance is a full copy of the data).
*/}}
{{- define "app.loader.scalingDefaults" }}
  {{- $app := $.Values.app | default dict }}
  {{- $scaling := $app.scaling | default dict }}
  {{- $nodes := int64 ($scaling.nodes | default 3) }}
  {{- $defaults := dict
    "standard" (dict "replicas" 1 "dbReplicas" 1)
    "critical" (dict "replicas" (min $nodes 3) "dbReplicas" (min $nodes 2)) }}
  {{- range $tier, $tierDefaults := $defaults }}
    {{- $values := get $scaling $tier | default dict }}
    {{- range $key, $default := $tierDefaults }}
      {{- if not (hasKey $values $key) }}
        {{- $_ := set $values $key $default }}
      {{- end }}
    {{- end }}
    {{- $_ := set $scaling $tier $values }}
  {{- end }}
  {{- $_ := set $scaling "nodes" $nodes }}
  {{- $_ := set $app "scaling" $scaling }}
  {{- $_ := set $.Values "app" $app }}
{{- end }}

{{- /*
The values of `app.scaling` as integers. A string made of only `{{ .Values.app.scaling.<tier>.<key> }}` (ex:
`replicas: "{{ .Values.app.scaling.standard.replicas }}"`) in the resources is replaced by the value, as an integer: the template engine
can only give a string, which is not an integer for the `replicas` of a Deployment (or the `replicaCount` of a public chart). It is done
before the templates of the resources are rendered, and it only applies to `.Values.app.scaling`.
*/}}
{{- define "app.loader.scalingToIntegers" }}
  {{- $scaling := ($.Values.app | default dict).scaling | default dict }}
  {{- $yaml := $.Values.resources | default dict | toYaml }}
  {{- $changed := false }}
  {{- range $marker := regexFindAll "'\\{\\{\\s*\\.Values\\.app\\.scaling\\.[A-Za-z.]+\\s*\\}\\}'" $yaml -1 | uniq }}
    {{- $path := regexReplaceAll "^.*scaling\\.([A-Za-z.]+?)\\s*\\}\\}'$" $marker "${1}" }}
    {{- $value := $scaling }}
    {{- range $key := splitList "." $path }}
      {{- if not (and (kindIs "map" $value) (hasKey $value $key)) }}
        {{- fail (printf "app.scaling.%s is not a scaling value (tiers: standard, critical; keys: replicas, dbReplicas)" $path) }}
      {{- end }}
      {{- $value = get $value $key }}
    {{- end }}
    {{- if kindIs "map" $value }}
      {{- fail (printf "app.scaling.%s is not a scaling value (tiers: standard, critical; keys: replicas, dbReplicas)" $path) }}
    {{- end }}
    {{- $yaml = replace $marker (toString (int64 $value)) $yaml }}
    {{- $changed = true }}
  {{- end }}
  {{- if $changed }}
    {{- $_ := set $.Values "resources" (fromYaml $yaml) }}
  {{- end }}
{{- end }}
