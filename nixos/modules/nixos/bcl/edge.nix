{ config, lib, pkgs, ... }:
let
  cfg = config.bcl.edge;
  ifName = "wg-edge";
  # the private key of the tunnel: derived from the SSH host key at each start, never stored
  wgKeyFile = "/run/wireguard/${ifName}.key";

  upstreamServer = port: "server upstream ${cfg.upstream.address}:${toString port} send-proxy-v2 source ${cfg.address}";

  # the public ports listen on IPv4 and IPv6
  bind = port: "bind :::${toString port} v4v6";

  # The UDP ports: nginx (a stream proxy keeps one session for each client address, what socat does not), to the entry point of the
  # cluster in the tunnel. The PROXY protocol does not exist for UDP: the cluster sees the address of the tunnel (the connections leave from
  # it, `proxy_bind`: the only source address its peer accepts). A session ends after `proxy_timeout` without a datagram. One worker: the
  # datagrams of a client must all reach the same one.
  udpConfig = pkgs.writeText "edge-udp-nginx.conf" ''
    daemon off;
    worker_processes 1;
    pid /run/edge-udp/nginx.pid;
    error_log stderr warn;
    events { worker_connections 1024; }
    stream {
    ${lib.concatMapStringsSep "\n" (port: ''
      server {
        listen ${toString port} udp;
        listen [::]:${toString port} udp ipv6only=on;
        proxy_pass ${cfg.upstream.address}:${toString (port + cfg.upstream.udpPortOffset)};
        proxy_bind ${cfg.address};
        proxy_timeout 60s;
      }
    '') cfg.upstream.udpPorts}
    }
  '';
