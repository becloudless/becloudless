[![Release](https://github.com/becloudless/becloudless/actions/workflows/daily-release.yaml/badge.svg)](https://github.com/becloudless/becloudless/actions/workflows/daily-release.yaml)

# BeCloudLess

Build and maintain your own infrastructure easily, from zero to enterprise level infrastructure using only free, open-source and self-hosted software.


BeCloudLess only do, with an opinionated architecture, the glue between awesome free, open source and self-hosted software, to make what can be (seen as) a complex infrastructure, a dead simple stack to use.

# Project status

BeCloudLess is in early development.
It's used in production by the author, but the architecture is not stable yet and breaking changes can occur anytime.
Stable architecture and self migration is only planned for V1.

# Key concept

BeCloudLess is meant to ease your installation of physical devices (laptop, desktops, servers, TVs, ...), till running a full-fledged infrastructure,
with all needed services to be independent of well known companies, like google, amazon, microsoft, apple, facebook, etc.,

Yes, open source is so powerful that you can be your own Google. 

# Supported apps

Every app is a Helm chart in [kube/charts](kube/charts) (`app-<name>`), deployed by Flux, behind the same Gateway, with single sign-on (Authelia + lldap)
and default-deny network policies. Each one replaces a service that is not free, not open source, cloud based or a closed environment.
The groups of apps (`minimal`, `cluster`, `all`, ...) and the status of each one are in the [apps documentation](website/content/docs/kubernetes/apps.md).

## For the users

| App | What it does | Replaces |
|---|---|---|
| [Immich](https://immich.app) | Photos and videos backup, albums, face and object search | Google Photos, iCloud Photos, Amazon Photos |
| [Jellyfin](https://jellyfin.org) | Media server for movies, series and music | Netflix, Spotify, Plex (closed, with an account), Disney+ |
| [Seerr](https://github.com/seerr-team/seerr) | Requests of movies and series by the users, wired to Jellyfin | The discover and request features of Plex and of the streaming catalogs |
| [Sonarr](https://sonarr.tv), [Radarr](https://radarr.video), [Lidarr](https://lidarr.audio) | Media management of the series, movies and music libraries: organize and rename the files, upgrade their quality, follow the series, movies and artists you want and fetch their new releases through a download client | Sorting, renaming and upgrading a media library by hand, the watchlists of the streaming services |
| [Prowlarr](https://prowlarr.com) | The indexers (trackers, usenet) of Sonarr, Radarr and Lidarr, kept in one place and synced to them | Adding and fixing the same indexers by hand in each app |
| [qBittorrent](https://www.qbittorrent.org) | The BitTorrent download client, with a web UI behind your login | A torrent client installed on each computer, seedboxes |
| [Frigate](https://frigate.video) | Records the IP cameras and detects people, cars and animals, with a live view behind your login | Cloud cameras subscriptions, the apps of the camera makers |
| [Seafile](https://www.seafile.com) | File hosting, sync and sharing | Dropbox, Google Drive, OneDrive, iCloud Drive |
| [Syncthing](https://syncthing.net) | Continuous file synchronization between the devices of a user (one instance each, with a private relay) | Dropbox, Google Drive and Resilio Sync (closed) for the sync of the devices |
| [Paperless-ngx](https://docs.paperless-ngx.com) | Scanned documents with OCR, full text search, tags | Evernote, Google Drive search, Adobe Acrobat OCR, paid document scanners |
| [Vaultwarden](https://github.com/dani-garcia/vaultwarden) | Password manager, compatible with the Bitwarden clients | 1Password, LastPass, Dashlane, Bitwarden cloud |
| [Vikunja](https://vikunja.io) | To-do lists and projects (list, kanban, gantt), CalDAV | Todoist, Microsoft To Do, Trello, Asana, Google Tasks |
| [Firefox Sync](https://github.com/mozilla-services/syncstorage-rs) | Storage of the bookmarks, history, passwords and tabs synced by Firefox | The Mozilla servers of Firefox Sync (the data is yours, the accounts stay the Mozilla ones) |
| [SFTP](kube/charts/app-sftp) | One chrooted directory per user over SFTP, SSH key + second factor | Cloud file drops, FTP hosting |
| [Homer](https://github.com/bastienwirtz/homer) | The home page with the links of all the apps | Google apps launcher, bookmarks of the vendors |

## Chat and email

| App | What it does | Replaces |
|---|---|---|
| [Tuwunel](https://github.com/matrix-construct/tuwunel) + [Element](https://element.io) | Matrix homeserver and web client: chat, rooms, voice and video calls | WhatsApp, Signal, Messenger, Slack, Teams, Discord, Google Meet |
| [LiveKit](https://livekit.io) | Media server of the calls of the Matrix clients | Zoom, Google Meet, Teams (video calls) |
| [mautrix-signal](https://github.com/mautrix/signal), [mautrix-whatsapp](https://github.com/mautrix/whatsapp), [mautrix-gmessages](https://github.com/mautrix/gmessages) | Bridges the Signal, WhatsApp and Google Messages (SMS, RCS) chats of a user into Matrix rooms | The closed apps themselves, one inbox instead of several |
| [Postmoogle](https://github.com/etkecc/postmoogle) | Emails received and sent from Matrix rooms | The shared mailboxes and email integrations of Slack, Teams or Gmail |
| [Mailu](https://mailu.io) | Full mail server: SMTP, IMAP, webmail, spam filter, DKIM | Gmail, Outlook.com, iCloud Mail, Google Workspace, Microsoft 365 |
| [ntfy](https://ntfy.sh) | Push notifications on the phone, UnifiedPush for Element X, no Google or Apple server | Firebase Cloud Messaging, Pushover, PagerDuty (phone alerts) |

## Development

| App | What it does | Replaces |
|---|---|---|
| [Forgejo](https://forgejo.org) | Git hosting, pull requests, issues, container and package registry, SSO | GitHub, GitLab.com, Bitbucket, Docker Hub (private images) |
| Forgejo runner | CI jobs of the workflows, started on demand, nothing runs while no job waits | GitHub Actions, GitLab CI, CircleCI |

## Observability

| App | What it does | Replaces |
|---|---|---|
| [Prometheus](https://prometheus.io), Alertmanager and [Grafana](https://grafana.com/oss/grafana/) | Metrics, dashboards and alerts (to the phone through ntfy or to a Matrix room) | Datadog, New Relic, Grafana Cloud, CloudWatch |
| [Loki](https://grafana.com/oss/loki/) + [Alloy](https://grafana.com/oss/alloy-opentelemetry-collector/) | Logs of all the pods, read in Grafana | Datadog Logs, Splunk, Papertrail, CloudWatch Logs |
| PushProx | Lets Prometheus scrape the machines behind a NAT, without opening a port | Cloud agents that push to a vendor |

## Identity and security

| App | What it does | Replaces |
|---|---|---|
| [lldap](https://github.com/lldap/lldap) | The user directory of the whole installation (users, groups) | Google accounts, Microsoft Entra ID, Okta, Auth0 |
| [Authelia](https://www.authelia.com) | Single sign-on (OIDC) and two-factor authentication in front of every app | "Sign in with Google / Microsoft", Okta, Auth0, Cloudflare Access |
| Su | Admin rights of an app gained on demand for one hour, and logged | Standing admin accounts, privileged access management products (CyberArk) |
| [cert-manager](https://cert-manager.io) | TLS certificates, issued and renewed automatically | Paid certificates, AWS Certificate Manager, Cloudflare certificates |
| [Kyverno](https://kyverno.io) | Policies on the pods (non root, read only filesystem, no host access) | Managed policy services (Azure Policy, GKE Policy Controller) |
| [External Secrets](https://external-secrets.io), secret generator | Secrets generated in the cluster and copied where they are needed | AWS Secrets Manager, HashiCorp Vault Cloud, Azure Key Vault |

## Platform

| App | What it does | Replaces |
|---|---|---|
| [Flux](https://fluxcd.io) | GitOps: the cluster is what the git repository says | Managed deployment services (Harness, Octopus Deploy, the CD of the cloud vendors) |
| [Cilium](https://cilium.io) and the Gateway API | Network, default-deny policies, the Gateway that exposes the apps with TLS | Cloud load balancers and VPC firewalls (AWS ALB, GCP Cloud Load Balancing) |
| Edge | Entry point of the cluster through VPS nodes and WireGuard tunnels, the address of the clients kept | Cloudflare Tunnel, ngrok, a router with open ports |
| [Longhorn](https://longhorn.io), [CloudNativePG](https://cloudnative-pg.io) | Replicated volumes with backups, PostgreSQL clusters with backups and replicas | EBS / Persistent Disk, RDS / Cloud SQL |
| Backup and restore | The volumes and the secrets of an app are restored from the backups on a new cluster | Cloud backup services (AWS Backup, Backblaze/Veeam subscriptions) |
| [kured](https://kured.dev), [descheduler](https://github.com/kubernetes-sigs/descheduler), metrics-server | Safe node reboots, rebalancing, resource metrics | The automatic upgrades and autoscaling of managed Kubernetes (GKE, EKS, AKS) |
| CSI rclone, Intel GPU plugin | Volumes from an SFTP server, GPUs shared with the pods (transcoding, machine learning) | Cloud storage classes, GPU instances |

Not every app is enabled in every cluster: a cluster picks the groups and the apps it needs in its `bcl` release.

# Architecture
