{ config, lib, pkgs, ... }:
let
  cfg = config.bcl.edge;
  ifName = "wg-edge";
  # the private key of the tunnel: derived from the SSH host key at each start, never stored
  wgKeyFile = "/run/wireguard/${ifName}.key";

  destinations = lib.attrValues cfg.destinations;
  defaults = lib.filter (d: d.default) destinations;
  defaultDestination = if defaults == [ ] then null else lib.head defaults;

  tcpPorts = lib.concatMap (d: d.tcpPorts) destinations;
  udpPorts = lib.concatMap (d: d.udpPorts) destinations;
  hostnames = lib.concatMap (d: d.hostnames) destinations;
  duplicates = list: lib.unique (lib.filter (x: lib.count (y: y == x) list > 1) list);

  # every public port listens on IPv4 and IPv6 (nginx makes the IPv6 socket `ipv6only` by default)
  listen = port: params: ''
    listen ${toString port}${params};
    listen [::]:${toString port}${params};
  '';

  # the connections to a cluster leave from the address of this node in the tunnel, the only source its peer accepts
  streamProxy = ''
    proxy_bind ${cfg.address};
    proxy_connect_timeout 10s;
  '';

  httpProxy = d: ''
    location / {
      proxy_pass http://${d.address}:${toString d.httpPort};
      proxy_bind ${cfg.address};
      proxy_http_version 1.1;
      proxy_set_header Host $host;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Forwarded-Proto http;
      proxy_set_header Connection "";
    }
  '';

  destinationModule = { name, ... }: {
    options = {
      address = lib.mkOption {
        type = lib.types.str;
        example = "10.99.0.254";
        description = ''
          Address of the entry point of the cluster in the tunnel network (`tunnel.address` of the chart `app-edge`): one per cluster,
          different from the addresses of the edge nodes.
        '';
      };

      publicKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "WireGuard public key of the cluster. Without it the tunnel has no peer for this cluster yet.";
      };

      hostnames = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ ".example.com" ];
        description = ''
          Names served by this cluster, read from the SNI of the TLS connections (443) and from the `Host` of the HTTP requests (80): an
          exact name (`example.com`), a wildcard (`*.example.com`) or both at once (`.example.com`), the names of nginx.
        '';
      };

      default = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Receives the connections whose name matches no `hostnames` (one destination at most). Without a default destination they are
          closed.
        '';
      };

      httpsPort = lib.mkOption {
        type = lib.types.port;
        default = 8443;
        description = "Port of the entry point of the cluster for the TLS connections (with the PROXY protocol).";
      };

      httpPort = lib.mkOption {
        type = lib.types.port;
        default = 9080;
        description = ''
          Port of the entry point of the cluster for the HTTP requests (port 80: the redirections to HTTPS and the ACME HTTP-01
          challenges). nginx routes them by `Host` and sends the address of the client in `X-Forwarded-For`, not with the PROXY protocol.
        '';
      };

      tcpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ ];
        example = [ 25 465 993 ];
        description = ''
          TCP ports of this cluster (each public port belongs to one destination), opened to everybody and forwarded as they are, with the
          PROXY protocol (the address of the client in its header), to the entry point of the cluster on `tcpPortOffset` + the port.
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
          UDP ports of this cluster (each public port belongs to one destination), opened to everybody and forwarded (one session for each
          client) to the entry point of the cluster on `udpPortOffset` + the port. There is no PROXY header for UDP: the cluster does not
          see the address of the client.
        '';
      };

      udpPortOffset = lib.mkOption {
        type = lib.types.ints.between 1 60000;
        default = 10000;
        description = "Added to a port of `udpPorts` to get the port of the entry point of the cluster.";
      };
    };
  };
