{{- /*
The Role of the job `forgejo-flux-source` of app-forgejo (`fluxSource` of its values) in the namespace of the Flux source: it creates and
reads the Secret `forgejo-flux-source` there (the deploy key of the GitRepository). The release of app-forgejo is admin of its own namespace
only, so the Role is here. Only when the app `forgejo` is enabled with `values.fluxSource.repository`.
*/}}
{{- define "app-bcl.features.appsForgejoFluxSource" }}
{{- $rootContext := .rootContext }}

{{- $forgejo := get ($rootContext.Values.apps | default dict) "forgejo" | default dict }}
{{- $fluxSource := ($forgejo.values | default dict).fluxSource | default dict }}

{{- $roles := dict }}
{{- $roleBindings := dict }}
{{- if and (include "base.lib.isEnabled" $forgejo | trim) $fluxSource.repository }}
  {{- $sourceNamespace := $fluxSource.sourceNamespace | default "bcl" }}
  {{- $_ := set $roles "forgejo-flux-source" (dict
        "fullNameOverride" "forgejo-flux-source"
        "namespace" $sourceNamespace
        "rules" (dict
          "create" (dict "apiGroups" (list "") "resources" (list "secrets") "verbs" (list "create"))
          "read" (dict "apiGroups" (list "") "resources" (list "secrets") "resourceNames" (list "forgejo-flux-source") "verbs" (list "get")))) }}
  {{- $_ := set $roleBindings "forgejo-flux-source" (dict
        "fullNameOverride" "forgejo-flux-source"
        "namespace" $sourceNamespace
        "roleRef" (dict "apiGroup" "rbac.authorization.k8s.io" "kind" "Role" "name" "forgejo-flux-source")
        "subjects" (dict "forgejo-flux-source" (dict "kind" "ServiceAccount" "name" "forgejo-flux-source" "namespace" ($forgejo.namespace | default "forgejo")))) }}
{{- end }}

resources:
  roles: {{- $roles | toYaml | nindent 4 }}
  roleBindings: {{- $roleBindings | toYaml | nindent 4 }}
{{- end }}
