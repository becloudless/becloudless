{ config, lib, pkgs, inputs, ... }:

let
  nixosConfig = config;
  stUsers = lib.filterAttrs (_: u: u.enable) config.bcl.users.syncthing;
  # the ssh host key is shared by the machines of a group: the hostname makes the identity unique per machine
  certGenerator = pkgs.writers.writePython3 "bcl-syncthing-cert" {
    libraries = [ pkgs.python3Packages.cryptography ];
  } (builtins.readFile ./syncthing-cert.py);
in
{
  options.bcl.users.syncthing = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      options = {
        enable = lib.mkEnableOption "Enable syncthing for this user";
        remote = lib.mkOption {
          type = lib.types.submodule {
            options = {
              id = lib.mkOption { type = lib.types.str; default = ""; };
            };
          };
          default = {};
        };
        homeFolderId = lib.mkOption {
          type = lib.types.str;
          default = "";
        };
        folders = lib.mkOption {
          type = lib.types.attrsOf (lib.types.submodule {
            options = {
              id = lib.mkOption { type = lib.types.str; };
              key = lib.mkOption { type = lib.types.str; };
              endpoint = lib.mkOption { type = lib.types.str; };
            };
          });
          default = {};
        };
      };
    });
    default = {};
    description = "Syncthing per-user configuration, keyed by username.";
  };

  config = {
    # the syncthing identity is derived from the ssh host key, the hostname and the user: the device ID is stable across
    # reinstalls, without a cert to store in the secrets of each machine
    systemd.services = lib.mapAttrs' (name: ucfg: lib.nameValuePair "bcl-syncthing-cert-${name}" {
      description = "Derive the syncthing cert of ${name} from the ssh host key";
      wantedBy = [ "multi-user.target" ];
      before = [ "home-manager-${name}.service" "systemd-user-sessions.service" ];
      unitConfig.ConditionPathExists = "/nix/etc/ssh/ssh_host_ed25519_key";
      serviceConfig.Type = "oneshot";
      serviceConfig.RemainAfterExit = true;
      script = ''
        umask 077
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        ${certGenerator} /nix/etc/ssh/ssh_host_ed25519_key ${lib.escapeShellArg "${nixosConfig.networking.hostName}:${name}"} "$tmp"
        dir=/nix/home/${name}/.local/state/syncthing
        install -d -o ${name} -g ${nixosConfig.users.users.${name}.group} -m 0700 "$dir"
        install -o ${name} -g ${nixosConfig.users.users.${name}.group} -m 0644 "$tmp/cert.pem" "$dir/cert.pem"
        install -o ${name} -g ${nixosConfig.users.users.${name}.group} -m 0600 "$tmp/key.pem" "$dir/key.pem"
      '';
    }) stUsers;

    home-manager.users = lib.mapAttrs (name: ucfg: { lib, ... }: {
      services.syncthing = {
        enable = true;
        settings = {
          options = {
            localAnnounceEnabled = false;
            # globalAnnounceEnabled = false; TODO discovery looks required for relay to work
            relaysEnabled = true;
            urAccepted = -1;
            listenAddresses = [ "relay://syncthing.${nixosConfig.bcl.global.domain}:22067/?id=${nixosConfig.bcl.global.syncthing.relayId}" ];
          };
          devices."${name}.syncthing.${nixosConfig.bcl.global.domain}" = {
            id = ucfg.remote.id;
            # The instance of the cluster listens on the relay only, and it cannot announce an address that is reachable from outside
            # (the global discovery servers are not reachable from the cluster, and the listener address is the internal one of the
            # relay service): the relay is the static address of the device, no discovery is needed.
            addresses = [ "relay://syncthing.${nixosConfig.bcl.global.domain}:22067/?id=${nixosConfig.bcl.global.syncthing.relayId}" ];
            autoAcceptFolders = false;
          };
          folders =
            (lib.mapAttrs' (k: v: lib.nameValuePair k {
              id = v.id;
              path = "/nix/syncthing/home/${name}/${k}";
              devices = [ "${name}.syncthing.${nixosConfig.bcl.global.domain}" ];
            }) ucfg.folders)
            // lib.optionalAttrs (ucfg.homeFolderId != "") {
              "Home" = {
                id = ucfg.homeFolderId;
                path = "/nix/syncthing/homes/home/${name}";
                devices = [ "${name}.syncthing.${nixosConfig.bcl.global.domain}" ];
                fsWatcherEnabled = false;
                rescanIntervalS = 3600;
              };
            };
        };
      };
    }) stUsers;

    # TODO this is gnome specific
    system.activationScripts = lib.mkMerge (lib.mapAttrsToList (name: ucfg: {
      "accountsservice-icon-${name}" = {
        text = ''
          mkdir -p /var/lib/AccountsService/{icons,users}
          echo -e "[User]\nSession=gnome\nIcon=/var/lib/AccountsService/icons/${name}\n" > /var/lib/AccountsService/users/${name}
          cp /nix/home/${name}/.face /var/lib/AccountsService/icons/${name} || true
        '';
      };
    }) stUsers);

    environment.persistence = lib.mkMerge (lib.mapAttrsToList (name: ucfg:
      {
        "/nix" = {
          hideMounts = true;
          users."${name}".directories = [ ".local/state/syncthing" ]; # systemd user unit state
        };
        "/nix/syncthing" = {
          hideMounts = true;
          users."${name}".directories = lib.attrNames ucfg.folders;
        };
      } // lib.optionalAttrs (ucfg.homeFolderId != "") {
        "/nix/syncthing/homes" = {
          hideMounts = true;
          users."${name}" = {
            directories = [
              # ".viminfo"
              ".tmux"
              # ".lesshst" # less replace the file
              ".docker"
              ".vscode-oss"
              #".config/chromium"
              ".config/Signal"
              ".local/bin"
              ".local/share/applications"
              ".local/share/desktop-directories"
              ".local/share/zoxide"
              ".config/menus"
              ".local/share/icons"
              ".config/gcloud"
              ".config/gh"
              ".config/sops" # TODO replace by static
              ".config/VSCodium"
              ".config/keepassxc"
              ".wine"
              ".local/share/JetBrains/"
              ".config/JetBrains"
              ".java/.userPrefs/jetbrains"
              ".mozilla"
            ];
            files = [
              ".z"
              ".local/share/gnome-shell/application_state"
            ];
          };
        };
      }
    ) stUsers);
  };
}
