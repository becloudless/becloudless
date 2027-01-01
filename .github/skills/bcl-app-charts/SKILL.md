---
name: bcl-app-charts
description: "Use when: working on specific bcl app charts or their integration: Authelia/lldap SSO and OIDC clients (jellyfin, seerr, seafile, paperless, tuwunel/element, sftp, kubernetes apiserver), Gateway API exposure (shared Gateway, ListenerSet, HTTPRoute, TLSRoute, TCPRoute, ExternalAuth forward auth, ReferenceGrant, cert-manager gatewayAPI solver), CloudNativePG + cert-manager CA deadlock, valkey, syncthing relay, mailu, firefox-sync, csi-rclone, Cilium in its own namespace, HelmRelease stuck after an upgrade."
---

# bcl app charts: SSO, exposure, per-app notes

Read [bcl-kube-charts](../bcl-kube-charts/SKILL.md) for chart mechanics and [bcl-kube-operations](../bcl-kube-operations/SKILL.md) before touching a live cluster. Nothing here is applied automatically: charts are published by the maintainer and Flux follows the tracked branch.

Details:
- [references/sso-authelia.md](./references/sso-authelia.md): lldap, Authelia, OIDC clients, apiserver OIDC.
- [references/gateway-api.md](./references/gateway-api.md): Gateway, ListenerSet, routes, forward auth, cert-manager, namespaces.
- [references/apps.md](./references/apps.md): per-app facts (syncthing, seafile, paperless, tuwunel, sftp, jellyfin, seerr, valkey, mailu, ...).

## Rules that apply to every app chart

- Build and read the golden diff as described in `bcl-kube-charts`. Charts are verified by `bcl k chart build` and, when possible, by running the real image in docker (rootless, read-only rootfs, dropped caps). State clearly what was only built and what was run.
- Env vars: the base chart sorts `env` by name, and `$(VAR)` only sees variables defined before it. Name helper variables so they sort first (`BROKER_PASSWORD`, `DB_PASSWORD`, `OIDC_*` before `APP_*`).
- `enableServiceLinks: false` whenever a Service name can collide with an app option (a Service `tuwunel` injects `TUWUNEL_PORT=tcp://...`, seafile has the same issue).
- `checkRequiredValues` treats any `null` in `values.yaml` as required. Use `""` or `{}` for optional keys.
- Certificates get `privateKey: {algorithm: ECDSA, size: 256, rotationPolicy: Always}` from `defaults.resources.certManagerCertificates` of the base chart. A key used as an identity or a CA sets `rotationPolicy: Never`; a consumer that needs RSA (Authelia JWKS signing RS256) sets `algorithm: RSA` and `size`.
- A new `app-*` chart needs `templates/loader.yaml` and `ci/ci-values.yaml` copied from another app chart, a registry entry in the `apps` values, and a docs line.
- Databases: ALWAYS PostgreSQL through the shared `kube/charts/postgresql` chart (CNPG, a `<app>-postgresql` sub-HR with `clients`, `dependsOn` app-cert-manager/app-cnpg/app-longhorn, the app depends on it, egress CNP to `cnpg.io/cluster: <app>-postgresql` port 5432, password from the secret `<app>-postgresql-app` key `password` in a helper env var named so it sorts before the URL, `sslmode=require`), copy `app-vaultwarden`. Never SQLite or an embedded database when the app can use PostgreSQL (even for a small bridge or a single replica): it gets the Longhorn backups (the `default` recurring job group, no CNPG ScheduledBackup) and replicas of the other apps and no PVC to restore. Only an app with no PostgreSQL support (tuwunel: RocksDB) keeps its own storage.
- Image tags: pin by digest when the tag is mutable. A placeholder tag (`0.0.0`) is fine until CI publishes the image: say so.
- Secrets that cannot be generated stay manual per cluster: document the secret name and keys at the top of `values.yaml`.
- Chart-managed objects patched live are reverted by Flux/Helm within minutes. A hand-created object that the chart also renders breaks the next upgrade: delete it once the chart publishes it.
- A HelmRelease adopted from a legacy kustomize apply may keep stale fields in `spec.values` that Helm's three-way merge never removes (e.g. an old `additionalSecrets` entry pointing to a missing secret keeps the pod in `Init`). Compare `kubectl get hr -o yaml` with the golden and JSON-patch `remove` the stale key.
- Flux does not re-run a HelmRelease when only its `valuesFrom` ConfigMap changes unless the ConfigMap has the label `reconcile.fluxcd.io/watch: Enabled`. Otherwise run `flux reconcile hr <name> -n <ns>`.
- An app with a startup check to an external host (SMTP, NTP, OIDC issuer) needs an explicit egress policy: the failure only shows after the pods restart (old pods predate the default-deny policy).

## Forgejo as the private Flux source (`fluxSource`)

Set `apps.forgejo.values.fluxSource.repository` to `owner/repo` (defaults: GitRepository `bcl/infra`, branch `main`; override `sourceNamespace`, `sourceName`, `branch` under `fluxSource`, in the values of the app `forgejo` in app-bcl, which reads them). Point the GitRepository at `ssh://git@forgejo-ssh.<forgejo namespace>/<owner>/<repo>.git` with `secretRef.name: forgejo-flux-source`. Nothing is given by hand or put in Git: the CronJob `forgejo-flux-source` (every 5 minutes) creates the Secret `forgejo-flux-source` in the source namespace (ed25519 `identity` and `known_hosts` scanned from `forgejo-ssh`, trusted on first use), registers its key as a read-only deploy key, and registers a push hook to an internal Receiver whose token comes from a StringSecret. Its Role in the source namespace (create Secrets, get that one) comes from the app-bcl feature `appsForgejoFluxSource`, since app-forgejo's `flux-forgejo` is admin of its namespace only. Flux must allow the cross-namespace Receiver reference when the source is in another namespace.

