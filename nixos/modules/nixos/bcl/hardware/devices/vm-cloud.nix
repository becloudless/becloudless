{ config, lib, ... }:

{
  config = lib.mkMerge [
    { bcl.hardware.knownDevices = [ "vm-cloud" "vm-cloud-efi" ]; }
    (lib.mkIf (builtins.elem config.bcl.hardware.device [ "vm-cloud" "vm-cloud-efi" ]) {

      hardware.enableRedistributableFirmware = false; # VM do not need firmware

      # the virtio drivers (net, pci, blk, scsi) of the initrd: without them the initrd has neither the network (SSH to
      # unlock the disk) nor the disk
      bcl.hardware.commons = [ "qemu-guest" ];

      # the provider firmware: legacy BIOS (vm-cloud), or UEFI (vm-cloud-efi)
      bcl.boot.loader = if config.bcl.hardware.device == "vm-cloud-efi" then "efi" else "bios";

      boot.initrd.availableKernelModules = [ "ata_piix" "uhci_hcd" ];
      boot.initrd.kernelModules = [ "virtio" ];

      bcl.system.devices = lib.mkDefault [ "/dev/sda" ];
    })
  ];
}
