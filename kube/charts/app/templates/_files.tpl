{{- /*
Puts files of the chart (`files/<name>`) in the data of a ConfigMap of its values, before the loader reads them: the scripts that the
containers run are files, not strings of `values.yaml`. Call it from `templates/loader.yaml`, before `app.loader.all`:

  {{- include "app.files.configMap" (dict "rootContext" $ "release" "seerr" "configMap" "seerr-scripts" "files" (list "configure.js" "admin.js")) }}

  - `release`: the id of the HelmRelease (`resources.fluxHelmReleases.<release>.values.resources.configMaps`), the ConfigMap is a
    `resources.configMaps` of the chart without it;
  - `configMap`: the id of the ConfigMap, the other keys of its `data` (`values.yaml`) stay;
  - `files`: the names of the files, they are the keys of the `data`.
A key that the values give already wins (a cluster can replace a script). The content is used as it is: it is rendered as a template
like the other strings of the values (the `{{` of a script have to be escaped as in `values.yaml`).
*/}}
{{- define "app.files.configMap" }}
  {{- $rootContext := .rootContext }}
  {{- $holder := $rootContext.Values.resources | default dict }}
  {{- $_ := set $rootContext.Values "resources" $holder }}
  {{- if .release }}
    {{- $releases := $holder.fluxHelmReleases | default dict }}
    {{- $_ := set $holder "fluxHelmReleases" $releases }}
    {{- $release := get $releases .release | default dict }}
    {{- $_ := set $releases .release $release }}
    {{- $releaseValues := $release.values | default dict }}
    {{- $_ := set $release "values" $releaseValues }}
    {{- $holder = $releaseValues.resources | default dict }}
    {{- $_ := set $releaseValues "resources" $holder }}
  {{- end }}
  {{- $configMaps := $holder.configMaps | default dict }}
  {{- $_ := set $holder "configMaps" $configMaps }}
  {{- $configMap := get $configMaps .configMap | default dict }}
  {{- $_ := set $configMaps .configMap $configMap }}
  {{- $data := $configMap.data | default dict }}
  {{- $_ := set $configMap "data" $data }}
  {{- range $name := .files }}
    {{- if not (hasKey $data $name) }}
      {{- $_ := set $data $name ($rootContext.Files.Get (printf "files/%s" $name)) }}
    {{- end }}
  {{- end }}
{{- end }}
