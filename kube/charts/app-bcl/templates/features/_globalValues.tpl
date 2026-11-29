{{- /*
The values shared with every installed app, computed from `config`: the `app` values of the `app` library chart
(`app.domain`, `app.name`, `app.lldapdn`, `app.lldapUsers`, `app.scaling`, `app.suApps`).

`app.suApps` is the apps whose admin is gained on demand with app-su: the enabled apps with `su` set (`apps.<name>.su`, `{}` to opt in).
The key is the app name (`su.id` to name it differently: the groups `app_<id>`, `su_<id>`, `adm_<id>` and the OIDC claims are the ones of the id, ex
`grafana` for the app `prometheus`), the value its `url` (`su.url`, `https://<id>.<domain>/` by default, `""` for an app without web UI) and its `logoutUrl` when `su.logoutPath`
is set (the path of the logout of the app, joined to its url): the user is sent there after the elevation, so that the next login of the app
reads the new groups. The groups `su_<name>` (may elevate) and `adm_<name>` (is admin now) are made from it by app-lldap.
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

{{- $suApps := dict }}
{{- range $appName, $app := ($rootContext.Values.apps | default dict) }}
  {{- $app = $app | default dict }}
  {{- if and (hasKey $app "su") (include "base.lib.isEnabled" $app | trim) }}
    {{- $su := $app.su | default dict }}
    {{- $suId := $su.id | default $appName }}
    {{- $url := "" }}
    {{- if hasKey $su "url" }}
      {{- $url = $su.url }}
    {{- else }}
      {{- $url = printf "https://%s.%s/" $suId $domain }}
    {{- end }}
    {{- $suApp := dict "url" $url }}
    {{- if and $su.logoutPath $url }}
      {{- $_ := set $suApp "logoutUrl" (printf "%s/%s" (trimSuffix "/" $url) (trimPrefix "/" $su.logoutPath)) }}
    {{- end }}
    {{- $_ := set $suApps $suId $suApp }}
  {{- end }}
{{- end }}

{{- $scaling := $config.scaling | default dict }}
app:
  domain: {{ $domain }}
  name: {{ $name }}
  lldapdn: {{ $ldapdn }}
  lldapUsers: {{- $lldapUsers | toYaml | nindent 4 }}
  suApps: {{- $suApps | toYaml | nindent 4 }}
  {{- with $scaling }}
  scaling: {{- . | toYaml | nindent 4 }}
  {{- end }}
{{- end }}
