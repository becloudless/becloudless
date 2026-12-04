{{- /*
The ConfigMap of the release `alertmanager-matrix` (values.yaml): the configuration of the receiver (`files/config.yaml`, completed with the user, the token and
the room by the init container) and the script of the init container (`files/setup.sh`). It is prepared as a resource of the release, so the pod is
restarted when one of them changes.

The files are put in the values of the release, which are rendered as templates twice (by this chart, then by the release): the `{{` of the templates of
the receiver are escaped for both.
*/}}
{{- define "app-alertmanager-matrix.config" }}
  {{- $rootContext := . }}
  {{- $files := dict "config.yaml" ($rootContext.Files.Get "files/config.yaml") "setup.sh" ($rootContext.Files.Get "files/setup.sh") }}
  {{- $data := dict }}
  {{- range $name, $content := $files }}
    {{- $_ := set $data $name ($content | replace "{{" `{{ "{{ \"{{\" }}" }}`) }}
  {{- end }}
  {{- $configMap := dict "alertmanager-matrix" (dict "data" $data) }}
  {{- $release := dict "values" (dict "resources" (dict "configMaps" $configMap)) }}
  {{- $resources := $rootContext.Values.resources | default dict }}
  {{- $releases := $resources.fluxHelmReleases | default dict }}
  {{- $_ := set $releases "alertmanager-matrix" (mustMergeOverwrite (get $releases "alertmanager-matrix" | default dict) $release) }}
  {{- $_ := set $resources "fluxHelmReleases" $releases }}
  {{- $_ := set $rootContext.Values "resources" $resources }}
{{- end }}
