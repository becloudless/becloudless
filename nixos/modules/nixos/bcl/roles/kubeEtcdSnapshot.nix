{ config, lib, pkgs, ... }:
let
  cfg = config.bcl.role.kube;
  nodeNumber = lib.strings.toInt (builtins.substring ((builtins.stringLength config.networking.hostName) - 1) (-1) config.networking.hostName);
  myIp = lib.bcl.net.ipAdd cfg.firstNodeIp (nodeNumber - 1);
  snapshotDir = "/var/lib/etcd-snapshots";
in
{
  options.bcl.role.kube.etcd.snapshots = {
    interval = lib.mkOption {
      type = lib.types.str;
      default = "00/6";
      description = "Hours of the day of the snapshots, in the systemd `OnCalendar` syntax (default: every 6 hours). The minutes are staggered by node.";
    };
    keep = lib.mkOption {
      type = lib.types.ints.positive;
      default = 12;
      description = "Number of snapshots kept on each master (the oldest are removed).";
    };
    restoreNode = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        The number of the master that restores its newest snapshot when all the masters lost their memory together (no etcd member answers):
        it starts a cluster of one member from it and the other masters join it, as when they reboot. Only this node ever restores (two
        would make two clusters): when it is lost for good, set another one. The snapshot is the one of the node, up to `interval` old.
      '';
    };
  };

  # A snapshot of the local etcd member, on each master. `unsafe-no-fsync` (see kube.nix) makes the members lose what the OS did not flush when
  # a node crashes, and the whole cluster state with it when they all do: a snapshot is written then fsynced (and checked) so it survives,
  # and there is one per master, on 5 different hosts. Stored in `${snapshotDir}` (persisted, root only), compressed with zstd.
  #
  # The restore of a loss of all the masters is automatic (`restoreNode`, see `etcdJoinExistingClusterScript`). By hand, with the apiservers
  # and etcd stopped on all the masters (kubelet stopped, the static pods removed): on each master,
  #   zstd -d <snapshot>.db.zst -o /tmp/etcd.db
  #   etcdutl snapshot restore /tmp/etcd.db --name <lmrN> --initial-cluster <the `initial-cluster` of kubeadm.yaml> \
  #     --initial-advertise-peer-urls https://<ip>:2380 --data-dir /var/lib/etcd-restored
  # then move the restored data dir to `/var/lib/etcd` (the same snapshot, on all the masters) and start the kubelet.
  config = lib.mkIf (config.bcl.role.name == "kube" && !cfg.worker) {
    systemd.services."etcd-snapshot" = {
      description = "Snapshot of the local etcd member";
      path = [ pkgs.etcd pkgs.zstd pkgs.coreutils pkgs.findutils ];
      environment = {
        ETCDCTL_ENDPOINTS = "https://${myIp}:2379";
        ETCDCTL_CACERT = "/etc/kubernetes/pki/etcd/ca.crt";
        ETCDCTL_CERT = "/etc/kubernetes/pki/etcd/healthcheck-client.crt";
        ETCDCTL_KEY = "/etc/kubernetes/pki/etcd/healthcheck-client.key";
      };
      serviceConfig = {
        Type = "oneshot";
        # the snapshot reads the whole database: it must not slow down the member (and the VM disk is shared with Longhorn)
        Nice = 19;
        IOSchedulingClass = "idle";
        Restart = "on-failure";
        RestartSec = "5min";
      };
      startLimitIntervalSec = 3600;
      startLimitBurst = 3;
      script = ''
        set -euo pipefail
        umask 077
        mkdir -p ${snapshotDir}
        cd ${snapshotDir}

        name="etcd-${config.networking.hostName}-$(date -u +%Y%m%dT%H%M%SZ)"
        rm -f ./*.part

        etcdctl snapshot save "$name.db.part"
        # a snapshot that is not readable is worse than none
        etcdutl snapshot status "$name.db.part" -w table
        zstd -q -3 --rm "$name.db.part" -o "$name.db.zst.part"
        zstd -q -t "$name.db.zst.part"
        sync "$name.db.zst.part"
        mv "$name.db.zst.part" "$name.db.zst"
        sync -f .

        # the newest ones are kept
        ls -1t etcd-*.db.zst | tail -n +$((${toString cfg.etcd.snapshots.keep} + 1)) | xargs -r rm -v --
        echo "snapshot $name.db.zst done ($(du -h "$name.db.zst" | cut -f1)), $(ls -1 etcd-*.db.zst | wc -l) kept"
      '';
    };

    systemd.timers."etcd-snapshot" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* ${cfg.etcd.snapshots.interval}:${lib.fixedWidthNumber 2 (nodeNumber * 10)}:00"; # node 1 at :10, node 2 at :20, ...
        Persistent = true;
      };
    };
  };
}
