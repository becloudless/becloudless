{ config, lib, ... }:

let
  cfg = config.bcl.role.gc;

  # 05:00 to 05:59, a minute fixed for a host (hash of the hostname): after the reboot window of kured (03:00 to 04:00, kube/charts/app-kured),
  # whose drains move the volumes, and not on every node of a cluster at once, as the VMs of a host share its disk.
  hostHash = lib.fromHexString (builtins.substring 0 8 (builtins.hashString "sha256" config.networking.hostName));
in
{
  options.bcl.role.gc.keepDays = lib.mkOption {
    type = lib.types.ints.positive;
    default = 30;
    description = "Number of days the old system generations (and what they reference) are kept by the nightly garbage collection of the nix store.";
  };

  config = lib.mkIf (config.bcl.role.name != "") {
    nix.gc.automatic = true;
    nix.gc.dates = "05:${lib.fixedWidthNumber 2 (lib.mod hostHash 60)}";
    nix.gc.options = "--delete-older-than ${toString cfg.keepDays}d";
  };
}
