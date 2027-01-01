{ config, lib, pkgs, ... }:

{
  options.bcl.prometheus.pushproxDomain = lib.mkOption {
    type = lib.types.str;
    default = "pushprox.${config.bcl.global.domain}";
    defaultText = lib.literalExpression ''"pushprox.''${config.bcl.global.domain}"'';
    description = "Domain of the pushprox proxy the machine connects to, to be scraped by the prometheus of that infrastructure (e.g. a
      machine of a hardware layer monitored by the cluster it hosts).";
  };

  config = lib.mkIf (config.bcl.role.name != "") {

    systemd.services."prometheus-node-exporter-nixos" = {
      path = with pkgs; [ jq ];
      serviceConfig = {
         Type = "oneshot";
      };
      script = ''
        set -eu

        booted="$(readlink /run/booted-system/{initrd,kernel,kernel-modules})"
        built="$(readlink /nix/var/nix/profiles/system/{initrd,kernel,kernel-modules})"

        mkdir -p /var/run/node-exporter-textfile
        rebootNeeded=0
        if [ "$booted" != "$built" ]; then
          rebootNeeded=1
        fi
        echo "nixos_reboot_needed $rebootNeeded" > /run/node-exporter-textfile/reboot.prom
        echo "nixos_version{version=\"$(/run/current-system/sw/bin/nixos-version --json | jq -r .nixosVersion)\"} 1" > /run/node-exporter-textfile/version.prom
      '';
    };

    systemd.timers."prometheus-node-exporter-nixos" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1m";
        OnUnitActiveSec = "1h";
        Unit = "prometheus-node-exporter-nixos.service";
      };

    };

    # pushprox-auth (app-pushprox) accepts the machine if its SSH host key is a recipient of a sops secret of the infra: the password is
    # `<namespace>` signed with this key, the user is the expiry of the signature (48h at most), so the service is restarted every day
    systemd.services."prometheus-pushprox-client" = lib.mkIf (config.bcl.role.name != "install") {
      path = with pkgs; [ openssh coreutils gnused ];
      script = ''
        set -euo pipefail

        domain="${config.bcl.prometheus.pushproxDomain}"
        expiry=$(( $(date +%s) + 172800 ))
        signature="$(printf '%s %s' "$domain" "$expiry" | ssh-keygen -q -Y sign -f /nix/etc/ssh/ssh_host_ed25519_key -n pushprox)"
        token="$(printf '%s' "$signature" | sed '1d;$d' | tr -d '\n=' | tr '+/' '-_')"
        exec ${pkgs.bcl.prometheus-pushprox}/bin/pushprox-client --proxy-url="https://$expiry:$token@$domain" --log.level=warn
      '';
      serviceConfig = {
        Restart = "always";
        RestartSec = 60;
        RuntimeMaxSec = "1d";
      };

      after = [ "prometheus-node-exporter.service" ];
      requires = [ "prometheus-node-exporter.service" ];
      wantedBy = [ "multi-user.target" ];
    };

    services.prometheus.exporters.smartctl = {
      enable = lib.mkIf (config.bcl.hardware.device != "vm") true;
      # same address as the node exporter, to be reachable through pushprox
      listenAddress = "127.0.0.2";
      devices = config.bcl.system.devices;
    };

    # https://nixos.org/manual/nixos/stable/#module-services-prometheus-exporters
    services.prometheus.exporters.node = {
      enable = true;
      port = 9100;
      # nixos declare host shortname on 127.0.0.2
      # prometheus scrape metrics through the proxy using the shortname
      listenAddress = "127.0.0.2";
      # https://github.com/NixOS/nixpkgs/blob/nixos-24.05/nixos/modules/services/monitoring/prometheus/exporters.nix
      enabledCollectors = [
        "systemd"
        "processes"
      ];
      # /nix/store/zgsw0yx18v10xa58psanfabmg95nl2bb-node_exporter-1.8.1/bin/node_exporter  --help
      extraFlags = [
        "--collector.textfile.directory=/run/node-exporter-textfile"
  #        "--collector.ethtool"
  #        "--collector.softirqs"
  #        "--collector.tcpstat"
  #        "--collector.wifi"
      ];
    };
  };

}