in
{
  options.bcl.edge = {
    enable = lib.mkEnableOption ''
      the node as an entry point of clusters from the internet (like a Cloudflare Tunnel, no router in the path). Each cluster
      (`destinations`) dials the node with WireGuard: the node only listens, and each side keeps its own private key, only the public keys
      are exchanged. An nginx owns the public ports: 443 is routed by the SNI and forwarded as it is (TLS ends in the cluster) with the
      address of the client in the PROXY protocol, 80 is routed by the `Host`, and the other TCP and UDP ports by port. Several nodes can do
      it for the same clusters (one DNS record each): each has its own tunnel `address`. The private key of the tunnel is the SSH host key
      of the node (`sshKeyFile`) converted to X25519 (the conversion of `ssh-to-age`): the public key to declare on the clusters is given by
      `wg show ${ifName} public-key` on the node, or computed offline from the SSH private key with
      `grep -v -e '^-----' <key> | base64 -d | tail -c +162 | head -c 32 | openssl dgst -sha512 -binary | head -c 32 | base64 | wg pubkey`.

      This is only the service: the network, the firewall (it has to be enabled, the module opens its ports) and the disk of the node are
      the business of the host, see the role `edge` for a plain VPS. The ports 80 and 443 must be free (not the ones of a Gateway running
      with `hostNetwork`)
    '';

    cidr = lib.mkOption {
      type = lib.types.str;
      default = "10.99.0.0/24";
      description = "Tunnel network, the same for the nodes and the clusters (the chart `app-edge` has the same default).";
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
      description = "UDP port of the tunnel, the clusters dial it on the public address of the node.";
    };

    destinations = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule destinationModule);
      default = { };
      example = lib.literalExpression ''
        {
          main = { address = "10.99.0.254"; publicKey = "<public key>"; hostnames = [ ".example.com" ]; tcpPorts = [ 25 465 993 ]; };
          lab = { address = "10.99.0.253"; publicKey = "<public key>"; hostnames = [ ".example.org" ]; };
        }
      '';
      description = ''
        The clusters this node is the entry point of, by name: one WireGuard peer each (its `address` in the tunnel network), the names it
        serves on 80 and 443 and the TCP and UDP ports it owns.
      '';
    };

    upstream = {
      address = lib.mkOption {
        type = lib.types.str;
        default = lib.bcl.net.cidrhost cfg.cidr (-2);
        defaultText = lib.literalExpression "last usable address of `bcl.edge.cidr`";
        description = "Legacy, see `destinations`: `address` of the destination `upstream`.";
      };

      publicKey = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Legacy, see `destinations`: when set, the `upstream` options declare the destination `upstream`, the default one (every name),
          with these ports.
        '';
      };

      httpsPort = lib.mkOption {
        type = lib.types.port;
        default = 8443;
        description = "Legacy, see `destinations`.";
      };

      tcpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ 25 465 993 ]; # smtp, submissions, imaps
        description = "Legacy, see `destinations`.";
      };

      tcpPortOffset = lib.mkOption {
        type = lib.types.ints.between 1 60000;
        default = 10000;
        description = "Legacy, see `destinations`.";
      };

      udpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ ];
        description = "Legacy, see `destinations`.";
      };

      udpPortOffset = lib.mkOption {
        type = lib.types.ints.between 1 60000;
        default = 10000;
        description = "Legacy, see `destinations`.";
      };
    };

    egress.enable = lib.mkEnableOption ''
      the outgoing connections of the clusters through this node (the SOCKS proxy of the chart `app-edge`, see its `egress`): what comes from
      the entry point of a destination (its `address`) towards the internet is forwarded and leaves from the public address of the node
      (NAT), the same one the `tcpPorts` and `udpPorts` are published on. The answers come back by the tunnel. Nothing else is forwarded:
      the other addresses of the tunnel network have no NAT
    '';

    relay = {
      enable = lib.mkEnableOption ''
        the relay of the outgoing mails of the clusters: a Postfix that only listens on the tunnel address (port `relay.port`), accepts the
        mails of the destinations only, and delivers them from the address of the node, the one of its reverse DNS and of the SPF record of
        the domains. A cluster sends its mails to it through the tunnel (its mail server has no direct access to the port 25 of the
        internet)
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
    bcl.edge.destinations = lib.mkIf (cfg.upstream.publicKey != null) {
      upstream = {
        inherit (cfg.upstream) address publicKey httpsPort tcpPorts tcpPortOffset udpPorts udpPortOffset;
        default = true;
      };
    };

    assertions = [
      {
        assertion = lib.length defaults <= 1;
        message = "bcl.edge.destinations: one default destination at most, not ${toString (map (d: d.address) defaults)}.";
      }
      {
        assertion = duplicates tcpPorts == [ ] && !(lib.elem 80 tcpPorts) && !(lib.elem 443 tcpPorts);
        message = "bcl.edge.destinations: a TCP port belongs to one destination, 80 and 443 to none (${toString (duplicates tcpPorts)}).";
      }
      {
        assertion = duplicates udpPorts == [ ] && !(lib.elem cfg.listenPort udpPorts);
        message = "bcl.edge.destinations: a UDP port belongs to one destination, the tunnel port to none (${toString (duplicates udpPorts)}).";
      }
      {
        assertion = duplicates hostnames == [ ];
        message = "bcl.edge.destinations: a name belongs to one destination (${toString (duplicates hostnames)}).";
      }
      {
        assertion = duplicates (map (d: d.address) destinations ++ [ cfg.address ]) == [ ];
        message = "bcl.edge.destinations: each destination has its own address in the tunnel network, not the one of the node.";
      }
    ];

    networking.wireguard.interfaces.${ifName} = {
      ips = [ "${cfg.address}/${toString (lib.bcl.net.cidrPrefixLength cfg.cidr)}" ];
      listenPort = cfg.listenPort;
      mtu = 1380; # the tunnel runs over the pod network of the cluster (vxlan)
      privateKeyFile = wgKeyFile;
      peers = map (d: {
        publicKey = d.publicKey;
        allowedIPs = [ "${d.address}/32" ];
      }) (lib.filter (d: d.publicKey != null) destinations);
    };

    networking.firewall = {
      allowedTCPPorts = [ 80 443 ] ++ tcpPorts;
      allowedUDPPorts = [ cfg.listenPort ] ++ udpPorts;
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

    # the NAT of the entry points of the clusters only (`internalIPs`, any other source is not translated), whatever the interface of the
    # node: the address of the tunnel can not be the source of a packet that comes from elsewhere
    networking.nat = lib.mkIf (cfg.egress.enable && destinations != [ ]) {
      enable = true;
      internalIPs = map (d: "${d.address}/32") destinations;
    };

    # the queue of the relay holds the mails it accepted and did not deliver yet (the root is a tmpfs)
    environment.persistence."/nix".directories = lib.optional cfg.relay.enable { directory = "/var/lib/postfix"; };

    services.nginx = {
      enable = true;
      # 443: forwarded as it is (the certificates are the ones of the clusters), routed by the SNI. The TCP ports: forwarded to the cluster
      # that owns them, which reads the PROXY header (v1, the client is the connection) in its entry point. The UDP ports: a session for each
      # client address, ended after `proxy_timeout` without a datagram; `reuseport` keeps the datagrams of a client on one worker.
      streamConfig = ''
        map $ssl_preread_server_name $edge_https {
          hostnames;
          ${lib.concatMapStrings (d: lib.concatMapStrings (h: "${h} ${d.address}:${toString d.httpsPort};\n") d.hostnames) destinations}
          ${lib.optionalString (defaultDestination != null) "default ${defaultDestination.address}:${toString defaultDestination.httpsPort};"}
        }

        server {
          ${listen 443 ""}
          ssl_preread on;
          proxy_pass $edge_https;
          proxy_protocol on;
          proxy_timeout 1h;
          ${streamProxy}
        }
        ${lib.concatMapStrings (d: lib.concatMapStrings (port: ''
          server {
            ${listen port ""}
            proxy_pass ${d.address}:${toString (port + d.tcpPortOffset)};
            proxy_protocol on;
            proxy_timeout 1h;
            ${streamProxy}
          }
        '') d.tcpPorts) destinations}
        ${lib.concatMapStrings (d: lib.concatMapStrings (port: ''
          server {
            ${listen port " udp reuseport"}
            proxy_pass ${d.address}:${toString (port + d.udpPortOffset)};
            proxy_timeout 60s;
            ${streamProxy}
          }
        '') d.udpPorts) destinations}
      '';

      # 80: routed by the `Host` (the ACME HTTP-01 challenges of each cluster, its redirections to HTTPS). A name of no destination goes to
      # the default destination, or is closed without an answer.
      appendHttpConfig = ''
        server {
          ${listen 80 " default_server"}
          ${if defaultDestination != null then httpProxy defaultDestination else "return 444;"}
        }
        ${lib.concatMapStrings (d: lib.optionalString (d.hostnames != [ ]) ''
          server {
            ${listen 80 ""}
            server_name ${toString d.hostnames};
            ${httpProxy d}
          }
        '') destinations}
      '';
    };

    systemd.services.nginx = {
      after = [ "wireguard-${ifName}.service" ];
      wants = [ "wireguard-${ifName}.service" ];
    };

    # The relay of the outgoing mails: only the clusters (the addresses of their entry points in the tunnel) can use it, nothing is
    # delivered locally, the mails leave from the address of the node.
    services.postfix = lib.mkIf cfg.relay.enable {
      enable = true;
      settings.main = {
        myhostname = cfg.relay.hostname;
        inet_interfaces = "loopback-only";
        inet_protocols = "ipv4";
        mydestination = [ ];
        mynetworks = map (d: "${d.address}/32") destinations;
        smtpd_relay_restrictions = "permit_mynetworks, reject";
        smtp_tls_security_level = "may";
        smtp_helo_name = "$myhostname";
      };
      # the smtpd of the master.cf listens on the tunnel address and the port of the relay, not on the port 25 of every address (nginx has
      # it)
      settings.master.smtp_inet.name = lib.mkForce "${cfg.address}:${toString cfg.relay.port}";
    };

    systemd.services.postfix = lib.mkIf cfg.relay.enable {
      after = [ "wireguard-${ifName}.service" ];
      wants = [ "wireguard-${ifName}.service" ];
    };
  };
}
