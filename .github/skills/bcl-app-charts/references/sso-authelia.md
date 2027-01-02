# Authelia, lldap, OIDC clients

## Wiring

- Authelia uses the LDAP backend against lldap. A `file` backend gives "user not found" for lldap-only users, and `claims_policies.*.custom_claims.*.attribute` only works with the LDAP backend (the file backend crash-loops with "not a known attribute").
- The bind user `authelia` is created by `lldap-post`; its password is a generated StringSecret `lldap-authelia`, copied into the authelia namespace by external-secrets (SecretStore `lldap` in the authelia namespace with `remoteNamespace: lldap`, ServiceAccount `lldap-reader`, Role/RoleBinding in the lldap namespace created by `lldap-pre`).
- lldap custom attribute names cannot contain `_` (use `immichquota`, not `immich_quota`). Claim names keep their underscores.
- `lldap-post` deletes every user and group that is not declared (`DO_CLEANUP`). Before adopting an existing lldap database, list its users and groups and declare all of them (`config.lldapUsers`, `lldapBootstrap.groups` = union with the chart default), otherwise they are deleted.
- The `lldap-post` Job name is a hash of `lldapBootstrap` + `lldapUsers` + `suApps` only. Job spec changes need a `global.lldapBootstrap.revision` bump (immutable fields).
- Users are declared once in `config.lldapUsers` of the `apps` chart; they reach every app as `global.lldapUsers` through the global-values ConfigMap (lldap-post and syncthing use it).
- JWKS: mounted from the cert-manager secret `authelia-jwks` via `secret.additionalSecrets` (`/secrets/authelia-jwks/tls.{key,crt}`). LDAPS goes through the Let's Encrypt certificate of `lldaps.<domain>`.
- Manual per cluster (authelia namespace): secret `authelia` (`notifier.smtp.password.txt`, `authentication.ldap.password.txt`, `storage.encryption.key`) and `authelia-oidc` (`oidc.client.<name>.value`).
- Authelia needs UDP 123 egress (NTP) and SMTP egress under default deny.
- A value starting with `{{ ... }}` must be quoted in YAML.

## Adding an OIDC client (checklist)

1. Authelia `oidcClients` entry (client id, secret value in `authelia-oidc`, redirect URIs, scopes, auth method, PKCE) and an lldap group `app_<name>` in `lldapBootstrap.groups` (bump `lldapBootstrap.revision`).
2. The app side reads the secret from its own namespace. If it must come from another namespace, use an external-secrets SecretStore with a ServiceAccount and a Role in the source namespace (as authelia does for lldap, seerr for jellyfin).
3. Public clients (`public: true`, no secret, client id = key) exist for CLI tools such as kubelogin.
4. Test the issuer URL without trailing slash (`https://authelia.<domain>`), and the exact redirect URI the app sends.

Per-app OIDC facts:
| App | Redirect / auth specifics |
|-----|---------------------------|
| seafile | `client_secret_basic`, no PKCE. SSO users are regular users only; a local admin `admin@<domain>` has a generated `admin-password`. |
| paperless | PKCE S256, `client_secret_basic`, callback `/accounts/oidc/authelia/login/callback/`, scope `groups`. `PAPERLESS_DISABLE_REGULAR_LOGIN` removes the form and `/admin/login/` redirects to it: no web login for a local admin, only API (basic auth/token). SSO `adm_paperless` becomes superuser; groups sync by name (create group `app_paperless` in the app by hand). |
| vaultwarden | callback `/identity/connect/oidc-signin` (the server, for every client app), PKCE S256, `client_secret_basic`, scopes `openid profile email` (the userinfo gives `email_verified` and `preferred_username`). `SSO_ONLY` removes the email + master password login, the master password still unlocks the vault. |
| vikunja | callback `/auth/openid/authelia` (the web app, `authelia` is the key of the provider in the `VIKUNJA_AUTH_OPENID_PROVIDERS_*` env vars), no PKCE (not supported), `client_secret_basic`, scopes `openid profile email`, `FORCEUSERINFO` (username and email come from the userinfo). `AUTH_LOCAL_ENABLED=false` removes the password login. |
| pinchflat | callback `/auth/oidc/callback` (`OIDC_REDIRECT_URI` fixed), PKCE, `client_secret_basic`, scopes `openid email profile`; all three of `OIDC_ISSUER`/`OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET` or startup fails. |
| tuwunel | callback `/_matrix/client/unstable/login/sso/callback/<client_id>` (ends with the client id), `claims_policy` id_token, `client_secret_post`, response modes `form_post` + `query`. Users = `preferred_username`; the first SSO user is admin. |
| seerr | upstream preview OIDC image (mutable tag, pinned digest). Config only in `settings.json` (`main.oidcLogin`, `main.applicationUrl`, `oidc.providers[]`). Redirects `/login` and `/profile/settings/linked-accounts`. Default auth `client_secret_post`. |
| sftp | device flow client (`urn:ietf:params:oauth:grant-type:device_code`, confidential, dummy https redirect); the introspection endpoint needs `username` equal to the ssh user. |
| jellyfin | plugin `9p4/jellyfin-plugin-sso` (archived), see [apps.md](./apps.md). |
| kubernetes apiserver | public client `kubernetes`, redirect `http://127.0.0.1:8000` and `:18000` (kubelogin `--oidc-redirect-url-hostname=127.0.0.1`). |

## Admin on demand (app-su)

- There is no `role_admin`: the default OIDC access is `app_<id>` only, apps map their administrators to the group `adm_<id>`, and the
  forward-auth rules of authelia use `app_<name>` too (the UIs: `app_lldap`, `app_longhorn`...), which `apps: all` gives.
