{{- /*
The values shared with every installed app, computed from `config`: the `app` values of the `app` library chart
(`app.domain`, `app.name`, `app.lldapdn`, `app.lldapUsers`, `app.enabledApps`, `app.scaling`).

Rendered as a `global-values` ConfigMap in the namespace of each app, used by the HelmRelease of the app as `valuesFrom`.
*/}}
{{- define "app-bcl.globalValues" }}
{{- $rootContext := .rootContext }}

{{- $config := $rootContext.Values.config | default dict }}
{{- $domain := $config.domain }}
{{- if not $domain }}
  {{- fail "config.domain is required" }}
{{- end }}

{{- $name := $config.name }}
{{- if not $name }}
  {{- $name = lower (first (splitList "." $domain)) }}
{{- end }}

{{- $ldapdn := $config.ldapdn }}
{{- if not $ldapdn }}
  {{- $dcs := list }}
  {{- range splitList "." (lower $domain) }}
    {{- $dcs = append $dcs (printf "dc=%s" .) }}
  {{- end }}
  {{- $ldapdn = join "," $dcs }}
{{- end }}

{{- $lldapUsers := $config.lldapUsers | default dict }}

{{- $scaling := $config.scaling | default dict }}

{{- /* the apps enabled in the cluster (after the groups), for the apps that list the others (homer) */}}
{{- $enabledApps := list }}
{{- range $appName, $app := ($rootContext.Values.apps | default dict) }}
  {{- if include "base.lib.isEnabled" ($app | default dict) | trim }}
    {{- $enabledApps = append $enabledApps $appName }}
  {{- end }}
{{- end }}
app:
  domain: {{ $domain }}
  name: {{ $name }}
  lldapdn: {{ $ldapdn }}
  lldapUsers: {{- $lldapUsers | toYaml | nindent 4 }}
  enabledApps: {{- $enabledApps | sortAlpha | toYaml | nindent 4 }}
  {{- with $scaling }}
  scaling: {{- . | toYaml | nindent 4 }}
  {{- end }}
{{- end }}
