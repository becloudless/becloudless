{ config, lib, pkgs, ... }:
let
  cfg = config.bcl.edge;
  ifName = "wg-edge";
  # the private key of the tunnel: derived from the SSH host key at each start, never stored
  wgKeyFile = "/run/wireguard/${ifName}.key";

  destinations = lib.attrValues cfg.destinations;
  # the entry points of a destination (the replicas of its tunnel): the replica i has the key i of `publicKeys` and the host i + 1 of `cidr`.
  # Without a key yet, the address of the first replica still makes a valid upstream (that does not answer)
  peersOf = d: lib.imap0 (i: publicKey: { address = lib.bcl.net.cidrhost d.cidr (i + 1); inherit publicKey; }) d.publicKeys;
  addressesOf = d: if d.publicKeys == [ ] then [ (lib.bcl.net.cidrhost d.cidr 1) ] else map (p: p.address) (peersOf d);
  cidrs = map (d: d.cidr) destinations;
  overlapping = lib.concatLists (lib.imap0 (i: a: map (b: "${a} ${b}") (lib.filter (lib.bcl.net.cidrOverlaps a) (lib.drop (i + 1) cidrs))) cidrs);
  defaults = lib.filter (d: d.default) destinations;
  defaultDestination = if defaults == [ ] then null else lib.head defaults;

  tcpPorts = lib.concatMap (d: d.tcpPorts) destinations;
  udpPorts = lib.concatMap (d: d.udpPorts) destinations;
  hostnames = lib.concatMap (d: d.hostnames) destinations;
  duplicates = list: lib.unique (lib.filter (x: lib.count (y: y == x) list > 1) list);

  # the mail shared by the destinations: 25 by the domain of the recipient (nginx `mail`), 465 and 993 by the SNI
  mailDomains = lib.concatMap (d: map lib.toLower d.mail.domains) destinations;
  mailHostnames = lib.concatMap (d: d.mail.hostnames) destinations;
  smtpEnabled = mailDomains != [ ];
  mailTlsPorts = lib.optionals (mailHostnames != [ ]) [ 465 993 ];
  mailPorts = lib.optional smtpEnabled 25 ++ mailTlsPorts;
  mailCertDir = config.security.acme.certs.${cfg.mail.hostname}.directory;
  mailAuthSocket = "/run/nginx/edge-mail-auth.sock";
  # out of /var/lib/acme: that one is persisted (a bind mount), which hides the webroot tmpfiles created before the mount on the switch that adds it
  acmeWebroot = "/run/acme-challenge";
  # the `RCPT TO:<user@domain>` line of the recipient, as nginx gives it to `auth_http`
  recipientRegex = domain: "~*@${lib.replaceStrings [ "." ] [ "\\." ] domain}>";

  # every public port listens on IPv4 and IPv6 (nginx makes the IPv6 socket `ipv6only` by default)
  listen = port: params: ''
    listen ${toString port}${params};
    listen [::]:${toString port}${params};
  '';

  # the connections to a cluster leave from the address of this node in the tunnel, the only source its peer accepts. A replica of the
  # entry point that does not answer (its tunnel is down: the SYN is lost) is left for the next one after `proxy_connect_timeout`, and
  # skipped for `fail_timeout`
  streamProxy = ''
    proxy_bind ${cfg.address};
    proxy_connect_timeout 3s;
  '';

  # a group of servers for each destination and port of its entry points: `edge-<destination>-<suffix>`
  upstreamName = d: suffix: "edge-${d._name}-${suffix}";
  upstreamBlock = d: suffix: port: ''
    upstream ${upstreamName d suffix} {
      ${lib.concatMapStrings (a: "server ${a}:${toString port} max_fails=1 fail_timeout=10s;\n") (addressesOf d)}
    }
  '';

  # the port 25 of a destination for the `mail` proxy, which takes one server only (`Auth-Server`): a local stream server of its own
  # loopback address that forwards to the entry points, with the PROXY header of the sender read and sent on
  smtpDestinations = lib.filter (d: d.mail.domains != [ ]) destinations;
  smtpLocalAddress = d: "127.0.1.${toString (1 + lib.lists.findFirstIndex (x: x._name == d._name) 0 smtpDestinations)}";

  httpProxy = d: ''
    location / {
      proxy_pass http://${upstreamName d "http"};
      proxy_connect_timeout 3s;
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
      _name = lib.mkOption {
        type = lib.types.str;
        default = name;
        internal = true;
        readOnly = true;
      };

      cidr = lib.mkOption {
        type = lib.types.str;
        example = "10.99.60.0/24";
        description = ''
          Block of the entry point of the cluster in the tunnel network (`tunnel.cidr` of the chart `app-edge`): the replica i of its tunnel
          (0, 1, ...) has the host i + 1 of the block (`10.99.60.1`, `10.99.60.2`, ...). One block per cluster, in `bcl.edge.cidr`, without the
          addresses of the edge nodes.
        '';
      };

      publicKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "<public key of the replica 0>" "<public key of the replica 1>" ];
        description = ''
          WireGuard public keys of the replicas of the tunnel of the cluster, in order (the replica i has its own key and the host i + 1 of
          `cidr`): one peer each. The first one is the key of the Secret of the chart `app-edge`, the others are derived from it (printed in the
          logs of their pods). The connections are spread over the replicas, a replica that does not answer is skipped (the TCP ports, not the
          UDP ones: a datagram that is lost is not seen). Empty: the cluster has no peer yet.
        '';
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

      mail = {
        domains = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "example.com" ];
          description = ''
            Mail domains of this cluster: the port 25 of the node is shared by the destinations. An nginx `mail` proxy answers the sender
            (STARTTLS with the certificate of `bcl.edge.mail.hostname`), reads the domain of the first recipient, and goes on with the
            cluster of that domain on `tcpPortOffset` + 25, with the PROXY protocol (the address of the sender in its header): the mail server
            of the cluster receives the `EHLO` of the node (its `mail.hostname`, the one of the sender is lost), the `MAIL FROM` and `RCPT TO`
            of the sender, then the rest of the session as it is. An unknown
            domain is refused (550), the node relays nothing. A sender that puts the recipients of two clusters in one transaction reaches
            the cluster of the first one: the mail server refuses the others (a temporary error, `defer_unauth_destination` in Postfix, lets
            the sender retry them separately).
          '';
        };

        hostnames = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "mail.example.com" ];
          description = ''
            Names of the mail server of this cluster for the clients (the ports 465 and 993, implicit TLS, shared by the destinations): routed
            by the SNI and forwarded as they are (TLS ends in the cluster) to `tcpPortOffset` + the port, with the PROXY protocol. Same forms
            as `hostnames`. The ports with STARTTLS (587, 143, 4190) can not be routed: they are `tcpPorts` of a single destination. The port 80
            routes them to the cluster too (the ACME HTTP-01 challenges of its certificate).
          '';
        };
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
      it for the same clusters (one DNS record each): each has its own tunnel `address`. The private key of the tunnel is derived from the SSH host
      key of the node (`sshKeyFile`) and its hostname: the first 32 bytes of the SHA-512 of the ed25519 seed followed by the hostname, so
      the nodes that share an SSH host key (a group) still have their own key (a cluster peers by the public key). The public key to
      declare on the clusters is given by `wg show ${ifName} public-key` on the node, or computed offline from the SSH private key with
      `{ grep -v -e '^-----' <key> | base64 -d | tail -c +162 | head -c 32; printf %s <hostname>; } | openssl dgst -sha512 -binary | head -c 32 | base64 | wg pubkey`.

      This is only the service: the network, the firewall (it has to be enabled, the module opens its ports) and the disk of the node are
      the business of the host, see the role `edge` for a plain VPS. The ports 80 and 443 must be free (not the ones of a Gateway running
      with `hostNetwork`)
    '';

    cidr = lib.mkOption {
      type = lib.types.str;
      default = "10.99.0.0/16";
      description = ''
        Tunnel network, the same for the nodes and the clusters (`tunnel.prefixLength` of the chart `app-edge`): the nodes in its first /24
        (`address`), each cluster in a block of its own (`destinations.<name>.cidr`, for example `10.99.<vlan>.0/24`).
      '';
    };

    address = lib.mkOption {
      type = lib.types.str;
      default = lib.bcl.net.cidrhost cfg.cidr (lib.bcl.net.hostNumberSuffix config.networking.hostName);
      defaultText = lib.literalExpression "host number of `networking.hostName` in `bcl.edge.cidr`";
      example = "10.99.0.1";
      description = ''
        Address of this node in the tunnel network (one per node). By default the trailing digits of the hostname are the host number in
        `cidr` (hostname `edge1` with `10.99.0.0/16` gives `10.99.0.1`), like the nodes of a cluster.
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
          main = { cidr = "10.99.60.0/24"; publicKeys = [ "<public key>" ]; hostnames = [ ".example.com" ]; tcpPorts = [ 25 465 993 ]; };
          lab = { cidr = "10.99.70.0/24"; publicKeys = [ "<public key>" "<public key of the replica 1>" ]; hostnames = [ ".example.org" ]; };
        }
      '';
      description = ''
        The clusters this node is the entry point of, by name: one WireGuard peer for each replica of its entry point (`cidr`, `publicKeys`), the names it
        serves on 80 and 443 and the TCP and UDP ports it owns.
      '';
    };

    upstream = {
      cidr = lib.mkOption {
        type = lib.types.str;
        example = "10.99.50.0/24";
        description = "Legacy, see `destinations`: `cidr` of the destination `upstream` (one replica, the key `publicKey`).";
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
      the entry point of a destination (its `cidr`) towards the internet is forwarded and leaves from the public address of the node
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

    mail = {
      hostname = lib.mkOption {
        type = lib.types.str;
        default = cfg.relay.hostname;
        defaultText = lib.literalExpression "config.bcl.edge.relay.hostname";
        example = "edge1.example.com";
        description = ''
          Name of the node for the port 25 (`mail.domains` of the destinations): its greeting, and its certificate for STARTTLS, a Let's
          Encrypt one (ACME HTTP-01 on the port 80 of the node: the name must resolve to the node and be no name of a destination).
        '';
      };

      sizeLimit = lib.mkOption {
        type = lib.types.ints.positive;
        default = 52428800;
        description = "Size of a mail announced on the port 25 (`SIZE` of the EHLO), the limit of the mail servers of the clusters.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    bcl.edge.destinations = lib.mkIf (cfg.upstream.publicKey != null) {
      upstream = {
        inherit (cfg.upstream) cidr httpsPort tcpPorts tcpPortOffset udpPorts udpPortOffset;
        publicKeys = [ cfg.upstream.publicKey ];
        default = true;
      };
    };

    assertions = [
      {
        assertion = lib.length defaults <= 1;
        message = "bcl.edge.destinations: one default destination at most, not ${toString (map (d: d._name) defaults)}.";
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
        assertion = overlapping == [ ] && lib.all (c: lib.bcl.net.cidrOverlaps cfg.cidr c && !(lib.bcl.net.cidrContains c cfg.address)) cidrs;
        message = "bcl.edge.destinations: each cluster has a block of its own (`cidr`) in the tunnel network `${cfg.cidr}`, without the address of the node `${cfg.address}` (overlapping: ${toString overlapping}).";
      }
      {
        assertion = lib.all (d: lib.length d.publicKeys <= lib.bcl.net.cidrSize d.cidr - 2) destinations;
        message = "bcl.edge.destinations: more `publicKeys` than addresses in the `cidr` of a destination.";
      }
      {
        assertion = duplicates mailDomains == [ ] && duplicates mailHostnames == [ ];
        message = "bcl.edge.destinations: a mail domain or name belongs to one destination (${toString (duplicates mailDomains ++ duplicates mailHostnames)}).";
      }
      {
        assertion = lib.all (port: !(lib.elem port tcpPorts)) mailPorts;
        message = "bcl.edge.destinations: the ports ${toString mailPorts} are shared by the `mail` of the destinations, they can not be `tcpPorts`.";
      }
    ];

    networking.wireguard.interfaces.${ifName} = {
      ips = [ "${cfg.address}/${toString (lib.bcl.net.cidrPrefixLength cfg.cidr)}" ];
      listenPort = cfg.listenPort;
      mtu = 1380; # the tunnel runs over the pod network of the cluster (vxlan)
      privateKeyFile = wgKeyFile;
      peers = map (p: {
        publicKey = p.publicKey;
        allowedIPs = [ "${p.address}/32" ];
      }) (lib.concatMap peersOf destinations);
    };

    networking.firewall = {
      allowedTCPPorts = [ 80 443 ] ++ tcpPorts ++ mailPorts;
      allowedUDPPorts = [ cfg.listenPort ] ++ udpPorts;
      interfaces.${ifName}.allowedTCPPorts = lib.optional cfg.relay.enable cfg.relay.port;
    };

    # an OpenSSH ed25519 key file has a fixed layout (no passphrase): the 32 bytes of the seed are at the offset 161 of the decoded body. The
    # X25519 key is the first 32 bytes of the SHA-512 of the seed and the hostname (WireGuard clamps it itself)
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
        # the hostname makes the key of each node unique, also when nodes share the SSH host key (a group)
        { grep -v -e '^-----' ${lib.escapeShellArg cfg.sshKeyFile} | base64 -d | tail -c +162 | head -c 32
          printf '%s' ${lib.escapeShellArg config.networking.hostName}; } \
          | openssl dgst -sha512 -binary | head -c 32 | base64 > ${wgKeyFile}
        [ "$(wc -c < ${wgKeyFile})" -eq 45 ]
      '';
    };

    # the NAT of the entry points of the clusters only (`internalIPs`, any other source is not translated), whatever the interface of the
    # node: the address of the tunnel can not be the source of a packet that comes from elsewhere
    networking.nat = lib.mkIf (cfg.egress.enable && destinations != [ ]) {
      enable = true;
      internalIPs = cidrs;
    };

    # the queue of the relay holds the mails it accepted and did not deliver yet (the root is a tmpfs), the certificate of the port 25 is
    # kept (the rate limits of Let's Encrypt)
    environment.persistence."/nix".directories =
      lib.optional cfg.relay.enable { directory = "/var/lib/postfix"; }
      ++ lib.optional smtpEnabled { directory = "/var/lib/acme"; user = "acme"; group = "acme"; mode = "0755"; };

    # the certificate of the port 25: HTTP-01, the challenge is served by the server of `mail.hostname` on the port 80
    security.acme = lib.mkIf smtpEnabled {
      acceptTerms = lib.mkDefault true;
      certs.${cfg.mail.hostname} = {
        webroot = acmeWebroot;
        group = config.services.nginx.group;
        reloadServices = [ "nginx.service" ];
      };
    };

    services.nginx = {
      enable = true;
      # the `mail` module is not in the default build
      package = lib.mkIf smtpEnabled (lib.mkDefault (pkgs.nginx.override { withMail = true; }));
      # 443: forwarded as it is (the certificates are the ones of the clusters), routed by the SNI. The TCP ports: forwarded to the cluster
      # that owns them, which reads the PROXY header (v1, the client is the connection) in its entry point. The UDP ports: a session for each
      # client address, ended after `proxy_timeout` without a datagram; `reuseport` keeps the datagrams of a client on one worker. Each
      # destination and port is a group of servers (`upstreamBlock`), the replicas of the entry point of the cluster.
      streamConfig = ''
        ${lib.concatMapStrings (d: upstreamBlock d "https" d.httpsPort) destinations}
        map $ssl_preread_server_name $edge_https {
          hostnames;
          ${lib.concatMapStrings (d: lib.concatMapStrings (h: "${h} ${upstreamName d "https"};\n") d.hostnames) destinations}
          ${lib.optionalString (defaultDestination != null) "default ${upstreamName defaultDestination "https"};"}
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
          ${upstreamBlock d "tcp-${toString port}" (port + d.tcpPortOffset)}
          server {
            ${listen port ""}
            proxy_pass ${upstreamName d "tcp-${toString port}"};
            proxy_protocol on;
            proxy_timeout 1h;
            ${streamProxy}
          }
        '') d.tcpPorts) destinations}
        ${lib.concatMapStrings (d: lib.concatMapStrings (port: ''
          ${upstreamBlock d "udp-${toString port}" (port + d.udpPortOffset)}
          server {
            ${listen port " udp reuseport"}
            proxy_pass ${upstreamName d "udp-${toString port}"};
            proxy_timeout 60s;
            ${streamProxy}
          }
        '') d.udpPorts) destinations}
        ${lib.concatMapStrings (port: ''
          ${lib.concatMapStrings (d: upstreamBlock d "mail-${toString port}" (port + d.tcpPortOffset)) (lib.filter (d: d.mail.hostnames != [ ]) destinations)}
          map $ssl_preread_server_name $edge_mail_${toString port} {
            hostnames;
            ${lib.concatMapStrings (d: lib.concatMapStrings (h: "${h} ${upstreamName d "mail-${toString port}"};\n") d.mail.hostnames) destinations}
          }

          server {
            ${listen port ""}
            ssl_preread on;
            proxy_pass $edge_mail_${toString port};
            proxy_protocol on;
            proxy_timeout 1h;
            ${streamProxy}
          }
        '') mailTlsPorts}
        ${lib.concatMapStrings (d: ''
          # the port 25 of the destination `${d._name}`, from the `mail` proxy below (`Auth-Server`): the PROXY header it sends (the
          # sender) is read and sent on to the entry point
          ${upstreamBlock d "smtp" (25 + d.tcpPortOffset)}
          server {
            listen ${smtpLocalAddress d}:${toString (25 + d.tcpPortOffset)} proxy_protocol;
            set_real_ip_from 127.0.0.0/8;
            proxy_pass ${upstreamName d "smtp"};
            proxy_protocol on;
            proxy_timeout 10m;
            ${streamProxy}
          }
        '') smtpDestinations}
      '';

      # 25: the domain of the first recipient (`RCPT TO`) gives the destination. nginx answers the sender until then (STARTTLS ends here), asks
      # `auth_http` (the server of `mailAuthSocket` below), then opens the session with the mail server of the cluster: the PROXY header, the
      # `EHLO` of the sender (not XCLIENT: the mail servers do not trust it from us), its `MAIL FROM` and `RCPT TO`, then the rest as it is.
      # `proxy_pass_error_message`: the refusals of the mail server reach the sender.
      appendConfig = lib.optionalString smtpEnabled ''
        mail {
          server_name ${cfg.mail.hostname};
          auth_http unix:${mailAuthSocket}:/;
          proxy_pass_error_message on;
          xclient off;
          smtp_auth none;
          smtp_capabilities "SIZE ${toString cfg.mail.sizeLimit}" 8BITMIME ENHANCEDSTATUSCODES;

          server {
            ${listen 25 ""}
            protocol smtp;
            starttls on;
            ssl_certificate ${mailCertDir}/fullchain.pem;
            ssl_certificate_key ${mailCertDir}/key.pem;
            proxy_protocol on;
            proxy_timeout 10m;
          }
        }
      '';

      # 80: routed by the `Host` (the ACME HTTP-01 challenges of each cluster, its redirections to HTTPS), the `mail.hostnames` too (the
      # certificate of the mail server of the cluster). A name of no destination goes to the default destination, or is closed without an answer.
      appendHttpConfig = ''
        ${lib.concatMapStrings (d: upstreamBlock d "http" d.httpPort) destinations}
        server {
          ${listen 80 " default_server"}
          ${if defaultDestination != null then httpProxy defaultDestination else "return 444;"}
        }
        ${lib.concatMapStrings (d: let names = lib.unique (d.hostnames ++ d.mail.hostnames); in lib.optionalString (names != [ ]) ''
          server {
            ${listen 80 ""}
            server_name ${toString names};
            ${httpProxy d}
          }
        '') destinations}
        ${lib.optionalString smtpEnabled ''
          # the certificate of the port 25 (`mail.hostname`)
          server {
            ${listen 80 ""}
            server_name ${cfg.mail.hostname};
            location /.well-known/acme-challenge/ {
              root ${acmeWebroot};
            }
            location / {
              return 404;
            }
          }

          # `auth_http` of the port 25: `Auth-Server` and `Auth-Port` of the cluster of the domain of the recipient (its local stream server,
          # see `smtpLocalAddress`), or the refusal
          map $http_auth_smtp_to $edge_mail_server {
            default "";
            ${lib.concatMapStrings (d: lib.concatMapStrings (domain: "\"${recipientRegex domain}\" ${smtpLocalAddress d};\n") d.mail.domains) destinations}
          }

          map $http_auth_smtp_to $edge_mail_port {
            default "";
            ${lib.concatMapStrings (d: lib.concatMapStrings (domain: "\"${recipientRegex domain}\" ${toString (25 + d.tcpPortOffset)};\n") d.mail.domains) destinations}
          }

          server {
            listen unix:${mailAuthSocket};
            access_log off;
            location / {
              if ($edge_mail_server = "") {
                # `Auth-Wait`: the session goes on after the refusal (nginx closes it without), the next recipients are asked again
                add_header Auth-Status "Relay access denied" always;
                add_header Auth-Error-Code "550 5.7.1" always;
                add_header Auth-Wait 1 always;
                return 200;
              }
              add_header Auth-Status OK always;
              add_header Auth-Server $edge_mail_server always;
              add_header Auth-Port $edge_mail_port always;
              return 200;
            }
          }
        ''}
      '';
    };

    systemd.services.nginx = {
      after = [ "wireguard-${ifName}.service" ] ++ lib.optional smtpEnabled "acme-${cfg.mail.hostname}.service";
      wants = [ "wireguard-${ifName}.service" ] ++ lib.optional smtpEnabled "acme-${cfg.mail.hostname}.service";
      # the challenge needs nginx: it runs before the order of the certificate (nginx starts with the self-signed one of `acme-<name>`)
      before = lib.optional smtpEnabled "acme-order-renew-${cfg.mail.hostname}.service";
    };

    # The relay of the outgoing mails: only the clusters (the addresses of their entry points in the tunnel) can use it, nothing is
    # delivered locally, the mails leave from the address of the node.
    services.postfix = lib.mkIf cfg.relay.enable {
      enable = true;
      settings.main = {
        # the MX of the domains of the destinations are the nodes: a mail between two of them goes through the port 25 of a node, maybe
        # this one, whose EHLO is `mail.hostname`. Postfix takes an EHLO with its own `myhostname` for a loop and bounces the mail, so it
        # gets another name (only in its headers), the HELO stays the reverse DNS name
        myhostname = "relay.${cfg.relay.hostname}";
        inet_interfaces = "loopback-only";
        inet_protocols = "ipv4";
        mydestination = [ ];
        mynetworks = cidrs;
        smtpd_relay_restrictions = "permit_mynetworks, reject";
        smtp_tls_security_level = "may";
        smtp_helo_name = cfg.relay.hostname;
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
