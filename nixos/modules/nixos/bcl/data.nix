{ config, lib, ... }:
let
  cfg = config.bcl.data;

  enabledCfg = lib.filterAttrs (_: dataCfg: dataCfg.enable) cfg;

  # Every bcl.disks mount point, used as the default source folders for the
  # global data mount below.
  diskPaths = lib.mapAttrsToList (_: diskCfg: diskCfg.path) config.bcl.disks;

  singleSource = dataCfg:
    dataCfg.sourceFoldersPattern == null && builtins.length dataCfg.sourceFolders == 1;

  # bcl.disks mount points that could be matched by the given glob pattern,
  # i.e. whose path starts with the pattern's literal (non-glob) prefix.
  # E.g. for "/disks/*/Audio", the literal prefix is "/disks/", so any disk
  # mounted under /disks is a candidate. For "/disks/year*", the literal
  # prefix is "/disks/year", so only disks like /disks/year29 match - NOT
  # /disks/week1 (must be a literal string prefix, not just same parent dir,
  # otherwise e.g. "/disks/week*" and "/disks/year*" would both match every
  # disk under /disks).
  diskPathsForPattern = pattern:
    let
      prefixPath = builtins.head (lib.splitString "*" pattern);
    in
    lib.pipe config.bcl.disks [
      (lib.filterAttrs (_: diskCfg: lib.hasPrefix prefixPath diskCfg.path))
      (lib.mapAttrsToList (_: diskCfg: diskCfg.path))
    ];

  branchMode = dataCfg: if dataCfg.mode == "rw" then "RW" else "RO";

  # mergerfs branch spec: each path (or glob pattern) suffixed with its mode,
  # joined with ':'. mergerfs expands glob patterns itself at mount time.
  branches = dataCfg:
    lib.concatStringsSep ":" (
      (map (p: "${p}=${branchMode dataCfg}") dataCfg.sourceFolders)
      ++ lib.optional (dataCfg.sourceFoldersPattern != null) "${dataCfg.sourceFoldersPattern}=${branchMode dataCfg}"
    );

  # Paths this data mount must wait for. `depends` becomes
  # x-systemd.requires-mounts-for on the fileSystems entry, which systemd
  # translates to RequiresMountsFor= (i.e. both Requires= and After= on the
  # underlying disk's mount unit). This means a disk that fails to mount will
  # also make this data mount fail to start, rather than silently coming up
  # incomplete. Explicit sourceFolders resolve to their own disk path; a glob
  # pattern depends on every disk whose mount point could match it.
  dependsFor = dataCfg:
    lib.unique (dataCfg.sourceFolders ++ lib.optionals (dataCfg.sourceFoldersPattern != null) (diskPathsForPattern dataCfg.sourceFoldersPattern));

  fileSystemsEntries = lib.mapAttrs' (name: dataCfg: {
    name  = dataCfg.path;
    value = if singleSource dataCfg then {
      device  = builtins.head dataCfg.sourceFolders;
      fsType  = "none";
      options = [ "bind" dataCfg.mode "defaults" "nofail" ];
      depends = dependsFor dataCfg;
    } else {
      device  = branches dataCfg;
      fsType  = "fuse.mergerfs";
      options = [
        dataCfg.mode
        "defaults"
        "allow_other"
        "use_ino"
        "cache.files=partial"
        "dropcacheonclose=true"
        # most shared path, most free space
        # try to keep files to the same disk. Filling biggest disks space first
        "category.create=mspmfs"
        # most free space
        # move current write file that cannot fit to next biggest space disk
        "moveonenospc=mfs"
        "minfreespace=4G"
      ] ++ lib.optionals dataCfg.nfsExport [
        # see "NFS exporting mergerfs" of the mergerfs documentation (remote filesystems)
        "never-forget-nodes=true"
        "inodecalc=path-hash"
      ] ++ [
        # Wait up to 120s for every branch (incl. any sourceFoldersPattern glob
        # that matched zero disks, in which case mergerfs falls back to
        # treating the literal glob string as a single never-appearing
        # "phantom" branch) to actually become a real mountpoint, then fail
        # the mergerfs process instead of silently mounting an empty merged
        # view. NOTE: branches-mount-timeout-fail is a no-op unless
        # branches-mount-timeout is also set >0 - mergerfs only runs this
        # check at all when the timeout is nonzero.
        "branches-mount-timeout=120"
        "branches-mount-timeout-fail=true"
        "nofail" # not understood by mount command, but required by systemd to not fail the boot if a disk is missing. use systemd to manually mount.
      ];
      depends = dependsFor dataCfg;
    };
  }) enabledCfg;

in {
  options.bcl.data = lib.mkOption {
    default     = {};
    description = "Named mergerfs data mount configurations.";
    example     = {
      Videos = {
        sourceFolders = [ "/disks/hdd1/Videos" "/disks/hdd2/Videos" ];
      };
    };
    type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
      options = {
        enable = lib.mkOption {
          type        = lib.types.bool;
          default     = true;
          description = "Whether to create this data mount. Set to false to disable (e.g. to turn off the default global mount).";
        };
        path = lib.mkOption {
          type        = lib.types.str;
          description = "Mount point for the merged view.";
        };
        sourceFolders = lib.mkOption {
          type        = lib.types.either lib.types.str (lib.types.listOf lib.types.str);
          default     = [];
          apply       = s: if builtins.isString s then [ s ] else s;
          description = "Source folder(s) to merge. A single string is accepted for the single-source case.";
        };
        sourceFoldersPattern = lib.mkOption {
          type        = lib.types.nullOr lib.types.str;
          default     = null;
          description = "Shell glob pattern expanded by mergerfs itself at mount time to discover source folders (e.g. \"/disks/*/Videos\"). Always uses mergerfs.";
        };
        mode = lib.mkOption {
          type        = lib.types.enum [ "rw" "ro" ];
          default     = "ro";
          description = "Mount mode: rw (read-write) or ro (read-only).";
        };
        nfsExport = lib.mkOption {
          type        = lib.types.bool;
          default     = false;
          description = "Whether the pool is exported by NFS: mergerfs then keeps its nodes (nfsd holds file handles) and computes the inodes from the path, so that the handles stay valid.";
        };
      };
    }));
  };

  config = lib.mkMerge [
    {
      # Global mergerfs mount at /data aggregating every bcl.disks mount, so
      # all disk content is browsable from one place by default. Only
      # enabled when at least one bcl.disks entry exists. Can be
      # overridden/disabled per field by setting bcl.data.global explicitly.
      bcl.data.global = {
        enable        = lib.mkDefault (config.bcl.disks != {});
        path          = lib.mkDefault "/data";
        sourceFolders = lib.mkDefault diskPaths;
        mode          = lib.mkDefault "rw";
      };
    }
    (lib.mkIf (enabledCfg != {}) {
      assertions = lib.mapAttrsToList (name: dataCfg: {
        assertion =
          dataCfg.sourceFolders != []
          || (dataCfg.sourceFoldersPattern != null && diskPathsForPattern dataCfg.sourceFoldersPattern != []);
        message =
          if dataCfg.sourceFolders == [] && dataCfg.sourceFoldersPattern == null then
            "bcl.data.${name}: at least one of sourceFolders or sourceFoldersPattern must be set."
          else
            "bcl.data.${name}: sourceFoldersPattern \"${toString dataCfg.sourceFoldersPattern}\""
            + " matches no bcl.disks path - this would silently create an empty mount at"
            + " ${dataCfg.path}. Add a matching disk, fix the pattern, or set enable = false.";
      }) enabledCfg;
      fileSystems = fileSystemsEntries;
    })
  ];
}
