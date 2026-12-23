{ config, lib, pkgs, ... }:
let
  cfg = config.bcl.role.kube;
  nodeNumber = lib.strings.toInt (builtins.substring ((builtins.stringLength config.networking.hostName) - 1) (-1) config.networking.hostName);
  myIp = lib.bcl.net.ipAdd cfg.firstNodeIp (nodeNumber - 1);
  # In memory the free space of the db is RAM: defragment from 25% free instead of 50%.
  maxInUsePercent = if cfg.etcd.inMemory.enable then 75 else 50;
in
{
  # etcd never gives freed space back to the filesystem: defragment the local member when the db is mostly free space.
  # A defrag blocks the member for a few seconds, so the timers are staggered (one member per hour, every 8 hours).
  config = lib.mkIf (config.bcl.role.name == "kube" && !cfg.worker) {
    systemd.services."etcd-defrag" = {
      description = "Defragment the local etcd member when it is mostly free space";
      path = [ pkgs.etcd pkgs.jq ];
      environment = {
        ETCDCTL_ENDPOINTS = "https://${myIp}:2379";
        ETCDCTL_CACERT = "/etc/kubernetes/pki/etcd/ca.crt";
        ETCDCTL_CERT = "/etc/kubernetes/pki/etcd/healthcheck-client.crt";
        ETCDCTL_KEY = "/etc/kubernetes/pki/etcd/healthcheck-client.key";
      };
      serviceConfig.Type = "oneshot";
      script = ''
        status=$(etcdctl endpoint status -w json)
        size=$(jq '.[0].Status.dbSize' <<<"$status")
        used=$(jq '.[0].Status.dbSizeInUse' <<<"$status")
        if [ "$size" -lt 104857600 ] || [ $((used * 100 / size)) -ge ${toString maxInUsePercent} ]; then
          echo "no defrag needed (size=$size inUse=$used)"
          exit 0
        fi
        echo "defragmenting (size=$size inUse=$used)"
        etcdctl defrag
      '';
    };

    systemd.timers."etcd-defrag" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* ${lib.fixedWidthNumber 2 (nodeNumber - 1)}/8:30:00";
        Persistent = false; # avoid catch-up runs that could defrag every member together after an outage
      };
    };
  };
}
