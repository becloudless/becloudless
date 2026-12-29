---
name: bcl-kube-operations
description: "Use when: diagnosing or repairing a live bcl Kubernetes cluster (Flux HelmRelease/Kustomization failing or stuck, cert-manager certificate pending, CloudNativePG replica or certificate problems, Longhorn volume attach/replica problems, etcd timeouts, Cilium drops, default-deny regressions) and when planning a cutover/migration of apps between Flux Kustomizations and Helm releases without losing data. Read-only diagnosis first, mutation only with approval."
---

# Kubernetes operations in bcl

Read [bcl-agent-workflow](../bcl-agent-workflow/SKILL.md) first: diagnosis is read-only; every patch, delete or apply on a live cluster needs the maintainer's approval, and the fix must also land in the repo (chart or cluster values).
Chart authoring: [bcl-kube-charts](../bcl-kube-charts/SKILL.md).

## Access

- A new terminal has an empty `KUBECONFIG`: export the cluster's kubeconfig first (cluster repos keep them in a git-ignored `.kube/`).
- A control-plane node also works over ssh: `ssh <node> sudo kubectl --kubeconfig /etc/kubernetes/admin.conf <args>`. Quote remote arguments with `printf '%q '` when wrapping kubectl.
- Cilium: `kubectl -n <cilium-ns> exec ds/cilium -- cilium-dbg endpoint list`, `hubble observe --verdict DROPPED` per agent. etcd images have no shell: call `etcdctl` directly with explicit `https://<ip>:2379` endpoints and the certs under `/etc/kubernetes/pki/etcd`. Prometheus scrapes etcd (`job="kube-etcd"`, plain HTTP `<node-ip>:2381`): `etcd_server_leader_changes_seen_total`, `etcd_disk_wal_fsync_duration_seconds`, `etcd_network_peer_round_trip_time_seconds`.

## Diagnosis flow (read-only)

1. `kubectl get hr,ks -A | grep -v True`, then `kubectl describe hr <name>`: look at `dependsOn` (a failing `-pre` blocks the app), the last error, and whether the HelmRelease is suspended.
2. Pods: `kubectl get pods -A | grep -v Running`, `describe pod` events, `logs --previous`. A pod stuck in `Init` often waits for a Secret/ConfigMap/PVC; `ContainerCreating` for hours often is a volume attach problem.
3. Networking symptoms after a policy rollout: default deny breaks DNS first (allow-dns), then startup checks to external hosts, then webhooks. Use hubble drops per node.
4. Compare live objects with the chart golden (`ci/ci-result.yaml`): leftover fields from older owners survive Helm adoption.
5. Report root cause, evidence, and which part needs the maintainer (commit/push, apply, DNS, port forward).

## Known failure signatures

