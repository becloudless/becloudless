{ inputs, config, lib, pkgs, utils, ... }:
{
  options.bcl.role.nas.nfs = {
    enable = lib.mkEnableOption ''
      the NFS export of `path`, NFSv4.2 only, over TLS with the certificate of the client required (RFC 9289, `xprtsec=mtls`: the kernel asks
      `tlshd` for the handshake). The clients are authenticated by their certificate (signed by the CA of `ca_crt`), not by their address: `allowedClients`
      is only a second barrier. Every request is mapped (`all_squash`) to the user `media`: a client can not be root of the export nor claim another
      identity. The secrets of the group file (`bcl.role.secretFile`) are `nfs_ca_crt`, `nfs_tls_crt` and `nfs_tls_key` (the certificate of the
      server, its name is the one the clients mount)
    '';
    path = lib.mkOption {
      type = lib.types.str;
      default = "/data";
      description = ''
        The path of the export for the clients (NFSv4 namespace: the server is the root `/`, the clients mount `<path>/media`, `share` and `subDir`
        of app-csi-nfs). It is not a folder of the server: see `mediaDir`.
      '';
    };
    mediaDir = lib.mkOption {
      type = lib.types.str;
      example = "/disks/hdd1/media";
      description = ''
        The folder of the server that the clients see as `<path>/media` (owned by the user `media`), mounted by the apps of the clusters (app-csi-nfs,
        StorageClass `nfs-media`): `downloads` (qbittorrent) and `library` (radarr, sonarr). They are in the same folder, so the imports are hardlinks.

        It must be on ONE disk (a real filesystem), not in the mergerfs pool: nfsd identifies the files of a FUSE filesystem by node numbers that
        mergerfs gives at runtime, so after a restart of the server every handle of the clients is stale ("Stale file handle") until they mount
        again. The handles of a disk survive it. The disk also keeps the downloads and the library together (hardlinks), and the pool still shows
        the files (`/data/media`).
      '';
    };
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.168.50.0/24" ];
      description = "The networks (or hosts) that may mount the export.";
    };
    uid = lib.mkOption {
      type = lib.types.int;
      default = 10000;
      description = "The uid of the user `media`, which every request is mapped to (and its gid).";
    };
    fsid = lib.mkOption {
      type = lib.types.str;
      default = "6f3c1d52-8a0e-4b7a-9c41-2d5e7b90a1f3";
      description = "The `fsid` of the export of `mediaDir`. It must not change: it is part of the handles of the clients.";
    };
  };

  options.bcl.role.nas.sftpUsers = lib.mkOption {
    default = { };
    description = ''
      SFTP-only users. Each user is public-key only, has no shell, and is
      chrooted in /nix/data/<name>. Writable data goes in /nix/data/<name>/data
      (the chroot root must stay root-owned).
    '';
    type = lib.types.attrsOf (lib.types.submodule {
      options.authorizedKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "SSH public keys allowed to log in as this user.";
      };
    });
  };

  config = lib.mkMerge [
    { bcl.role.knownRoles = [ "nas" ]; }
    (lib.mkIf (config.bcl.role.name == "nas") (
      let
        sftpUsers = config.bcl.role.nas.sftpUsers;
      in {

      security.sudo.wheelNeedsPassword = false;

      environment.systemPackages = [
        pkgs.mergerfs
        inputs.fim.packages.${pkgs.stdenv.hostPlatform.system}.fim
      ];

      users.groups = { sftp-only = { }; } // lib.mapAttrs (_: _: { }) sftpUsers;

      users.users = lib.mapAttrs (name: u: {
        isSystemUser = true;
        group = name;
        extraGroups = [ "sftp-only" ];
        home = "/nix/data/${name}";
        shell = "/run/current-system/sw/bin/nologin";
        openssh.authorizedKeys.keys = u.authorizedKeys;
      }) sftpUsers;

      services.openssh.extraConfig = lib.mkIf (sftpUsers != { }) ''
        Match Group sftp-only
          ChrootDirectory /nix/data/%u
          ForceCommand internal-sftp -d /data
          AllowTcpForwarding no
          AllowAgentForwarding no
          X11Forwarding no
          PermitTTY no
      '';

      # sshd refuses a chroot directory that is not root-owned or is writable by
      # others, and applies the same check to EVERY parent component, so /nix/data
      # itself must be root:root and not group/world-writable too. The user's
      # writable area is the `data` subdirectory, which internal-sftp starts
      # in (-d /data).
      systemd.tmpfiles.rules = lib.optionals (sftpUsers != { }) (
        [ "d /nix/data 0755 root root -" "d /nix/data 0755 root root -" ]
        ++ lib.concatLists (lib.mapAttrsToList (name: _: [
          "d /nix/data/${name} 0755 root root -"
          "d /nix/data/${name}/data 0700 ${name} ${name} -"
        ]) sftpUsers)
      );

    }))

    (lib.mkIf (config.bcl.role.name == "nas" && config.bcl.role.nas.nfs.enable) (
      let
        cfg = config.bcl.role.nas.nfs;
        nfsRoot = "/export"; # the pseudo root of NFSv4 (an empty folder of the root filesystem)
        mediaExport = "${nfsRoot}${cfg.path}/media";
        credentials = "/run/credentials/tlshd.service";
        tlshdConf = pkgs.writeText "tlshd.conf" (lib.generators.toINI { } {
          "authenticate.server" = {
            "x509.truststore" = "${credentials}/ca.crt";
            "x509.certificate" = "${credentials}/tls.crt";
            "x509.private_key" = "${credentials}/tls.key";
          };
        });
      in {
        assertions = [ {
          assertion = cfg.allowedClients != [ ];
          message = "bcl.role.nas.nfs.allowedClients is empty: nothing could mount the export";
        } ];

        users.groups.media.gid = cfg.uid;
        users.users.media = {
          isSystemUser = true;
          uid = cfg.uid;
          group = "media";
        };

        # NFSv4.2 only: one port (2049), no NFSv3 (rpcbind, statd and lockd are not used)
        # The namespace of the clients is `nfsRoot` (the pseudo root, `fsid=0`), where `mediaDir` is bind mounted at `<path>/media`: the
        # clients mount `<path>/media` whatever the folder of the server is (a mount of the clients made before keeps working when it moves).
        # `mediaExport` is a real filesystem: its handles are the inode of the disk, valid after a restart of the server.
        services.nfs.server = {
          enable = true;
          exports = lib.concatMapStringsSep "\n" (client: lib.concatStringsSep "\n" [
            "${nfsRoot} ${client}(ro,sync,no_subtree_check,fsid=0,all_squash,anonuid=${toString cfg.uid},anongid=${toString cfg.uid},sec=sys,xprtsec=mtls)"
            "${mediaExport} ${client}(rw,sync,no_subtree_check,fsid=${cfg.fsid},all_squash,anonuid=${toString cfg.uid},anongid=${toString cfg.uid},sec=sys,xprtsec=mtls)"
          ]) cfg.allowedClients;
        };
        services.nfs.settings.nfsd = {
          vers2 = "n";
          vers3 = "n";
          vers4 = "y";
          "vers4.0" = "n";
          "vers4.1" = "n";
          "vers4.2" = "y";
          udp = "n";
          tcp = "y";
        };

        # The port of NFS, only for the clients of the exports (the module of NFS does not open it)
        networking.firewall.extraCommands = lib.concatMapStringsSep "\n" (client:
          "iptables -A nixos-fw -s ${client} -p tcp --dport 2049 -j nixos-fw-accept"
        ) cfg.allowedClients;

        # The handshake of the TLS connections of the kernel (nfsd), with the certificate of the server, and the one of the client required.
        # The keys are given by the service manager as credentials (the service is a dynamic user).
        systemd.services.tlshd = {
          description = "Handshake service for the kernel TLS consumers (nfsd)";
          documentation = [ "man:tlshd(8)" ];
          before = [ "nfs-server.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.ktls-utils}/bin/tlshd --config ${tlshdConf}";
            Restart = "on-failure";
            DynamicUser = true;
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            LoadCredential = [
              "ca.crt:${config.sops.secrets.nfs_ca_crt.path}"
              "tls.crt:${config.sops.secrets.nfs_tls_crt.path}"
              "tls.key:${config.sops.secrets.nfs_tls_key.path}"
            ];
          };
        };
        systemd.services.nfs-server.after = [ "tlshd.service" "nas-nfs-folders.service" ];
        systemd.services.nfs-server.requires = [ "tlshd.service" ];
        systemd.services.nfs-server.wants = [ "nas-nfs-folders.service" ];

        sops.secrets.nfs_ca_crt.sopsFile = config.bcl.role.secretFile;
        sops.secrets.nfs_tls_crt.sopsFile = config.bcl.role.secretFile;
        sops.secrets.nfs_tls_key.sopsFile = config.bcl.role.secretFile;

        # The export is a mount: nfsd must not start before it, or the clients get the folder under the mount (empty) and their handles are
        # stale once the mount appears (seen when the VM restarted: the disks are slow to come up). A failed mount keeps the export down.
        systemd.services.nfs-server.unitConfig.RequiresMountsFor = mediaExport;

        # The folders of the export (the pseudo root and the parents of the mount point) are on the root filesystem, empty
        systemd.tmpfiles.rules = [
          "d ${nfsRoot} 0755 root root -"
          "d ${nfsRoot}${cfg.path} 0755 root root -"
        ];

        fileSystems.${mediaExport} = {
          device = cfg.mediaDir;
          fsType = "none";
          options = [ "bind" ];
          depends = [ cfg.mediaDir ]; # the disk of the folder
        };

        # The folders are created in `mediaDir`, after its disk is mounted (systemd-tmpfiles-setup runs at the start of the boot, before it, and
        # the folders would then stay hidden under the mount)
        systemd.services.nas-nfs-folders = {
          description = "Folders of the NFS export";
          wantedBy = [ "multi-user.target" ];
          # also before the bind mount of the folder, which needs it
          requiredBy = [ "${utils.escapeSystemdPath mediaExport}.mount" ];
          before = [ "nfs-server.service" "${utils.escapeSystemdPath mediaExport}.mount" ];
          unitConfig.RequiresMountsFor = cfg.mediaDir;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = pkgs.writeShellScript "nas-nfs-folders" ''
              ${pkgs.coreutils}/bin/install -d -m 0775 -o media -g media \
                ${cfg.mediaDir} \
                ${cfg.mediaDir}/downloads \
                ${cfg.mediaDir}/library \
                ${cfg.mediaDir}/library/movies \
                ${cfg.mediaDir}/library/tv
            '';
          };
        };
      }
    ))
  ];
}