Bootstrap order, or Flux loses its source: push the Namespace of the Terraform state (backend `kubernetes`) through the current source; `tofu apply` the module `terraform/modules/forgejo-repo`, which creates the repository and the deploy keys of the host groups; `git push` the repository to forgejo; then, in one commit pushed to both remotes, set `fluxSource` and switch the GitRepository. Until the job creates the Secret (up to 5 minutes), the GitRepository fails and Flux keeps its last artifact. Before the repository exists, the job fails and retries without failing the release.

The job only touches what it marks: the Secret label `app.kubernetes.io/managed-by: forgejo-flux-source`, deploy key titles `forgejo-flux-source-<hash of the key>` (titles must be unique per repository, so a replacement gets a new title), hook URLs with the fragment `#managed=forgejo-flux-source` (a fragment, not a query string: Flux matches the full request URI). A changed host key fails the job: delete the Secret to trust the new key (a new deploy key replaces the old). Forgejo v15's API cannot PATCH a hook's signing secret: the job creates a replacement before deleting a stale managed hook. `ssh-keyscan` writes `# host:port SSH-2.0-<version>` banners to stdout: they are filtered, or an upgrade of Forgejo would look like a host key change. The release waits for the Receiver, which needs secret-generator: a stuck secret-generator fails the install, and Flux uninstalls the failed release.

## The sops age key of Flux (`sopsAge` of app-bcl)

The cluster owns the age key, Git follows. app-bcl's Kustomizations get `decryption: {provider: sops, secretRef: {name: sops-age}}` from `defaults.resources.fluxKustomizations`. The feature `sopsAge` (on by default, `templates/features/_sopsAge.tpl`) adds a CronJob `sops-age` in the release namespace, every 5 minutes, with the image `docker/alpine/alpine-age` (age and kubectl). That job runs `files/sops-age.sh`:
- if the Secret `sops-age` (`age.agekey`) does not exist, it creates it, labelled `app.kubernetes.io/managed-by: sops-age`;
- an existing Secret is adopted and never changed: replacing the key means encrypting every file again;
- it then publishes the recipient in the ConfigMap `sops-age-recipient`.

Until the first run, the Kustomization fails on the encrypted files, then recovers on retry. From the cluster folder (the kube context comes from it), run `bcl kube sops-sync [--anchor flux]`. It reads the ConfigMap, replaces the key of the anchor in the root `.sops.yaml`, and runs sops `updatekeys` on the files whose rule includes it, decrypting with the user's own age key. Commit the result. A second run is a no-op.

Pitfalls:
- `age-keygen` 1.4+ generates post-quantum `age1pq1…` keys by default. sops cannot encrypt for them without `age-plugin-pq`, so the job uses `-pq=false`.
- The image tag in `sopsAge.image` exists only after CI publishes `docker/alpine/alpine-age`: publish it before the chart references it.

## CloudNativePG with cert-manager certificates

Apps using user-managed certs have four objects in `kube/apps/<app>/postgresql/`: a CA Certificate (`isCA`, self-signed issuer), server, app and replication Certificates. Symptom of the deadlock: Cluster status `generating streaming replication client certificate: failed to verify certificate: x509: certificate signed by unknown authority`, new instance pods never get a PVC, or a stale `-join` Job shows `Complete` against a deleted PVC.

Cause: the CA secret was deleted and recreated (new CA key), the leaves are signed by the old key and CNPG only checks expiry and DNS names.

Fix without downtime for the running primary:
1. `openssl verify -CAfile ca.crt leaf.crt` to confirm.
2. `kubectl -n <ns> delete secret <app>-postgresql-tls <app>-postgresql-app-tls <app>-postgresql-replication-tls` (never the `*-ca` secret). cert-manager reissues them within seconds.
3. If a stale join Job exists: delete `job <cluster>-<N>-join` and `pod <cluster>-<N>`.

The CA certificates carry `privateKey.rotationPolicy: Never`. Rule: never delete a `*-postgresql-ca` secret.

## HelmRelease upgrade stuck: checklist

1. `kubectl describe pod`: a missing secret usually means a stale value (above) or a secret that the chart's `-pre` release should create.
2. Process crashes at startup on an external dependency: default-deny egress missing (see network policy rules in `bcl-kube-charts`). Test from the pod with the exact host and port the app logs.
3. When an authenticated mail client times out, check each hop: the front proxies authenticated submission (465/587) to the backend on port 10025, which needs its own egress and ingress rules in addition to port 25.
4. `Unable to create required cluster objects` on a CNPG Cluster: the certificate deadlock above.
5. Changing `targetNamespace` of an existing release makes helm-controller reinstall: risky on a live cluster.
6. A `dependsOn` on an app that is not enabled in the group blocks forever (the registry does not filter).
7. A claim `Terminating` right after its creation: an upgrade failed (ex: the volume could not be provisioned yet) and `cleanupOnFail` deleted the objects it had just made, while the pod holds the claim; every retry then times out on `status: 'Terminating'`. Check the PV is `onDelete: retain`, delete the pods using the claim, then `flux reconcile hr <name> -n <ns> --force` (seen live on an NFS claim).