| Symptom | Cause | Fix |
|---|---|---|
| Certificate pending, challenge self-check `no such host` | public DNS name missing, port 80 not forwarded, or the Gateway has no external address (no LB IP/BGP/pool) so HTTP-01 cannot be served | fix DNS/forwarding/LB pool in the infra code, not by editing the Certificate |
| CNPG replica `Running 0/1`, log `requested WAL segment ... has already been removed` | replica lost WAL and there is no archive | delete the instance PVCs (`-l cnpg.io/cluster=<c>,cnpg.io/instanceName=<pod>`) and pod, the operator re-clones. The `replica-repair` CronJob of `app-cnpg` automates it (also corrupt slot / corrupt WAL cases; DRY_RUN env to test; opt out with annotation) |
| CNPG Cluster stuck `x509: certificate signed by unknown authority` while generating the replication client cert | CA Secret was deleted and recreated, leaf certs are signed by the old CA (upstream CNPG issue 10433) | delete only the 3 leaf secrets (`<app>-postgresql-tls`, `-app-tls`, `-replication-tls`), never the `*-ca` secret; delete a stale `-join` Job and pod; verify with `openssl verify -CAfile ca.crt leaf.crt` |
| A kured drain is followed within a minute by another node NotReady (console: iSCSI `connectionN:0: ping timeout`, SSH times out, VM at full CPU), etcd slow, API timeouts, the drain fails | the other nodes could not take the evicted pods and volumes (`KubeMemoryOvercommit` was firing), and kured ignored it and the still pending `KubeNodeNotReady` | The nodes had no `systemReserved`/`kubeReserved` (bcl kubelet options now reserve the static pods and the OS) and the requests did not fit: lower the VPA caps or the replicas (`config.scaling`). `app-kured` blocks on `KubeNodePressure` and on pending alerts (`alertFiringOnly: false`), not on `KubeMemoryOvercommit` (requests vs the nodes minus the biggest: always firing on a small cluster). A hung VM needs `virsh reset` on its host (with approval) |
| After a node drain (kured), the new CNPG primary logs `Primary lease not yet acquired` for ~3 min, the app has no database | without a PodDisruptionBudget the drain evicts the old primary during the switchover; the eviction is a smart shutdown that keeps the lease until the pooled clients disconnect or `smartShutdownTimeout` (180s before CNPG 1.31) | the `postgresql` chart sets `enablePDB` when `instances > 1` and `smartShutdownTimeout: 0`; check both on the live `Cluster` |
| RWO pod `ContainerCreating`, `FailedAttachVolume ... attachmentID csi-...` | leaked `csi-attacher` ticket in Longhorn `volumeattachments.longhorn.io` for the old node | remove that ticket with a JSON patch guarded by a `test` op on `/spec/attachmentTickets` node; the `attachment-repair` CronJob of `app-longhorn` automates it |
| Cilium `install-cni-binaries` is OOMKilled during an upgrade; rescheduled workloads get Longhorn attach timeouts | the pod's admission-time memory limit can be much lower than the DaemonSet's limit (the default VPA policy derives it from the request) | compare the live pod and DaemonSet resources, then raise `cni.resources.requests.memory` in `app-cilium`; check the Cilium rollout and storage attachments before touching any volume. If Flux itself is down because of it (`source-controller` on a node without network), it cannot apply the chart: patch the same request on the DaemonSet by hand (`kubectl -n cilium patch ds cilium`), with approval |
| Longhorn volume stuck `attaching`, `cannot find disk name for replica` | a disk was re-initialised (new UUID), replica points to the old disk | delete the stale replica only if another healthy replica exists (automated in `attachment-repair`) |
| HelmRelease upgrade stuck, pod `Init` on a missing secret | leftover legacy values on the adopted HelmRelease | JSON-patch the leftover key |
| App fails at start with `i/o timeout` to an external host | missing egress rule under default deny | add `toFQDNs` egress in the app chart |
| Main container is OOMKilled but the pod stays Running and unready | container has `restartPolicy: Never`, while other containers keep running; the ReplicaSet still counts the pod and the descheduler's restart threshold is not reached | use native sidecars (`initContainers` with `restartPolicy: Always`) so they stop with the main container; do not make a sidecar startup probe wait for the main container, which cannot start until that probe succeeds |
| Pinchflat OOM during bulk source imports | node OOM logs showed the app and many yt-dlp/QuickJS processes killed together | inspect node memory and worker concurrency; the chart sets `YT_DLP_WORKER_CONCURRENCY=1` per queue, whose effect must be checked after rollout |
| Jellyfin FFmpeg exits 187 with VA-API device creation failure | a Running `ffmpeg-over-ip` worker can lack `/dev/dri` despite its GPU request: on containerized kubelets, workers started before the GPU plugin registered and the kubelet checkpoint had no pod allocations | check `/dev/dri`, kubelet startup ordering, its device-plugin checkpoint and the worker's runtime device spec; the chart's startup probe restarts GPU-less workers instead of exposing them, and recreating a worker after plugin registration restored QSV encoding |
| Authenticated SMTP times out inside the mail stack | policies only allowed port 25 between components | allow the submission proxy port too |
| `kubectl` through the Gateway (public API name) hits `TLS handshake timeout` from time to time, mostly the first call after a while; the node address works | a Gateway route to a Service whose endpoints are node addresses (the TLSRoute to `kubernetes`): with the iptables masquerade, the envoy reaching the apiserver of its own node is masqueraded and the large replies are dropped until the kernel learns the MTU (10 min); with the eBPF one, on some clusters, every connect to another node fails (`cx_connect_fail` in `cilium-dbg envoy admin clusters`, becloudless#832) | the route goes to the pod `apiserver-proxy` (`app-kube`): no node address behind the Gateway |
| `flux reconcile` ok then "server was unable to return a response in the time allotted", controllers restarting | not Flux: a hung etcd member (ping and TCP answer, ssh/logs time out) | `etcdctl endpoint status -w table`; quorum ok means do not restart/remove/defrag anything without approval; defrag is a candidate when most of the DB is free |
| Namespace or PVC stuck Terminating | VolumeSnapshots pin the PVC (pvc-as-source-protection) | delete the snapshots in that namespace first |
| Pod restarted by its liveness probe (exit 143/137, never `OOMKilled`), slow probes and requests (even static files), VPA recommendation stuck low | the memory limit (1.5 times the VPA request) is smaller than the files the process needs (its binary, a cache): in the pod cgroup on the node, `memory.current` = `memory.max`, the `max` counter of `memory.events` and `workingset_refault_file` of `memory.stat` keep growing | set the annotation `vpa.bcl.tf/min-memory` on the workload in its chart (policy `vpa-generate` of `app-vpa`), above the binary size plus the heap |
| New workload `OOMKilled` within a second of each start, no log, while its spec shows a large limit; VPA request then grows to gigabytes and the pod goes Pending | the new VPA starts at its minimum (10Mi, limit 15Mi) and the process dies before any usage is recorded. Each OOM bumps the recommendation from the spec request (x1.2), the updater resizes the spec in place (`ResizeCompleted`), but the cgroup of a pod in CrashLoopBackOff keeps its old limit (seen on k8s 1.37), so it OOMs again: the spec grows without bound while the cgroup stays at 15Mi. The kernel log of the host (`journalctl -k`, on the host of a containerized kubelet) shows `oom_memcg=.../pod<uid>` and `memory: usage 15360kB, limit 15360kB` | set `vpa.bcl.tf/min-memory` above the startup peak (measure `memory.peak` of a `docker run`). The growth stops at `defaultMaxMemoryMi` of `app-vpa` (or `vpa.bcl.tf/max-memory`), alert `VerticalPodAutoscalerCapped`; delete the VPA to drop its OOM history (`frigate-detector`) |
| Every Prometheus query returns empty, dashboards blank | the data PVC is full (`no space left on device` in the Prometheus log) because `retentionSize` is larger than the PVC | set `retentionSize` below the PVC size or grow the PVC |
| A pod stays Pending (`Insufficient memory`) or a VPA asks for several GiB for a process that uses much less | the working set counts the active page cache (files read or written again, NFS included): compare `container_memory_rss` with `container_memory_working_set_bytes` | set the annotation `vpa.bcl.tf/max-memory` on the workload in its chart |
| A process serving an API from NFS stops accepting connections, pod stuck Terminating | it spawns a child while files of the NFS are open: the child flushes them on close and waits (`wchan` `folio_wait_bit`, the parent in `kernel_clone`); `Writeback` of the node stays above zero | do not let it spawn programs (move the hook to a sidecar); a write that never completes only clears with a reboot of the node |

## Changing a cluster safely (cutover between owners)

When moving apps from old Flux Kustomizations to Helm releases (adoption), most data losses came from the old owner coming back:

- Suspending a Kustomization and setting `prune: false` is not durable: the parent Kustomization re-applies the old manifest (resets suspend/prune, re-adds the finalizer) and a deleted Kustomization with prune on garbage collects its whole inventory (namespace, PVCs, PVs with reclaim `Delete`, Longhorn volumes).
- Before the push, for anything stateful: annotate every inventory object `kustomize.toolkit.fluxcd.io/prune=disabled`, set PV reclaim policy to `Retain`, take a Longhorn snapshot/backup, and verify `kubectl get ks <x> -o jsonpath='{.spec.prune}'`. Delete Deployments whose selector changes before the push (a failed first install rolls the release back).
- Right after the push, delete the old Kustomization (patch suspend+prune false+finalizers null first), then force the new release (`reconcile.fluxcd.io/requestedAt` + `forceAt`), delete stale HelmCharts, and delete legacy routes/listeners before the new ones (hostname conflict).
- When the old HelmRelease has the same name as a new inner HelmRelease, delete the old Kustomization (not just suspend) and the old HR before the new one is created: helm-controller sees a changed chart name and uninstalls the release (PVCs and PVs included).
- Old Ingress objects can keep certificates of legacy gateway listeners renewed: do not delete them before the host is exposed by a chart.
- Check for stale Kustomizations of every migrated app afterwards (`kubectl get ks -A`).
- Helm adoption needs labels `app.kubernetes.io/managed-by=Helm` and `meta.helm.sh/release-name|namespace` annotations on adopted objects; mittwald StringSecret skips an unowned pre-existing Secret.
- Kyverno webhook calls can flake on pod create: retry. Policy reports list old pods until they are recreated.
- A Longhorn volume shared by two PVs (static PV + restored PV) must never be deleted when only one PV object is retired.

## Copying a large volume to another one (in cluster)

- Do not run the copy with `kubectl exec` in the app pods: the VPA evicts them during the transfer (the copy raises its memory recommendation) and the processes and `/tmp` are lost. Mount the claims in two temporary bare pods (one per namespace, same node as the app pod for `ReadWriteOnce`), `rsync --daemon` on one side.
- The memory limit of a bare pod can be rewritten to 1.5 times its request: request at least `512Mi`, a `64Mi` request got `rsync` OOMKilled.
- The default deny needs temporary `CiliumNetworkPolicy` egress and ingress rules between the two pods.
- `rsync --append-verify` resumes a partial file. `--chown` has no effect with `--numeric-ids`: run `chown -R` afterwards.
- Compare `sha256sum`, mode and mtime of every file on both sides before deleting anything, then remove the pods and policies.

Write helper scripts to `/tmp`, keep them idempotent, and delete temp files, tokens and port-forwards at the end.
