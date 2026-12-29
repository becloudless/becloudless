{ inputs, config, lib, pkgs, ... }:
let
  cfg = config.bcl.role.kube;
  nodeIp = n: lib.bcl.net.ipAdd cfg.firstNodeIp (n - 1);
  nodeName = n: "${config.bcl.role.kube.clusterName}${toString n}";
  nodeNumber = lib.strings.toInt(builtins.substring ((builtins.stringLength config.networking.hostName) -1)  (-1) config.networking.hostName);
  myIp = nodeIp nodeNumber;
  # The default name and the one set (the same by default) are both resolved locally and in the SANs of the apiserver certificate.
  apiServerPublicDomainNames = lib.unique [ "kube.${config.bcl.global.domain}" cfg.apiServerPublicDomainName ];
  # Items of the YAML list `certSANs` after the first one. An interpolated text is not stripped of the indentation of the '' string
  # (8 spaces here), the continuation lines are indented as the list in the stripped text (2 spaces): with more spaces, YAML folds
  # the items in a single one.
  apiServerPublicDomainNamesYaml = lib.concatStringsSep "\n  - " apiServerPublicDomainNames;
  # OIDC authentication of the apiserver (structured authentication configuration, read by the apiserver at its start).
  authenticationConfigPath = "/etc/kubernetes/authentication-config.yaml";
  # The Mozilla CA bundle is inlined: the apiserver pod mounts /etc/ssl/certs of the host, whose files are symlinks into /etc/static
  # and the nix store, broken in the container, so it would not trust the certificate of the issuer (public CA). The bundle without
  # trust rules has plain CERTIFICATE blocks (the one of the host has TRUSTED CERTIFICATE ones, ignored by go).
  authenticationConfig = pkgs.runCommand "kube-authentication-config.yaml" { } ''
    cat > $out <<EOF
    apiVersion: apiserver.config.k8s.io/v1
    kind: AuthenticationConfiguration
    jwt:
    - issuer:
        url: ${cfg.oidc.issuerUrl}
        audiences:
        - ${cfg.oidc.clientId}
        certificateAuthority: |
    EOF
    ${pkgs.gnused}/bin/sed 's/^/      /' ${pkgs.cacert}/etc/ssl/certs/ca-no-trust-rules-bundle.crt >> $out
    cat >> $out <<EOF
      claimMappings:
        username:
          claim: preferred_username
          prefix: "oidc:"
        groups:
          claim: groups
          prefix: "oidc:"
    EOF
  '';
  oidcApiServerExtraVolumes = lib.concatStringsSep "\n  " [
    "extraVolumes:"
    "- name: authentication-config"
    "  hostPath: ${authenticationConfigPath}"
    "  mountPath: ${authenticationConfigPath}"
    "  readOnly: true"
    "  pathType: File"
  ];
