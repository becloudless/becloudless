{ config, lib, ... }:
let
  cfg = config.bcl.fingerprint;
in
{
  options.bcl.fingerprint.enable = lib.mkEnableOption "fingerprint authentication (fprintd), no-op on hardware without a supported reader";

  config = lib.mkIf cfg.enable {
    services.fprintd.enable = true;

    # enrolled fingerprints
    environment.persistence."/nix" = {
      directories = [
        "/var/lib/fprint"
      ];
    };
  };
}
