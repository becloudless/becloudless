{ config, lib, pkgs, ... }:

let
  # A VM stopped without a clean shutdown (power loss, hypervisor stop) can lose the layer links of the overlay storage
  # (`overlay/l/*` pointing to nothing): every container whose image uses such a layer then fails with "creating read-write layer ...
  # readlink ... no such file or directory" and the node stays NotReady, whatever the images are pulled again or not (they are "already
  # present"). The storage only holds what a registry can give back, so it is emptied before the start, as `crio wipe` would.
  crioStorageRepair = pkgs.writeShellApplication {
    name = "crio-storage-repair";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep ];
    text = ''
      storage=/var/lib/containers/storage
      # Nothing is mounted at boot: with a mounted container, a restart of crio is not a recovery
      if grep -q " $storage/overlay" /proc/mounts; then
        exit 0
      fi
      if [ -d "$storage/overlay/l" ] && [ -n "$(find "$storage/overlay/l" -xtype l -print -quit)" ]; then
        echo "The container storage has layer links to nothing (unclean shutdown), emptying it" >&2
        find "$storage" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
      fi
    '';
  };
in
{
  config = lib.mkIf (config.bcl.role.name == "kube") {
    environment.systemPackages = with pkgs; [
      cri-o
    ];

    systemd.services."crio" = {
      path = [ pkgs.cri-o ];
      serviceConfig = {
        Type = "notify";
        ExecStartPre = "${crioStorageRepair}/bin/crio-storage-repair";
        ExecStart = "${pkgs.cri-o}/bin/crio";
        ExecReload="${pkgs.coreutils}/bin/kill -s HUP $MAINPID";
        TasksMax = "infinity";
        LimitNOFILE = 1048576;
        LimitNPROC = 1048576;
        LimitCORE = "infinity";
        OOMScoreAdjust = -999;
        TimeoutStartSec = 0;
        Restart = "on-failure";
        RestartSec = 10;
      };
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      before = [ "kubelet.service" ];
      wantedBy = [ "multi-user.target" ];
    };

    environment.etc = let
      mkRegistry = name: {
        name = "containers/registries.conf.d/${name}.conf";
        value = {
          text = ''
            [[registry]]
            prefix = "${name}"
            location = "${name}"           # if mirror fail, fetching upstream
            # location = "docker.${config.bcl.global.domain}"    # replace location with mirror. mirror is mandatory

            [[registry.mirror]]
            location = "docker.${config.bcl.global.domain}"
          '';
        };
      };
    in builtins.listToAttrs [
      {
        # A pod can ask for `/dev/net/tun` (annotation `io.kubernetes.cri-o.Devices`) only if it opts in to this workload with
        # the annotation `workload.bcl.tf/tun`: the rootless dockerd of the CI runners needs it for its network (slirp4netns).
        # The kubelet pods are untouched: the device is not given without the annotation.
        name = "crio/crio.conf.d/10-bcl-workloads.conf";
        value = {
          text = ''
            [crio.runtime]
            allowed_devices = ["/dev/net/tun"]

            [crio.runtime.workloads.tun]
            activation_annotation = "workload.bcl.tf/tun"
            allowed_annotations = ["io.kubernetes.cri-o.Devices"]
          '';
        };
      }
#      (mkRegistry "registry.k8s.io")
#      (mkRegistry "docker.io")
#      (mkRegistry "registry-1.docker.io")
#      (mkRegistry "docker.${config.bcl.global.domain}")
#      (mkRegistry "registry.${config.bcl.global.domain}")
#      (mkRegistry "quay.io")
#      (mkRegistry "ghcr.io")
#      (mkRegistry "tccr.io") # truecharts
#      (mkRegistry "nvcr.io") # nvidia
#      {
#        name = "crio/crio.conf.d/${config.bcl.global.domain}.crio.conf";
#        value = {
#          text = ''
#             [crio.network]
#             plugin_dirs = ["/opt/cni/bin/", "/usr/libexec/cni"]
#
#             [crio.runtime]
#             #conmon_cgroup = "pod"
#             cgroup_manager = "systemd"
#
#             hooks_dir = ["/usr/share/containers/oci/hooks.d"]
#             pids_limit = 2048
#             default_capabilities = [
#             "CHOWN",
#             "DAC_OVERRIDE",
#             "FSETID",
#             "FOWNER",
#             "SETGID",
#             "SETUID",
#             "SETPCAP",
#             "NET_BIND_SERVICE",
#             "KILL",
#             "SYS_CHROOT",
#             ]
#             #default_sysctls = [
#             #      "net.ipv4.ping_group_range = 0   2147483647",
#             #]
#
#             [crio.metrics]
#             enable_metrics = true
#             metrics_port = 9092
#           '';
#        };
#      }
      {
        name = "containers/registries.conf.d/unqualified.conf";
        value = {
          text = ''
          unqualified-search-registries = ['docker.io']
        '';
        };
      }
      {
        name = "containers/policy.json";
        value = {
         text = ''
            {
                "default": [
                    {
                        "type": "insecureAcceptAnything"
                    }
                ],
                "transports":
                    {
                        "docker-daemon":
                            {
                                "": [{"type":"insecureAcceptAnything"}]
                            }
                    }
            }
          '';
        };
      }
    ];

    environment.persistence."/nix" = {
      hideMounts = true;
      directories = [
        { directory = "/var/lib/containers"; mode = "u=rwx,g=,o="; }
      ];
    };
  };

}