in
{
  options.bcl.role.kube = {
    clusterName = lib.mkOption {type = lib.types.str;};
    apiServerPublicDomainName = lib.mkOption {
      type = lib.types.str;
      default = "kube.${config.bcl.global.domain}";
      defaultText = lib.literalExpression ''"kube.''${config.bcl.global.domain}"'';
      description = ''
        Public name of the apiserver, the control plane endpoint (port 8443, the haproxy of the node): it resolves to the node itself
        (`/etc/hosts`). The default name `kube.<domain>` is always kept in the SANs of the apiserver certificate and in `/etc/hosts`,
        next to the value set.
      '';
    };
    apiServerMemoryLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "2560MiB";
      example = "3GiB";
      description = ''
        Soft memory limit of the Go runtime of the apiserver (`GOMEMLIMIT`), `null` to remove it. An integer and a unit (`2560MiB`):
        with a decimal (`2.5GiB`) the apiserver does not start. Without it the heap grows to twice
        the live objects before a GC (`GOGC=100`): with ~1.1 GB live, 2.5-3 GB RSS. Near the limit the GC runs more often (more CPU,
        capped at 50% by the runtime) instead of growing: the process is never killed, unlike with a memory limit of the container.
        Keep it well above the live heap (`go_gc_heap_live_bytes` of the job `apiserver`, mostly the watch cache and the schemas of
        the CRDs, it grows with the objects and the CRDs), or the GC runs continuously: with 1400MiB for ~1.1 GB live, 5-6 GCs a
        second used half of every core of the masters (~45 cores in total instead of ~1). Applied at the next boot of the master
        (`kubeadm init` rewrites the static pod manifest).
      '';
    };
    # The memory the scheduler must not give to the pods (allocatable = RAM - reserved - hard eviction): without it, the pods can request
    # the whole RAM while the apiserver (~2.5GB), etcd and its tmpfs, the kubelet and cri-o use ~4GB of a master outside of any request.
    # A full node then stalls in the page cache reclaim (no OOM kill, no eviction): the processes of the Longhorn volumes stop, every
    # iSCSI disk of the node times out and the node hangs.
    kubelet = {
      systemReservedMemory = lib.mkOption {
        type = lib.types.str;
        default = "1Gi";
        description = "`systemReserved` memory of the kubelet: the kernel and the services of the OS (journald, sshd, ...). A Kubernetes quantity.";
      };
      kubeReservedMemory = lib.mkOption {
        type = lib.types.str;
        default = if cfg.worker then "512Mi" else if cfg.etcd.inMemory.enable then "4Gi" else "3Gi";
        defaultText = lib.literalExpression ''if worker then "512Mi" else if etcd.inMemory.enable then "4Gi" else "3Gi"'';
        description = ''
          `kubeReserved` memory of the kubelet: the kubelet and cri-o, plus on the masters the static pods (the apiserver up to its
          `apiServerMemoryLimit`, etcd, the controller manager, the scheduler, haproxy), whose requests do not reflect their use, and the
          tmpfs of etcd (`etcd.inMemory`). A Kubernetes quantity. Applied at the next boot (`kubeadm init` writes the kubelet config).
        '';
      };
      evictionHardMemory = lib.mkOption {
        type = lib.types.str;
        default = "500Mi";
        description = "`evictionHard` `memory.available` of the kubelet: below it, pods are killed at once. Must be lower than `evictionSoftMemory`.";
      };
      evictionSoftMemory = lib.mkOption {
        type = lib.types.str;
        default = "1Gi";
        description = "`evictionSoft` `memory.available` of the kubelet: below it for 1 minute, pods are evicted gracefully before the node stalls.";
      };
    };
    firstNodeIp = lib.mkOption {
      type = lib.types.str;
      default = lib.bcl.net.cidrhost config.bcl.network.cidr 1;
      defaultText = lib.literalExpression "first address of `bcl.network.cidr`";
      description = "IP address of the first master node (node 1). Other master node IPs are computed by adding their node index minus one to this address.";
    };
    masterNodeCount = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = ''
        Number of master nodes in the cluster. Lowering it turns the last masters into workers: the masters that stay remove the etcd
        members of these nodes (see `kubeEtcdScaleDown.nix`), they keep their own `etcd-servers` until their next boot. etcd refuses to
        remove a member when the running ones would not be a majority of the remaining members: the masters that stay have to be a
        majority of the current members (5 to 3 works, 3 to 1 does not).
      '';
    };
    worker = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = nodeNumber > cfg.masterNodeCount;
      defaultText = lib.literalExpression "node number of the host name > masterNodeCount";
      description = ''
        Whether this node is a worker only (kubelet + cri-o + a local haproxy to the apiservers, no etcd nor control-plane components):
        the nodes after the `masterNodeCount` first ones (the node number is the last digits of the hostname).
      '';
    };
    etcd.inMemory = {
      enable = lib.mkEnableOption ''
        the data directory of etcd (`/var/lib/etcd`) in memory (tmpfs) on the masters: no write of etcd reaches the disk, so the disk of
        the VM (shared with the replicas of Longhorn and the controllers of Flux) can not delay it, even without fsync (`unsafe-no-fsync`
        still writes to the page cache, and the writes are throttled when the disk is busy). A master has no data after a reboot: it
        joins the running cluster as a learner and gets a copy from the leader (see `etcdJoinExistingClusterScript`). When all the
        masters lose their memory together (power loss), the cluster is restored from a snapshot (see `kubeEtcdSnapshot.nix`, the node
        `etcd.snapshots.restoreNode` does it by itself): a node
        refuses to start a new cluster when it has snapshots. Enable it one master at a time (reboot, wait for the promotion of the
        learner, then the next one), the snapshots interval is the data that a loss of all the masters costs
      '';
      size = lib.mkOption {
        type = lib.types.str;
        default = "3G";
        description = "Size of the tmpfs of the data directory, the memory is used when etcd writes (the database, the WAL, the snapshot sent to a learner). `quota-backend-bytes` is 1 GiB.";
      };
    };
    oidc = {
      enable = lib.mkEnableOption ''
        the OIDC authentication of the apiserver (the users log in with authelia, `kubectl oidc-login`). The username is the claim
        `preferred_username` and the groups are the claim `groups`, both prefixed by `oidc:` (ex `oidc:adm_kube`, bound to
        `cluster-admin` by the chart `app-kube`, gained on demand with app-su). The certificates and the service account tokens do not depend on it: when the issuer is
        down, only the new logins fail, the apiserver keeps starting. The apiserver reads the configuration at its start: restart it
        (move its static pod manifest) to apply a change of the issuer or of the CA bundle
      '';
      issuerUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://authelia.${config.bcl.global.domain}";
        defaultText = lib.literalExpression ''"https://authelia.''${config.bcl.global.domain}"'';
        description = "The URL of the OIDC issuer (authelia), without trailing slash. It has to be the issuer of the tokens.";
      };
      clientId = lib.mkOption {
        type = lib.types.str;
        default = "kubernetes";
        description = "The id of the OIDC client, the audience of the tokens (the public client `kubernetes` of `oidcClients` of app-authelia).";
      };
    };
  };

  ####################

  config = lib.mkMerge [
    { bcl.role.knownRoles = [ "kube" ]; }
    (lib.mkIf (config.bcl.role.name == "kube") {

    bcl.role.autoUpgrade.useHostNumber = lib.mkDefault true; # the nodes upgrade on different days

    bcl.role.setAdminPassword = true; # being able to log in to console
    security.sudo.wheelNeedsPassword = false;

    bcl.network.bridge = lib.mkDefault true; # we need a bridge for kube

    environment.systemPackages = with pkgs; [
      kubernetes
      cni-plugins
      cri-tools
      openiscsi nfs-utils
      ipset ipvsadm
      k9s
      etcd
      ssh-to-age
    ];

    programs.bash.interactiveShellInit = lib.mkIf (config.users.users.root.shell == pkgs.bash) ''
      export KUBECONFIG=/etc/kubernetes/admin.conf
      alias k='kubectl'
    '';

    services.resolved.settings.Resolve.DNSSEC = "true";
    networking.firewall.enable = false;

    systemd.network.networks.kube = {
      matchConfig = {
        Name = "kube* veth* cilium* lxc*";
      };
      linkConfig = {
        Unmanaged = true;
      };
    };

    services.openiscsi.enable = true;
    services.openiscsi.name = "iqn.2016-04.com.open-iscsi:543a6fbe2d4c"; # dummy name taken from archlinux

    #
    systemd.services."kubeadm" = lib.mkIf (!cfg.worker) {
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "kubeadm";
        # A failed join must be retried, never silently replaced by a new cluster.
        Restart = "on-failure";
        RestartSec = 30;
      };

      # preStart: see `kubeEtcdJoin.nix`
      script = ''
        ${pkgs.kubernetes}/bin/kubeadm init --skip-phases=preflight,bootstrap-token,addon/coredns,addon/kube-proxy,show-join-command --config=${lib.bcl.kube.kubeadmInitConfigPath}
      '';
      after = [ "network-online.target" "time-sync.target" ];
      wants = [ "network-online.target" "time-sync.target" ];
      wantedBy = [ "multi-user.target" ];
    };

    systemd.sockets."cni-dhcp" = {
      unitConfig = {
        PartOf="cni-dhcp.service";
      };
      socketConfig = {
        ListenStream = "/run/cni/dhcp.sock";
        SocketUser = "root";
        SocketGroup = "root";
        SocketMode = "0600";
        RemoveOnStop = true;
      };
      wantedBy = [ "sockets.target" ];
    };

    systemd.services."cni-dhcp" = {
      serviceConfig = {
        ExecStart = "${pkgs.cni-plugins}/bin/dhcp daemon";
      };

      after = [ "network.target" "cni-dhcp.socket" ];
      requires = [ "cni-dhcp.socket" ];
      wantedBy = [ "multi-user.target" ];
    };


    # https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/cluster/kubernetes/kubelet.nix
    systemd.services."kubelet" = {
      path = with pkgs; [
        gitMinimal
        openssh
        util-linux
        iproute2
        ethtool
        thin-provisioning-tools
        iptables
        socat
      ];
      preStart = ''
        ${lib.concatMapStrings (package: ''
          echo "Linking cni package: ${package}"
          mkdir -p /opt/cni/bin
          cp ${package}/bin/* /opt/cni/bin/
        '') [pkgs.cni-plugins]}
      '';
      serviceConfig = {
        ConfigurationDirectory = "kubernetes";
        CPUAccounting = true;
        IPAccounting = true;
        EnvironmentFile = lib.mkIf (!cfg.worker) "/var/lib/kubelet/kubeadm-flags.env";
        ExecStart = lib.mkIf (!cfg.worker) "${pkgs.kubernetes}/bin/kubelet --config=/var/lib/kubelet/config.yaml --kubeconfig=/etc/kubernetes/kubelet.conf $KUBELET_KUBEADM_ARGS";
        KillMode = "process";
        MemoryAccounting = true;
        Restart = "on-failure";
        RestartSec = 10;
        RuntimeDirectory = "kubelet";
        StateDirectory = "kubelet";
      };
    };

    boot.kernelModules = [ "overlay" "bridge" "tun" ]; # tun: /dev/net/tun for the rootless dockerd of the CI runners (see kubeCrio)
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

    networking.extraHosts = ''
      127.0.0.1       ${lib.concatStringsSep " " apiServerPublicDomainNames}

      ${nodeIp 1}   ${nodeName 1}
      ${nodeIp 2}   ${nodeName 2}
      ${nodeIp 3}   ${nodeName 3}
      ${nodeIp 4}   ${nodeName 4}
      ${nodeIp 5}   ${nodeName 5}
      ${nodeIp 6}   ${nodeName 6}
      ${nodeIp 7}   ${nodeName 7}
    '';

    environment.etc."crictl.yaml".text = ''
      runtime-endpoint: "unix:///var/run/crio/crio.sock"
      image-endpoint: "unix:///var/run/crio/crio.sock"
    '';

    # systemctl stop kubeadm kubelet
    # crictl ps -q | xargs crictl stop
    # rm -Rf /var/lib/kubelet/* /var/lib/etcd/* /etc/kubernetes/pki/{apiserver*,front-proxy-client.*,etcd/server.*,etcd/peer.*,etcd/healthcheck-client.*} /etc/kubernetes/{admin.conf,controller-manager.conf,kubelet.conf,super-admin.conf,scheduler.conf,manifests/kube-*}
    # rm -Rf /var/lib/kubelet/* /var/lib/etcd/* /etc/kubernetes/pki/* /etc/kubernetes/{admin.conf,controller-manager.conf,kubelet.conf,super-admin.conf,scheduler.conf,manifests/kube-*}
    environment.etc."kubernetes/kubeadm.yaml".enable = !cfg.worker;
    environment.etc."kubernetes/kubeadm.yaml".text = ''
        apiVersion: kubelet.config.k8s.io/v1beta1
        kind: KubeletConfiguration
        cgroupDriver: systemd
        failSwapOn: false
        maxPods: 200
        systemReserved: {memory: ${cfg.kubelet.systemReservedMemory}}
        kubeReserved: {memory: ${cfg.kubelet.kubeReservedMemory}}
        evictionHard:
          imagefs.available: 1%
          memory.available: ${cfg.kubelet.evictionHardMemory}
          nodefs.available: 1%
          nodefs.inodesFree: 1%
        evictionSoft: {memory.available: ${cfg.kubelet.evictionSoftMemory}}
        evictionSoftGracePeriod: {memory.available: 1m}
        evictionMaxPodGracePeriod: 60
        volumeStatsAggPeriod: "0"
        imageGCHighThresholdPercent: 99
        imageGCLowThresholdPercent: 97
        allowedUnsafeSysctls:
        - net.core.rmem_max
        ---
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        kubernetesVersion: stable
        controlPlaneEndpoint: ${cfg.apiServerPublicDomainName}:8443
        networking:
          serviceSubnet: 172.16.42.0/24
          podSubnet: 10.42.0.0/16
        etcd:
          local:
            serverCertSANs:
            - "${myIp}"
            peerCertSANs:
            - "${myIp}"
            # v1beta4: `extraArgs` is a list of name/value. `initial-cluster` and `initial-cluster-state` stay on one line each, they are
            # rewritten by `sed` at boot (see `etcdJoinExistingClusterScript`).
            extraArgs:
            - {name: initial-cluster, value: "${lib.concatMapStringsSep "," (n: "${nodeName n}=https://${nodeIp n}:2380") (lib.genList (n: n + 1) cfg.masterNodeCount)}"}
            - {name: initial-cluster-state, value: "new"}
            - {name: name, value: "${nodeName nodeNumber}"}
            - {name: listen-peer-urls, value: "https://${myIp}:2380"}
            - {name: listen-client-urls, value: "https://${myIp}:2379"}
            - {name: advertise-client-urls, value: "https://${myIp}:2379"}
            - {name: initial-advertise-peer-urls, value: "https://${myIp}:2380"}
            # Plain HTTP, only `/metrics` and the health endpoints: 127.0.0.1 for the probes of kubeadm, the node IP for Prometheus
            # (`kubeEtcd` of `app-prometheus`)
            - {name: listen-metrics-urls, value: "http://127.0.0.1:2381,http://${myIp}:2381"}
            # The VM disks are consumer NVMe behind thin LVM (fsync 4-65 ms): the defaults (100 ms / 1000 ms) miss heartbeats and
            # trigger elections. Must be the same on every member, the election timeout is 10 times the heartbeat.
            - {name: heartbeat-interval, value: "250"}
            - {name: election-timeout, value: "2500"}
            # No fsync of the WAL and of the backend: the fsync of the VM disks (a consumer NVMe shared with the replicas of Longhorn) is
            # 4-65 ms, up to seconds during a rebuild, and made the leases of the controllers expire (leader election lost, API
            # timeouts, all the HelmReleases stuck). The data is still written (a restart of etcd, of the node or a switch loses nothing),
            # but what the OS did not flush is lost when a node crashes or loses power: the member can be corrupted (remove it and let it
            # join again), and when the 5 crash together the cluster is restored from a snapshot (see `kubeEtcdSnapshot.nix`).
            - {name: unsafe-no-fsync, value: "true"}
            ${lib.optionalString cfg.etcd.inMemory.enable ''- {name: quota-backend-bytes, value: "1073741824"}''}
            # Each WAL segment is 64 MB of memory: keep 2 instead of 5 (-192 MB per master)
            ${lib.optionalString cfg.etcd.inMemory.enable ''- {name: max-wals, value: "2"}''}
            ${lib.optionalString cfg.etcd.inMemory.enable ''- {name: max-snapshots, value: "1"}''}
        apiServer:
          extraArgs:
          - {name: advertise-address, value: "${myIp}"}
          - {name: etcd-servers, value: "${lib.concatMapStringsSep "," (n: "https://${nodeIp n}:2379") (lib.genList (n: n + 1) cfg.masterNodeCount)}"}
          # The clients keep one HTTP/2 connection, balanced by haproxy only when it opens: they would stay on the masters that were up
          # when they connected. 1 request in 1000 is answered with a GOAWAY, the client reconnects.
          ${lib.optionalString (cfg.masterNodeCount > 1) ''- {name: goaway-chance, value: "0.001"}''}
          ${lib.optionalString cfg.oidc.enable "- {name: authentication-config, value: \"${authenticationConfigPath}\"}"}
          ${lib.optionalString cfg.oidc.enable oidcApiServerExtraVolumes}
          ${lib.optionalString (cfg.apiServerMemoryLimit != null) "extraEnvs:"}
          ${lib.optionalString (cfg.apiServerMemoryLimit != null) "- {name: GOMEMLIMIT, value: \"${toString cfg.apiServerMemoryLimit}\"}"}
          certSANs:
          - ${apiServerPublicDomainNamesYaml}
          - ${nodeIp 1}
          - ${nodeIp 2}
          - ${nodeIp 3}
          - ${nodeIp 4}
          - ${nodeIp 5}
          - ${nodeIp 6}
          - ${nodeIp 7}
          - ${nodeName 1}
          - ${nodeName 2}
          - ${nodeName 3}
          - ${nodeName 4}
          - ${nodeName 5}
          - ${nodeName 6}
          - ${nodeName 7}
          - 127.0.0.1
          - 127.0.0.2
        controllerManager:
          extraArgs:
          - {name: bind-address, value: "0.0.0.0"}
          # The etcd of the VMs (consumer NVMe shared with Longhorn) stalls for several seconds during a rebuild: with the defaults
          # (15s / 10s / 2s) the renewal of the lease times out and the process exits ("leaderelection lost", dozens of restarts).
          # A failover of the leader now takes up to 60s, but a stall of the storage no longer restarts it.
          - {name: leader-elect-lease-duration, value: "60s"}
          - {name: leader-elect-renew-deadline, value: "40s"}
          - {name: leader-elect-retry-period, value: "5s"}
        scheduler:
          extraArgs:
          - {name: bind-address, value: "0.0.0.0"}
          # same as the controller-manager
          - {name: leader-elect-lease-duration, value: "60s"}
          - {name: leader-elect-renew-deadline, value: "40s"}
          - {name: leader-elect-retry-period, value: "5s"}

        ---
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: InitConfiguration
        localAPIEndpoint:
          advertiseAddress: "${myIp}"
        nodeRegistration:
          criSocket: unix:///var/run/crio/crio.sock
          taints: []
      '';


    environment.etc."kubernetes/authentication-config.yaml" = lib.mkIf (!cfg.worker && cfg.oidc.enable) {
      source = authenticationConfig;
    };

    environment.persistence."/nix" = {
      hideMounts = true;
      directories = [
        { directory = "/var/lib/kubelet"; mode = "u=rwx,g=,o="; }
        { directory = "/var/lib/longhorn"; mode = "u=rwx,g=,o="; }
      ] ++ lib.optionals (!cfg.worker) [
        { directory = "/var/lib/etcd-snapshots"; mode = "u=rwx,g=,o="; } # see `kubeEtcdSnapshot.nix`
      ] ++ lib.optionals (!cfg.worker && !cfg.etcd.inMemory.enable) [
        { directory = "/var/lib/etcd"; mode = "u=rwx,g=,o="; }
      ];
    };

    fileSystems."/var/lib/etcd" = lib.mkIf (!cfg.worker && cfg.etcd.inMemory.enable) {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [ "size=${cfg.etcd.inMemory.size}" "mode=0700" "nosuid" "nodev" ];
    };
  })
  ];
}