- Opt in per app: add its id to `suApps` of the three charts `app-su`, `app-lldap` and `app-authelia` (keep them in sync; a cluster removes one it does not install with `suApps: {<id>: null}` in each). In `app-su` the entry has `url` (`https://<id>.<domain>/` by default, `""` for an app without web UI such as `kube`), `logoutPath` (the logout
  of the app, where the user lands after the elevation so that its next SSO login reads the new groups) and `hint` (what the user must do to make the elevation effective, shown next to the app); the id is the name of the groups (ex `grafana` for the app `prometheus`). In `app-lldap` and `app-authelia` only the ids are used (`{}`).
- Groups: `app_<id>` of every app via `apps: all` of the user (not `lldapBootstrap.allAppsExcluded`: one-factor and pushprox), `su_<id>` / `su_all` (may elevate, static, from `su:` of the user in `config.lldapUsers`: `all` or a list of app names; the user
  needs `app_<id>` too), `adm_<id>` (admin now; runtime, written by app-su, 1h fixed). `lldapBootstrap` declares `su_*` and `adm_*` from
  `suApps` of app-lldap (the bootstrap deletes undeclared groups); the lease is the list attribute `suleases` (`<id>=<RFC3339 expiry>`), kept by
  the bootstrap. The `su` lldap user (`lldap_admin`, secret `lldap-su`) is created by `lldap-post`, copied to the `su` namespace like
  `lldap-authelia`.
- The service: `docker/misc/app-su` (Go, `app.scaling.standard.replicas` pods; every pod runs the reconciler, which re-reads a user's leases before
  rewriting them or changing group membership; OIDC client `su` with scopes `groups`, `oidcClients.su.suGroups: true` adds the
  `su_<id>` of `suApps` of app-authelia), chart `app-su`, exposed on `su.<domain>` without forward auth.
- Re-authentication: both flows send `prompt=login` (web: `AuthorizationURL` of app-su; CLI: `oidclogin.Options.Prompt` in `bcl su`) and
  app-su checks `auth_time` of the ID token (web: not before the start of the su login, sealed in the login cookie; API: at most 5 min old;
  30 s of clock skew). Authelia re-asks only the password: `prompt=login`/`max_age` show a password form, `auth_time` is the latest of
  the two factors and `amr` accumulates, so a fresh second factor can not be required nor proven (becloudless#902, upstream
  authelia#2027). Do not use `max_age=0` on 4.39.28 (authelia#13827: never satisfied). An old `bcl` (no prompt) gets 401 from a new app-su.
- To add an app: its id in `suApps` (see above), map `adm_<id>` to its admin role (claim `groups`), re-test that it applies the claims at every
  login. Not covered (no group mapping): seafile (admin set in its panel), vaultwarden (no admin
  page). Mapped: longhorn (no claim: the access rules of authelia give `app_longhorn` GET/HEAD/OPTIONS only and everything to `adm_longhorn`, with `refresh_interval: always`), frigate (no claim: the forward auth sends the groups in `Remote-Groups`, `role_map` of Frigate maps `adm_frigate` to admin and `app_frigate` to viewer, read at every request), forgejo (`adminGroup: adm_forgejo` of the login source, `groups` scope), immich (Authelia attribute `immich_role` computed from `adm_immich`), tuwunel (no claim: the admin is the membership of the room `#admins`, the CronJob `tuwunel-adminsync` of app-tuwunel syncs it from `adm_tuwunel` every minute through the appservice bot `adminsync`, read-only lldap user `tuwunel`; the bot needs a password to count as an active admin, else tuwunel refuses to revoke the last human admin), mailu (header auth, no claim: the CronJob `mailu-adminsync` of app-mailu sets `global_admin` of `<id>@<domain>` through the API v1 from `adm_mailu` for the members of `app_mailu` every minute, read-only lldap user `mailu`; `admin` and `authelia` are protected, accounts not created yet wait).

## API server OIDC (serverKube role)

`bcl.role.serverKube.oidc.enable` writes `/etc/kubernetes/authentication-config.yaml` (`apiserver.config.k8s.io/v1`) and the kubeadm `extraArgs`/`extraVolumes`. Usernames and groups are prefixed `oidc:`; `oidc:adm_kube` (on demand with app-su, app `kube`) maps to cluster-admin and `oidc:app_kube` to `view` in `app-kube`; the client `kubernetes` accepts `app_kube`. The token carries the groups until it expires: `kubectl oidc-login clean` after an elevation. Keep `admin.conf` of a control-plane node as the break-glass.
- The CA is inlined from `pkgs.cacert` `ca-no-trust-rules-bundle.crt`: the host `/etc/ssl/certs` symlinks are broken inside the kubeadm apiserver pod, and `security.pki.caBundle` has `TRUSTED CERTIFICATE` blocks that Go ignores.
- The file is read at apiserver start only: a change needs an apiserver restart.
- The container kubelet node role is not covered.

## Forward auth

Cilium ingress has no forward auth. Use the Gateway API `ExternalAuth` HTTPRoute filter, see [gateway-api.md](./gateway-api.md). Authelia side: `server.endpoints.authz.ext-authz.implementation: ExtAuthz` and a ReferenceGrant listing every consumer namespace.

Per-user rules (syncthing UIs): `domain_regex ^(?P<User>[a-z0-9-]+)\.syncthing\.<quoted domain>` with policy `two_factor` and no `subject`: the named group `User` is itself compared to the username. `subject: user:{user}` is not a placeholder (literal user `{user}`, always 403 `Access ... is forbidden to user '<name>'` in the Authelia log).

## Startup self-configuration pattern

Apps without declarative config (jellyfin wizard, seerr settings) use an init container or sidecar with a script in a ConfigMap that completes the setup through the app's API, idempotently, and loops (hourly) to revert UI drift. Verify against a mock server when no real instance is available and say so.
