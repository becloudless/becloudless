{{- /*
The age key of sops that the Flux Kustomizations of the namespace of this release decrypt with (`defaults.resources.fluxKustomizations.decryption`
of values.yaml): the cluster owns it, the repository follows. The CronJob `sops-age` (`files/sops-age.sh`) creates the Secret `sops-age`
(`age.agekey`) once and keeps it (an existing one is used as is, never changed), and publishes its recipient in the ConfigMap
`sops-age-recipient`; `bcl kube sops-sync`, run from the folder of the cluster, writes it in the `.sops.yaml` of the repository and encrypts
the files for it. Only when `sopsAge.enabled`.
*/}}
{{- define "app-bcl.features.sopsAge" }}
{{- $rootContext := .rootContext }}
{{- if ($rootContext.Values.sopsAge | default dict).enabled }}
resources:
  serviceAccounts:
    sops-age:
      automountServiceAccountToken: false
  roles:
    sops-age:
      rules:
        create:
          apiGroups: [""]
          resources: [secrets, configmaps]
          verbs: [create]
        secret:
          apiGroups: [""]
          resources: [secrets]
          resourceNames: [sops-age]
          verbs: [get]
        recipient:
          apiGroups: [""]
          resources: [configmaps]
          resourceNames: [sops-age-recipient]
          verbs: [get, patch]
  roleBindings:
    sops-age:
      roleRef:
        apiGroup: rbac.authorization.k8s.io
        kind: Role
        name: sops-age
      subjects:
        sops-age:
          kind: ServiceAccount
          name: sops-age
          namespace: {{ $rootContext.Release.Namespace }}
  ciliumNetworkPolicies:
    sops-age:
      endpointSelector:
        matchLabels: {app.kubernetes.io/component: sops-age}
      egress:
        kube-apiserver:
          toEntities: [kube-apiserver]
  configMaps:
    sops-age:
      data:
        sops-age.sh: {{ $rootContext.Files.Get "files/sops-age.sh" | toJson }}
  cronJobs:
    sops-age:
      schedule: "*/5 * * * *"
      concurrencyPolicy: Forbid
      jobTemplate:
        spec:
          backoffLimit: 0
          activeDeadlineSeconds: 120
          template:
            spec:
              serviceAccountName: sops-age
              automountServiceAccountToken: true
              restartPolicy: Never
              securityContext:
                runAsNonRoot: true
                runAsUser: 65534
                runAsGroup: 65534
                seccompProfile:
                  type: RuntimeDefault
              containers:
                sops-age:
                  name: sops-age
                  image: {{ $rootContext.Values.sopsAge.image }}
                  command: [bash, /scripts/sops-age.sh]
                  env:
                    NAMESPACE: {{ $rootContext.Release.Namespace }}
                    SECRET: sops-age
                    RECIPIENT_CONFIGMAP: sops-age-recipient
                    HOME: /work # the cache of kubectl
                  securityContext:
                    allowPrivilegeEscalation: false
                    readOnlyRootFilesystem: true
                    capabilities:
                      drop: [ALL]
                  volumeMounts:
                    scripts: {name: scripts, mountPath: /scripts, readOnly: true}
                    work: {name: work, mountPath: /work}
              volumes:
                scripts:
                  name: scripts
                  configMap:
                    name: sops-age
                work: # the private key goes through it: in memory only
                  name: work
                  emptyDir:
                    medium: Memory
{{- end }}
{{- end }}
