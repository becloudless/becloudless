{config, lib, ...}:
let
  cfg = config.bcl.global;
in {
  options.bcl.global = {
    enable = lib.mkEnableOption "Enable the default settings?";
    timeZone = lib.mkOption { type = lib.types.str; default = "Europe/Paris"; };
    locale = lib.mkOption { type = lib.types.str; default = "en_US.UTF-8"; };
    name = lib.mkOption { type = lib.types.str; description = "Name of the whole infrastructure, a-zA-Z-. usually the domain without the TLD"; };
    domain = lib.mkOption { type = lib.types.str; description = "Domain name of the infrastructure"; };
    secretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "SOPS file containing secrets";
    };
    git = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule ({ ... }: {
        options = {
          publicKey = lib.mkOption { type = lib.types.str; description = "Git repo public key"; };
          repository = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = "git@forgejo.${cfg.domain}:${cfg.name}/infra.git";
            description = ''
              Upstream infra git repository, the repository `infra` of the organization `bcl.global.name` on the forgejo
              of the domain by default (e.g. "git@forgejo.example.com:example/infra.git"), the one the machines upgrade from.
              Used as the default for bcl.system.repository, written to
              /etc/bcl/config.yaml so the bcl CLI (e.g. "bcl nixos upgrade") knows
              where to pull the infra flake from without it being passed on the
              command line.
            '';
          };
        };
      }));
      default = null;
      description = "Global git setup.";
    };
    adminsSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Secret for admin passwords.";
    };
    admins = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options = {
          sshPublicKey = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "SSH public key for admin user ${name}.";
          };
          extraGroups = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ "wheel" "libvirtd" ];
            description = "Additional groups for admin user ${name}.";
          };
        };
      }));
      default = null;
      description = "Definition of admin users.";
    };
    syncthing = lib.mkOption {
      type = lib.types.submodule ({ ... }: {
        options.relayId = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Syncthing relay server device ID used in listenAddresses.";
        };
      });
      default = {};
      description = "Global Syncthing configuration.";
    };
    networking = lib.mkOption {
      type = lib.types.submodule ({ ... }: {
        options.wireless = lib.mkOption {
          type = lib.types.attrsOf (lib.types.submodule ({ ... }: {
            options = {
#              password = lib.mkOption {
#                type = lib.types.nullOr lib.types.str;
#                default = null;
#                description = "WiFi password (if needed).";
#              };
#              hidden = lib.mkOption {
#                type = lib.types.bool;
#                default = false;
#                description = "Whether the network is hidden.";
#              };
            };
          }));
          default = {};
          description = "WiFi networks keyed by SSID (merged with those found in secretFile).";
        };
      });
      default = {};
      description = "Networking-related global configuration.";
    };

  };

  ###################

  config = lib.mkIf cfg.enable (
    let
      setAdminPasswordFlag = (config.bcl.role or { setAdminPassword = false; }).setAdminPassword;
    in {
      time.timeZone = lib.mkDefault cfg.timeZone;
      i18n.defaultLocale = lib.mkDefault cfg.locale;
      users.users = lib.optionalAttrs (cfg.admins != null) (lib.mapAttrs (name: userCfg: (
        let pk = userCfg.sshPublicKey; in {
          isNormalUser = true;
          group = "users";
          extraGroups = userCfg.extraGroups;
          openssh.authorizedKeys.keys = lib.mkIf (pk != null) [ pk ];
        } // lib.optionalAttrs (setAdminPasswordFlag && cfg.adminsSecretFile != null) {
          hashedPasswordFile = config.sops.secrets."users.${name}.hashedPassword".path;
        }
      )) cfg.admins);

      sops.secrets = lib.optionalAttrs (setAdminPasswordFlag && cfg.adminsSecretFile != null && cfg.admins != null) (
        lib.mapAttrs' (name: _: {
          name = "users.${name}.hashedPassword";
          value = {
            neededForUsers = true;
            sopsFile = cfg.adminsSecretFile;
          };
        }) cfg.admins
      );
    }
  );
}