in
{
  options.bcl.edge = {
    enable = lib.mkEnableOption ''
      the node as an entry point of a cluster from the internet (like a Cloudflare Tunnel, no router in the path): a WireGuard tunnel that
      the cluster dials, and a haproxy that owns the ports 80 and 443 (every name goes through the tunnel, TLS and HTTP as they are) and
      sends the address of the client with the PROXY protocol, so the Gateway of the cluster sees it. Several nodes can do it for the same
      cluster (one DNS record each): each has its own tunnel `address`. The private key of the tunnel is the SSH host key of the node
      (`sshKeyFile`) converted to X25519 (the conversion of `ssh-to-age`): the public key to declare on the cluster is given by
      `wg show ${ifName} public-key` on the node, or computed offline from the SSH private key with
      `grep -v -e '^-----' <key> | base64 -d | tail -c +162 | head -c 32 | openssl dgst -sha512 -binary | head -c 32 | base64 | wg pubkey`.

      This is only the service: the network, the firewall (it has to be enabled, the module opens its ports) and the disk of the node are
      the business of the host, see the role `edge` for a plain VPS. The ports 80 and 443 must be free (not the ones of a Gateway running
      with `hostNetwork`)
    '';

    cidr = lib.mkOption {
      type = lib.types.str;
      default = "10.99.0.0/24";
      description = "Tunnel network, the same for the nodes and the cluster (the chart `app-edge` has the same default).";
    };

    address = lib.mkOption {
      type = lib.types.str;
      default = lib.bcl.net.cidrhost cfg.cidr (lib.bcl.net.hostNumberSuffix config.networking.hostName);
      defaultText = lib.literalExpression "host number of `networking.hostName` in `bcl.edge.cidr`";
      example = "10.99.0.1";
      description = ''
        Address of this node in the tunnel network (one per node). By default the trailing digits of the hostname are the host number in
        `cidr` (hostname `edge1` with `10.99.0.0/24` gives `10.99.0.1`), like the nodes of a cluster.
      '';
    };

    sshKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/nix/etc/ssh/ssh_host_ed25519_key";
      description = "Unencrypted OpenSSH ed25519 private key the private key of the tunnel is derived from.";
    };

    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 51820;
      description = "UDP port of the tunnel, the cluster dials it on the public address of the node.";
    };

    upstream = {
      address = lib.mkOption {
        type = lib.types.str;
        default = lib.bcl.net.cidrhost cfg.cidr (-2);
        defaultText = lib.literalExpression "last usable address of `bcl.edge.cidr`";
        example = "10.99.0.254";
        description = "Address in the tunnel network of the entry point of the cluster, where the requests are sent.";
      };

      publicKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "WireGuard public key of the cluster. Without it the tunnel has no peer yet.";
      };

      httpPort = lib.mkOption {
        type = lib.types.port;
        default = 8080;
        description = "Port of the entry point of the cluster for the HTTP requests (with the PROXY protocol).";
      };

      httpsPort = lib.mkOption {
        type = lib.types.port;
        default = 8443;
        description = "Port of the entry point of the cluster for the TLS connections (with the PROXY protocol).";
      };

      tcpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ 25 465 993 ]; # smtp, submissions, imaps
        description = ''
          TCP ports opened to everybody and forwarded as they are (with the PROXY protocol, the address of the client in its header) to
          the entry point of the cluster, on the port `tcpPortOffset` + the port (the mail ports of the cluster, by default smtp,
          submissions and imaps).
        '';
      };

      tcpPortOffset = lib.mkOption {
        type = lib.types.ints.between 1 60000;
        default = 10000;
        description = "Added to a port of `tcpPorts` to get the port of the entry point of the cluster.";
      };

      udpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ ];
        example = [ 7882 ];
        description = ''
          UDP ports opened to everybody and forwarded (by a proxy that keeps one session for each client) to the entry point of the
          cluster, on the port `udpPortOffset` + the port. There is no PROXY header for UDP: the cluster does not see the address of the
          client.
        '';
      };

      udpPortOffset = lib.mkOption {
        type = lib.types.ints.between 1 60000;
        default = 10000;
        description = "Added to a port of `udpPorts` to get the port of the entry point of the cluster.";
      };
    };

    egress.enable = lib.mkEnableOption ''
      the outgoing connections of the cluster through this node (the SOCKS proxy of the chart `app-edge`, see its `egress`): what comes from
      the entry point of the cluster (`upstream.address`) towards the internet is forwarded and leaves from the public address of the node
      (NAT), the same one the `tcpPorts` and `udpPorts` are published on. The answers come back by the tunnel. Nothing else is forwarded:
      the other addresses of the tunnel network have no NAT
    '';

    relay = {
      enable = lib.mkEnableOption ''
        the relay of the outgoing mails of the cluster: a Postfix that only listens on the tunnel address (port `relay.port`) and
        delivers the mails from the address of the node, the one of its reverse DNS and of the SPF record of the domains. The cluster
        sends its mails to it through the tunnel (its mail server has no direct access to the port 25 of the internet)
      '';

      hostname = lib.mkOption {
        type = lib.types.str;
        example = "edge1.example.com";
        description = "Name the relay introduces itself with (HELO): the reverse DNS of the public address of the node must be this name.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 2525;
        description = "TCP port of the relay on the tunnel address.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    networking.wireguard.interfaces.${ifName} = {
      ips = [ "${cfg.address}/${toString (lib.bcl.net.cidrPrefixLength cfg.cidr)}" ];
      listenPort = cfg.listenPort;
      mtu = 1380; # the tunnel runs over the pod network of the cluster (vxlan)
      privateKeyFile = wgKeyFile;
      peers = lib.optional (cfg.upstream.publicKey != null) {
        publicKey = cfg.upstream.publicKey;
        allowedIPs = [ "${cfg.upstream.address}/32" ];
      };
    };

    networking.firewall = {
      allowedTCPPorts = [ 80 443 ] ++ cfg.upstream.tcpPorts;
      allowedUDPPorts = [ cfg.listenPort ] ++ cfg.upstream.udpPorts;
      interfaces.${ifName}.allowedTCPPorts = lib.optional cfg.relay.enable cfg.relay.port;
    };

    # an OpenSSH ed25519 key file has a fixed layout (no passphrase): the 32 bytes of the seed are at the offset 161 of the decoded body. The
    # X25519 key is the first 32 bytes of the SHA-512 of the seed (WireGuard clamps it itself)
    systemd.services."wireguard-${ifName}-key" = {
      description = "WireGuard key of ${ifName} from the SSH host key";
      before = [ "wireguard-${ifName}.service" ];
      requiredBy = [ "wireguard-${ifName}.service" ];
      path = [ pkgs.coreutils pkgs.openssl ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        umask 077
        mkdir -p "$(dirname ${wgKeyFile})"
        grep -v -e '^-----' ${lib.escapeShellArg cfg.sshKeyFile} | base64 -d | tail -c +162 | head -c 32 \
          | openssl dgst -sha512 -binary | head -c 32 | base64 > ${wgKeyFile}
        [ "$(wc -c < ${wgKeyFile})" -eq 45 ]
      '';
    };

    # the NAT of the entry point of the cluster only (`internalIPs`, any other source is not translated), whatever the interface of the node:
    # the address of the tunnel can not be the source of a packet that comes from elsewhere
    networking.nat = lib.mkIf cfg.egress.enable {
      enable = true;
      internalIPs = [ "${cfg.upstream.address}/32" ];
    };

    # the queue of the relay holds the mails it accepted and did not deliver yet (the root is a tmpfs)
    environment.persistence."/nix".directories = lib.optional cfg.relay.enable { directory = "/var/lib/postfix"; };

    services.haproxy = {
      enable = true;
      config = ''
        defaults
          mode tcp
          timeout connect 10s
          timeout client 1h
          timeout server 1h
          timeout tunnel 1h
          timeout http-request 10s

        # TLS: forwarded as it is (the certificates are the ones of the cluster)
        frontend https
          ${bind 443}
          default_backend upstream-https

        backend upstream-https
          ${upstreamServer cfg.upstream.httpsPort}

        frontend http
          ${bind 80}
          mode http
          default_backend upstream-http

        backend upstream-http
          mode http
          # a connection carries the address of one client in its PROXY header: never shared
          http-reuse never
          ${upstreamServer cfg.upstream.httpPort}

        # TCP (mail): forwarded to the cluster, which reads the PROXY header of its mail server
        ${lib.concatMapStringsSep "\n" (port: ''
        frontend tcp-${toString port}
          ${bind port}
          default_backend upstream-tcp-${toString port}

        backend upstream-tcp-${toString port}
          ${upstreamServer (port + cfg.upstream.tcpPortOffset)}
        '') cfg.upstream.tcpPorts}
      '';
    };

    # `source`: the connections to the cluster leave with the address of the tunnel, the only one its peer accepts
    systemd.services.haproxy = {
      after = [ "wireguard-${ifName}.service" ];
      wants = [ "wireguard-${ifName}.service" ];
    };

    systemd.services.edge-udp = lib.mkIf (cfg.upstream.udpPorts != [ ]) {
      description = "UDP ports of the entry point of the cluster";
      wantedBy = [ "multi-user.target" ];
      after = [ "wireguard-${ifName}.service" ];
      wants = [ "wireguard-${ifName}.service" ];
      serviceConfig = {
        ExecStart = "${pkgs.nginx}/bin/nginx -e stderr -c ${udpConfig} -p /run/edge-udp/";
        Restart = "on-failure";
        RuntimeDirectory = "edge-udp";
        DynamicUser = true;
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };

    # The relay of the outgoing mails: only the cluster (the address of its entry point in the tunnel) can use it, nothing is delivered
    # locally, the mails leave from the address of the node.
    services.postfix = lib.mkIf cfg.relay.enable {
      enable = true;
      settings.main = {
        myhostname = cfg.relay.hostname;
        inet_interfaces = "loopback-only";
        inet_protocols = "ipv4";
        mydestination = [ ];
        mynetworks = [ "${cfg.upstream.address}/32" ];
        smtpd_relay_restrictions = "permit_mynetworks, reject";
        smtp_tls_security_level = "may";
        smtp_helo_name = "$myhostname";
      };
      # the smtpd of the master.cf listens on the tunnel address and the port of the relay, not on the port 25 of every address (the
      # haproxy has it)
      settings.master.smtp_inet.name = lib.mkForce "${cfg.address}:${toString cfg.relay.port}";
    };

    systemd.services.postfix = lib.mkIf cfg.relay.enable {
      after = [ "wireguard-${ifName}.service" ];
      wants = [ "wireguard-${ifName}.service" ];
    };
  };
}
