{ inputs, config, lib, pkgs, ... }:
{
  options.bcl.role.nas.nfs = {
    enable = lib.mkEnableOption ''
      the NFS export of `path`, NFSv4.2 only, over TLS with the certificate of the client required (RFC 9289, `xprtsec=mtls`: the kernel asks
      `tlshd` for the handshake). The clients are authenticated by their certificate (signed by the CA of `ca_crt`), not by their address: `allowedClients`
      is only a second barrier. Every request is mapped (`all_squash`) to the user `media`: a client can not be root of the export nor claim another
      identity. The secrets of the group file (`bcl.role.secretFile`) are `nfs_ca_crt`, `nfs_tls_crt` and `nfs_tls_key` (the certificate of the
      server, its name is the one the clients mount)
    '';
    root = lib.mkOption {
      type = lib.types.str;
      default = "/srv/nfs";
      description = ''
        The root of the NFSv4 pseudo-filesystem (`fsid=0`, read-only, empty). Every export is a bind mount of its `path` at `<root>/<name>`, and a
        client mounts `/<name>`: the real paths of the server (the pool, the disks) are never seen nor needed by the clients.
      '';
    };
    exports = lib.mkOption {
      default = { };
      description = ''
        The exported folders, by name (the clients mount `/<name>`). Each one is its own export (and its own `fsid`): a client mounts one of them,
        never the pool above it, and sees nothing of the others. A move between two exports is not a rename (another mount: `EXDEV`), the tool copies, and NFS 4.2 does the copy
        on the server (`copy_file_range`): nothing goes through the network, the data is read and written by the server only. Only a move in
        one export is instant.
      '';
      example = {
        downloads = { path = "/data/Caches/downloads"; fsid = "0b1d7c4e-1111-4a2b-9c3d-aaaaaaaa0001"; };
      };
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          path = lib.mkOption {
            type = lib.types.str;
            description = "The real folder exported (bound at `<root>/<name>`, the clients never see this path). It can be a folder of a mergerfs pool or of a disk: only this folder is exported, not the pool.";
          };
          fsid = lib.mkOption {
            type = lib.types.str;
            description = ''
              The `fsid` of the export (the folder is on a FUSE filesystem, mergerfs, that nfsd can not identify itself). It must not change: it is part
              of the handles of the clients. Any value but 0 (the root of NFSv4), different for each export.
            '';
          };
          folders = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              The folders made (owned by the user `media`, with their parents) before the export starts: `path` itself and what the clients expect
              in it. A path of a disk (`/disks/ssd1/...`) makes the folder on this disk only: a folder made through the pool is on the disk the
              create policy of mergerfs picks (the one with the most free space where the parent exists), and the files are made where their folder is.
            '';
          };
        };
      });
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
      options.readOnlyFolder = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/data/Media";
        description = ''
          A folder of the server that the user can only read: it is bind mounted read only on /nix/data/<name>/data (instead of a
          writable folder of the user), and its SFTP server refuses the writes. The user is not its owner: the files must be
          readable by others.
        '';
      };
    });
  };

  config = lib.mkMerge [
    { bcl.role.knownRoles = [ "nas" ]; }
    (lib.mkIf (config.bcl.role.name == "nas") (
      let
        sftpUsers = config.bcl.role.nas.sftpUsers;
        readOnlyUsers = lib.filterAttrs (_: u: u.readOnlyFolder != null) sftpUsers;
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

      # the first value of a setting wins: the `Match User` of the read only users before the one of their group
      services.openssh.extraConfig = lib.mkIf (sftpUsers != { }) ''
        ${lib.concatMapStrings (name: ''
          Match User ${name}
            ForceCommand internal-sftp -R -d /data
        '') (lib.attrNames readOnlyUsers)}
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
        ++ lib.concatLists (lib.mapAttrsToList (name: u: [
          "d /nix/data/${name} 0755 root root -"
          # not on a read only folder: it is a mount of an other folder, its owner and mode must not change
        ] ++ lib.optional (u.readOnlyFolder == null) "d /nix/data/${name}/data 0700 ${name} ${name} -") sftpUsers)
      );

      fileSystems = lib.mapAttrs' (name: u: lib.nameValuePair "/nix/data/${name}/data" {
        device = u.readOnlyFolder;
        fsType = "none";
        options = [ "bind" "ro" "nofail" ];
        depends = [ u.readOnlyFolder ];
      }) readOnlyUsers;

    }))

    (lib.mkIf (config.bcl.role.name == "nas" && config.bcl.role.nas.nfs.enable) (
      let
        cfg = config.bcl.role.nas.nfs;
        credentials = "/run/credentials/tlshd.service";
        tlshdConf = pkgs.writeText "tlshd.conf" (lib.generators.toINI { } {
          "authenticate.server" = {
            "x509.truststore" = "${credentials}/ca.crt";
            "x509.certificate" = "${credentials}/tls.crt";
            "x509.private_key" = "${credentials}/tls.key";
          };
        });
        # the folder of an export in the pseudo-filesystem (what the clients mount, as `/<name>`)
        bindPath = name: "${cfg.root}/${name}";
        exportPaths = lib.mapAttrsToList (_: e: e.path) cfg.exports;
        bindPaths = lib.mapAttrsToList (name: _: bindPath name) cfg.exports;
        exportFsids = lib.mapAttrsToList (_: e: e.fsid) cfg.exports;
      in {
        assertions = [
          {
            assertion = cfg.allowedClients != [ ];
            message = "bcl.role.nas.nfs.allowedClients is empty: nothing could mount the export";
          }
          {
            assertion = cfg.exports != { };
            message = "bcl.role.nas.nfs.exports is empty: nothing would be exported";
          }
          {
            assertion = lib.length (lib.unique exportFsids) == lib.length exportFsids;
            message = "bcl.role.nas.nfs.exports: two exports have the same fsid";
          }
        ];

        users.groups.media.gid = cfg.uid;
        users.users.media = {
          isSystemUser = true;
          uid = cfg.uid;
          group = "media";
        };

        # NFSv4.2 only: one port (2049), no NFSv3 (rpcbind, statd and lockd are not used)
        # `fsid`: required by nfsd for a FUSE filesystem (mergerfs): without it `exportfs` refuses the export ("requires fsid= for NFS export"),
        # which was hidden while the export was the empty folder under the mount. Any value but 0 (the root of NFSv4), fixed: it is the
        # identity of the export in the handles of the clients.
        #
        # The root of the pseudo-filesystem (`fsid=0`) is an empty folder, and every export is a bind mount under it: a client mounts `/<name>`, not
        # the path of the folder on the server (NFSv4 shows the paths of the exports from the root of the server when there is no `fsid=0`).
        services.nfs.server = {
          enable = true;
          exports = lib.concatStringsSep "\n" (
            [ ("${cfg.root} " + lib.concatMapStringsSep " " (client:
              "${client}(ro,sync,no_subtree_check,fsid=0,all_squash,anonuid=${toString cfg.uid},anongid=${toString cfg.uid},sec=sys,xprtsec=mtls)"
            ) cfg.allowedClients) ]
            ++ lib.mapAttrsToList (name: e:
              "${bindPath name} " + lib.concatMapStringsSep " " (client:
                "${client}(rw,sync,no_subtree_check,fsid=${e.fsid},all_squash,anonuid=${toString cfg.uid},anongid=${toString cfg.uid},sec=sys,xprtsec=mtls)"
              ) cfg.allowedClients
            ) cfg.exports
          );
        };

        systemd.tmpfiles.rules = [ "d ${cfg.root} 0555 root root -" ];

        # The bind mounts of the exports (the folder must exist: made by `nas-nfs-folders` first, after the mounts of the pool and the disks,
        # that systemd orders itself from the source of the bind)
        systemd.mounts = lib.mapAttrsToList (name: e: {
          what = e.path;
          where = bindPath name;
          type = "none";
          options = "bind";
          requires = [ "nas-nfs-folders.service" ];
          after = [ "nas-nfs-folders.service" ];
          before = [ "nfs-server.service" ];
        }) cfg.exports;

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

        # The export is a mount (mergerfs of the disks): nfsd must not start before it, or it exports the empty folder under the mount and
        # every handle of the clients is stale ("Stale file handle") once the mount appears (seen when the VM restarted: the disks are slow
        # to come up). A failed mount keeps the export down.
        systemd.services.nfs-server.unitConfig.RequiresMountsFor = bindPaths;

        # The folders are created after the mount: systemd-tmpfiles-setup runs at the start of the boot, before it, and the folders then
        # stay hidden under the mount (the clients found no folder). The folders of a disk (`/disks/...`) are made on this disk only.
        systemd.services.nas-nfs-folders = {
          description = "Folders of the NFS exports";
          wantedBy = [ "multi-user.target" ];
          before = [ "nfs-server.service" ];
          # No default dependencies (after basic.target): the bind mounts, before local-fs.target, require this unit: it would be a cycle
          # (systemd then deletes jobs at boot: no tmpfiles, sshd down)
          unitConfig = {
            DefaultDependencies = false;
            RequiresMountsFor = exportPaths ++ lib.concatMap (e: e.folders) (lib.attrValues cfg.exports);
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # not systemd-tmpfiles: it refuses the transition from the root of the pool (owned by another user) to a folder of `media`
            ExecStart = pkgs.writeShellScript "nas-nfs-folders" (lib.concatMapStringsSep "\n" (folder:
              "${pkgs.coreutils}/bin/install -d -m 0775 -o media -g media ${lib.escapeShellArg folder}"
            ) (lib.concatMap (e: e.folders) (lib.attrValues cfg.exports)));
          };
        };
      }
    ))
  ];
}
