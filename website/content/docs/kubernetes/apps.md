+++
title = "Apps"
weight = 10
description = "Full inventory of managed applications"
+++

All applications are defined under `kube/apps/`, one directory per app.

## App Inventory

| App | Category | Description |
|---|---|---|
| `alertmanager-matrix` | Observability | Receiver of Alertmanager that posts the alerts in a Matrix room of `tuwunel` (notifications on the phone with Element X) |
| `authelia` | Security | Single sign-on (SSO) and two-factor authentication proxy |
| `bcl` | Platform | BeCloudLess internal cluster services |
| `cert-manager` | Security | Automatic TLS certificate issuance (Let's Encrypt / internal CA) |
| `cert-manager-config` | Security | Issuers and ClusterIssuers for cert-manager |
| `cilium` | Networking | eBPF-based CNI, network policies, and kube-proxy replacement |
| `cnpg` | Storage | CloudNativePG operator for PostgreSQL clusters |
| `coredns` | Networking | Cluster DNS resolver |
| `descheduler` | Platform | Rebalances pods across nodes based on policy |
| `element` | Productivity | Web client of Matrix (Element Web), for tuwunel |
| `external-secrets` | Security | Syncs secrets from external stores into Kubernetes Secrets |
| `external-snapshotter` | Storage | CSI volume snapshot controller and CRDs |
| `firefox-sync` | Productivity | Self-hosted storage for Firefox Sync (Mozilla accounts, data on your own server) |
| `flux` | Platform | Flux CD GitOps controllers |
| `gitea` | DevOps | Self-hosted Git service and container registry |
| `homer` | Dashboard | Static application dashboard / home page |
| `immich` | Media | Self-hosted photo and video backup (Google Photos alternative) |
| `jellyfin` | Media | Self-hosted media server (Netflix alternative) |
| `kured` | Platform | Reboots the nodes one at a time once an upgrade is pending, blocked while a node or the control plane is in trouble |
| `kyverno` | Security | Kubernetes policy engine (admission controller) |
| `kyverno-config` | Security | Kyverno ClusterPolicies |
| `livekit` | Productivity | Media server (SFU) of the Matrix calls of `tuwunel` (required by it) |
| `lldap` | Security | Lightweight LDAP server (user directory for SSO) |
| `loki` | Observability | Logs of the pods (Loki, collected by Alloy on every node), read in Grafana |
| `longhorn` | Storage | Distributed block storage for Kubernetes |
| `longhorn-config` | Storage | Longhorn StorageClass and backup targets |
| `mailu` | Email | Self-hosted email stack (SMTP, IMAP, webmail) |
| `metrics-server` | Platform | Kubernetes resource metrics (used by HPA and `kubectl top`) |
| `mautrix-gmessages` | Productivity | Bridge between Google Messages (SMS and RCS) and the Matrix homeserver `tuwunel` (each user pairs its phone as a Messages for web device, the chats become Matrix rooms) |
| `mautrix-signal` | Productivity | Bridge between Signal and the Matrix homeserver `tuwunel` (each user links its account as a Signal device, the chats become Matrix rooms) |
| `mautrix-whatsapp` | Productivity | Bridge between WhatsApp and the Matrix homeserver `tuwunel` (each user links its account as a WhatsApp Web device, the chats become Matrix rooms) |
| `multus` | Networking | Meta-CNI plugin for attaching multiple network interfaces to pods |
| `multus-config` | Networking | NetworkAttachmentDefinitions for Multus |
| `ntfy` | Observability | Self-hosted notification server: the critical alerts of Alertmanager on the phone, and the UnifiedPush distributor (Matrix push gateway) of Element X, with no Google or other server. Groups `prometheus` and `matrix` (default alert receiver of `prometheus`, default push gateway of `tuwunel`) |
| `paperless` | Productivity | Document management with OCR and full text search (Paperless-ngx), SSO with Authelia |
| `edge` | Networking | Entry point of the cluster through the edge nodes (WireGuard tunnels the cluster dials, the address of the clients kept with the PROXY protocol), and of the LAN; also the way out of the torrent client (SOCKS5 through an edge node) |
| `prometheus` | Observability | Prometheus + Grafana monitoring stack |
| `pushprox` | Observability | Proxy that lets Prometheus scrape the targets it cannot reach (nodes behind a nat), behind Authelia with the group `app_pushprox` |
| `renovate` | DevOps | Automated dependency update PRs |
| `seafile` | Productivity | Self-hosted file sync and share (Dropbox alternative), SSO with Authelia |
| `secret-generator` | Security | Generates random secrets and stores them as Kubernetes Secrets |
| `seerr` | Media | Overseerr/Jellyseerr media request management |
| `sonarr` | Media | Series manager (follows the series, searches the new episodes, PostgreSQL, behind Authelia with the group `app_sonarr`) |
| `radarr` | Media | Movies manager (same as `sonarr`, group `app_radarr`) |
| `lidarr` | Media | Music manager (same as `sonarr`, group `app_lidarr`) |
| `pinchflat` | Media | YouTube channels and playlists downloader (Pinchflat-NGX, the videos are in the `YouTube` folder of the library of `jellyfin`), SSO with Authelia |
| `frigate` | Security | NVR: records the cameras of the cluster values and detects objects (recordings on the NAS, `nfs-media` of `csi-nfs`), behind Authelia with the groups `app_frigate` (viewer) and `app_frigate_admin` (admin, not given by `apps: all`) |
| `prowlarr` | Media | Indexers of `sonarr`, `radarr` and `lidarr`, which it registers and syncs (deploy the four together, group `app_prowlarr`) |
| `sftp` | Productivity | SFTP server over TLS on the Gateway (one chrooted directory for each lldap user of `app_sftp`, login with an SSH key and the approval of Authelia, with its second factor) |
| `stalwart` | Email | **NOT READY, do not use** (use `mailu`): all-in-one mail server (SMTP, IMAP, JMAP, web UI) with an embedded database, mail ports public on the Gateway |
| `syncthing` | Productivity | Continuous file synchronization (one instance for each user, web UI behind Authelia, and a public relay on TCP 22067 of the Gateway) |
| `terraform` | Platform | Terraform runner for cloud resources |
| `traefik` | Networking | Ingress controller and reverse proxy |
| `traefik-config` | Networking | Traefik middlewares and IngressRoute defaults |
| `tuwunel` | Productivity | Private Matrix homeserver (chat and video calls with LiveKit, no federation), SSO with Authelia |
| `vaultwarden` | Productivity | Password manager (Bitwarden compatible server), SSO with Authelia |
| `vikunja` | Productivity | To-do lists and projects (kanban, gantt, reminders, CalDAV), SSO with Authelia |
| `vpa` | Platform | Vertical Pod Autoscaler: sizes the requests of the containers from their usage (`kubectl get vpa -A`). A policy of `kyverno` generates a VPA for every Deployment, StatefulSet and DaemonSet, in `InPlaceOrRecreate` mode by default (`InPlace` for the DaemonSets, never evicted): the running pods are resized in place, or evicted and created again with the requests when they cannot be (workloads of 2 replicas or more only; the limits are not changed, the workloads with an HPA are sized on the memory only). The annotations `vpa.bcl.tf/update-mode` (`Off`, `Initial`, `InPlaceOrRecreate`...) and `vpa.bcl.tf/skip` of a workload change its VPA. Alerts, metrics and the Grafana dashboard `VPA recommendations` (requested against recommended) with `prometheus` |
| `whoami` | Networking | Request echo server to check the Gateway, TLS and the Authelia forward auth headers |

## App Directory Layout

Each app directory typically contains:

```text
kube/apps/<app-name>/
├── kustomization.yaml     # Flux Kustomization or HelmRelease entry point
├── helmrelease.yaml       # Helm release definition (if Helm-based)
├── configmap.yaml         # App configuration
└── ...
```

