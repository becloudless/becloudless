{ config, lib, pkgs, utils, ... }:
let
  cfg = config.bcl.vm;
  # What the domains attach as the install CDROM, a symlink to `defaultIso`: a new ISO does not change the domains, which would pin
  # a 1.7G copy of every ISO in the store each.
  defaultIsoLink = "/var/lib/libvirt/bcl-install.iso";
  # VMs whose running definition is kept in sync with the declared one, see `restartOnChange`.
  restartVms = lib.filterAttrs (_: vm: vm.restartOnChange && vm.active) cfg.vms;
  # .device units of the block devices passed through to the VMs.
  blockDeviceUnits = lib.unique (lib.concatMap
    (vm: map (d: "${utils.escapeSystemdPath (toString d.path)}.device") vm.blockDevices)
    (lib.attrValues cfg.vms));
  # Instantiated with the host's own native `pkgs`, not NixVirt's own
  # hardcoded x86_64-linux nixpkgs instance - see
  # ../../../packages/nixvirt/VENDORED.md for why this is vendored rather
  # than used as a flake input.
  nixvirt = { lib = import ../../../packages/nixvirt/lib.nix { packages = pkgs; }; };
  unitSuffixes = { K = "KiB"; M = "MiB"; G = "GiB"; T = "TiB"; };
  parseMemory = str:
    let
      m = builtins.match "([0-9]+)([KMGT])" str;
    in
    if m == null then
      throw "bcl.vm.vms.<name>.memory: \"${str}\" must match <number><K|M|G|T>, e.g. \"4096M\" or \"4G\""
    else {
      count = lib.toInt (builtins.elemAt m 0);
      unit = unitSuffixes.${builtins.elemAt m 1};
    };
  mkStableMac = seed:
    let
      hash = builtins.hashString "sha256" seed;
      octets = lib.genList (i: builtins.substring (i * 2) 2 hash) 3;
    in "52:54:00:" + lib.concatStringsSep ":" octets;
  # Deterministic UUID derived from a seed (host+VM name), so libvirt domain
  # UUIDs stay stable across rebuilds without needing to be manually
  # generated/tracked per VM (previously required `uuidgen` + copy-pasting,
  # which caused a real collision when a VM's config was copy-pasted to
  # create another one and the uuid line wasn't updated).
  mkStableUuid = seed:
    let
      hex = builtins.substring 0 32 (builtins.hashString "sha256" seed);
    in
    lib.concatStringsSep "-" [
      (builtins.substring 0 8 hex)
      (builtins.substring 8 4 hex)
      (builtins.substring 12 4 hex)
      (builtins.substring 16 4 hex)
      (builtins.substring 20 12 hex)
    ];
  # Parse a "domain:bus:slot.function" PCI address string (as printed by e.g.
  # `lspci -D`, hex digits) into its integer components, for use in a
  # <hostdev> device's <address> element.
  parsePciAddress = addr:
    let
      m = builtins.match "([0-9a-fA-F]{4}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\\.([0-9a-fA-F])" addr;
    in
    if m == null then
      throw "bcl.vm.vms.<name>.pciDevices: \"${addr}\" must match <domain>:<bus>:<slot>.<function> in hex, e.g. \"0000:00:02.0\""
    else {
      domain = lib.fromHexString (builtins.elemAt m 0);
      bus = lib.fromHexString (builtins.elemAt m 1);
      slot = lib.fromHexString (builtins.elemAt m 2);
      function = lib.fromHexString (builtins.elemAt m 3);
    };
in
{
  options.bcl.vm = {
    defaultIso = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Default ISO image to attach as an install CDROM for VMs that don't set their own installIso.";
    };
    hostMemoryReservePercent = lib.mkOption {
      type = lib.types.ints.between 1 50;
      default = 2;
      description = ''
        Share of the host's physical RAM kept for the host itself, in percent. The VMs' cgroup (machine.slice)
        is throttled and reclaimed above the remaining share (MemoryHigh), and the host's own services
        (system.slice) are protected from reclaim up to this share (MemoryLow), so that sshd, libvirtd and the
        journal stay responsive. It is only a backstop: the memory of a VM is fixed (`vms.<name>.memory`), and the
        VMs must leave the host what it needs by itself.
      '';
    };
    allowVmSwap = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Let the host swap out the memory of the VMs (machine.slice). It is off by default: the host does not know which pages of a
        guest are cold, so it stalls the guests on pages they believe are in RAM, and a page the guest then swaps itself is read back
        from the host swap first. With it off the guests manage their own memory pressure (they have their own swap), and the host
        services (system.slice) keep the swap for their spikes (ex: a nixos upgrade). The VMs' `memory` must then leave the host
        enough RAM: when it does not, the host kills a qemu process (OOM) instead of slowing down.
      '';
    };
    vms = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options = {
          uuid = lib.mkOption {
            type = lib.types.str;
            default = mkStableUuid "${config.networking.hostName}-${name}";
            defaultText = lib.literalExpression ''derived from the host name and VM name'';
            description = "Libvirt domain UUID. Defaults to a value deterministically derived from the host+VM name; only set explicitly if you need a specific value (e.g. to match a pre-existing domain).";
          };
          template = lib.mkOption {
            type = lib.types.enum [ "linux" "windows" ];
            default = "linux";
            description = "Which NixVirt domain template to use.";
          };
          memory = lib.mkOption {
            type = lib.types.str;
            default = "4G";
            description = ''
              Amount of RAM of the VM, as <number><K|M|G|T>, e.g. "4096M" or "4G". It is fixed: the memory is not
              ballooned, the host never takes it back from the guest.

              The host needs RAM for itself too, and the qemu process of a VM uses more than its guest RAM (about 1GiB
              more for a big VM with many vCPUs and disks, a few hundred MiB for a small one). The sum of the `memory` of
              the VMs, plus this overhead, plus ~2GiB for the host (the kernel and its services use ~1.2GiB) must fit
              in the host RAM, or the host swaps and the guests stall.
            '';
          };
          vcpu = lib.mkOption {
            type = lib.types.ints.positive;
            default = 2;
            description = "Number of virtual CPUs for the VM.";
          };
          diskSize = lib.mkOption {
            type = lib.types.str;
            description = "Size of the LVM thin volume backing this VM's root disk (e.g. \"20G\"). Created/grown automatically.";
          };
          blockDevices = lib.mkOption {
            type = lib.types.listOf (lib.types.submodule {
              options = {
                path = lib.mkOption {
                  type = lib.types.path;
                  description = "Path to the existing block device (e.g. \"/dev/disk/by-id/...\") on the host.";
                };
                serial = lib.mkOption {
                  type = lib.types.str;
                  description = ''
                    Serial identifier for this disk. Exposed inside the
                    guest as a stable device name at
                    "/dev/disk/by-id/virtio-<serial>", independent of the
                    "vdb"/"vdc"/etc. name (which only reflects PCI
                    enumeration order, not a persistent name).
                  '';
                };
              };
            });
            default = [ ];
            description = ''
              Existing block devices to attach directly as additional disks
              on this VM, alongside its LVM-thin-volume-backed root disk.
              Attached in order as vdb, vdc, etc.
            '';
          };
          pciDevices = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              Host PCI device addresses to pass through directly to this VM
              via VFIO (e.g. an iGPU for hardware video transcoding), each
              as a "domain:bus:slot.function" hex string like "0000:00:02.0"
              (as printed by `lspci -D`). The host must have IOMMU
              (VT-d/AMD-Vi) enabled and the devices must be otherwise
              unused/unbound on the host.
            '';
          };
          installIso = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = "ISO image to attach as an install CDROM, or null to fall back to bcl.vm.defaultIso.";
          };
          bridge = lib.mkOption {
            type = lib.types.str;
            default = "br0";
            description = ''
              Network bridge the VM's NIC attaches to, e.g. "br0".
            '';
          };
          active = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Whether the VM should be running.";
          };
          virtioVideo = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Whether to use VirtIO GL-accelerated video (SPICE listen type "none",
              file-descriptor passing only). Set to false (default) to use
              QXL video with SPICE listening on 127.0.0.1, which is required
              for remote console access via qemu+ssh (e.g. virt-manager).
            '';
          };
          restartOnChange = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Whether the VM is restarted when the definition of the running VM (memory, vcpu, devices, ... but not the
              install ISO) is not the declared one anymore. A definition only applies when qemu is started again, a
              reboot of the guest is not enough.

              The host tells the guest through the qemu guest agent (flag `/run/vm-restart-required`), and the guest decides
              when to reboot: a kube node (role `kube`) asks kured, which drains it, respects its window, takes its
              lock (one node at a time) and its alert filter; the other guests reboot in the window of
              `bcl.role.vmRestartRequired`. A reboot of the guest stops the VM (`on_reboot = destroy`), the host then starts
              it again with the declared definition.

              When false, the new definition applies when the VM is stopped and started by hand.

              A VM stopped while this is enabled is started again (it was running before): stop `bcl-vm-restart` first to
              keep it stopped. The very first restart after enabling it is manual (the running VM does not have
              `on_reboot = destroy` yet).

              The VMs are never saved when the host stops (`bcl.vm` sets libvirt-guests to shut them down): a restored VM keeps
              the definition it had, and the qemu binary it was saved with, which a new nixpkgs removes from the store.
            '';
          };
          # <driver name='qemu' type='raw' cache='none' io='native'/>
        };
      }));
      default = {};
      description = ''
        Declarative libvirt VMs (domains) managed via NixVirt.
        Any VM not listed here will be undefined/removed by NixVirt on activation.
      '';
    };
  };

  ####################

  config = lib.mkIf (cfg.vms != {}) {
    virtualisation.libvirt.enable = true; # also enables virtualisation.libvirtd
    virtualisation.libvirt.swtpm.enable = true; # emulated TPM, needed for windows template

    systemd.tmpfiles.rules = lib.optional (cfg.defaultIso != null) "L+ ${defaultIsoLink} - - - - ${cfg.defaultIso}";


    # Never save the VMs when the host stops (libvirt-guests defaults to `suspend`, a managed save restored at the boot): a restored
    # VM keeps the definition it was running with (a changed one would never apply on a host reboot), and the save records the qemu
    # binary it ran with, which a new nixpkgs removes from the store, so the restore (and nixvirt.service with it) fails with
    # "Cannot check QEMU binary /nix/store/...-qemu-.../bin/qemu-system-...". It is also what failed when the LVs were not active.
    # The guests get an ACPI shutdown (a kube node drains itself, see kubeDrain.nix) and are started again at the boot
    # (`onBoot = start`, and NixVirt). The timeout is per group of `parallelShutdown` guests.
    virtualisation.libvirtd.onShutdown = "shutdown";
    virtualisation.libvirtd.parallelShutdown = 10;
    # Without this, /etc/lvm/lvm.conf's thin_check_executable defaults to the
    # FHS path "/usr/sbin/thin_check", which doesn't exist on NixOS. This
    # makes `vgchange -aay` (run by the lvm2-activation-generator systemd
    # units at boot) fail on thin volumes, so VM root disks (thin LVs) are
    # left inactive after a reboot even though the thin pool itself is
    # activated (its device-mapper devices don't depend on thin_check).
    services.lvm.boot.thin.enable = true;

    # Even with the above, lvm-activate-data.service (generated by
    # lvm2-activation-generator, triggered via udev the instant the "data"
    # VG's LUKS device appears) can win a boot-order race against /nix itself
    # being mounted, when /nix is a SEPARATE LUKS-encrypted device from
    # "data" (as on srv3). thin_check_executable points into the /nix store,
    # so if lvm-activate-data.service runs before /nix is mounted, thin_check
    # is unreachable and activation fails with the exact same
    # "status=5/NOTINSTALLED" symptom as if thin.enable were never set -
    # leaving VM root disks (thin LVs) inactive after every reboot. Confirmed
    # on srv3 (2026-09-16): lvm-activate-data.service ran/failed 2s BEFORE
    # nix.mount became active. Force it to wait for /nix to be mounted
    # (merged into the systemd.services set built further below, since Nix
    # module config attrsets can't define the same top-level attribute twice).

    # Guest RAM is plain anonymous memory of the qemu processes, all running in machine.slice. Without limits, the
    # VMs and the host's own services compete on equal terms, so an over-committed host starves sshd/libvirtd/journald
    # and swaps everything randomly. Throttle the VMs above their share and protect the host's share instead.
    systemd.slices.machine.sliceConfig.MemoryHigh = "${toString (100 - cfg.hostMemoryReservePercent)}%";
    systemd.slices.system.sliceConfig.MemoryLow = "${toString cfg.hostMemoryReservePercent}%";
    systemd.slices.machine.sliceConfig.MemorySwapMax = lib.mkIf (!cfg.allowVmSwap) "0";

    # Let libvirtd's qemu process (group "kvm") open the LVM thin volumes used as VM root disks.
    services.udev.extraRules = ''
      SUBSYSTEM=="block", ENV{DM_VG_NAME}=="data", GROUP="kvm", MODE="0660"
    '';



    virtualisation.libvirt.connections."qemu:///system".domains =
      lib.mapAttrsToList (name: vm: {
        definition = nixvirt.lib.domain.writeXML (
          let
            base = nixvirt.lib.domain.templates.${vm.template} {
              inherit name;
              uuid = vm.uuid;
              memory = parseMemory vm.memory;
              vcpu = { count = vm.vcpu; };
              storage_vol = null; # root disk attached below as a raw LVM block device
              install_vol = if vm.installIso != null then vm.installIso else if cfg.defaultIso != null then defaultIsoLink else null;
              bridge_name = vm.bridge;
              net_iface_mac = mkStableMac "${config.networking.hostName}-${name}";
              # virtio-gpu (no 3D) with SPICE listening on 127.0.0.1. Not QXL: its DRM driver wedges after a few minutes
              # ("[TTM] Buffer eviction failed" every 15s, qxl_fence_wait never returns), then PID 1 blocks forever on the
              # fbcon console lock when the reboot stops getty@tty1 (kured reboot -> VM hangs, never comes back).
              virtio_video = null;
            };
          in
          base // {
            # One socket with all the vCPUs as cores, like the host. The template gives one socket per vCPU, which the guest
            # scheduler then treats as separate packages (no shared cache, worse load balancing).
            cpu = base.cpu // { topology = { sockets = 1; cores = vm.vcpu; threads = 1; }; };
            os = base.os // {
              boot = [ { dev = "hd"; } { dev = "cdrom"; } ];
            } // lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isAarch64 && vm.template == "linux") {
              # NixVirt's linux template sets no firmware, so x86_64 guests boot SeaBIOS. The guests are installed
              # with a GPT + ESP + systemd-boot layout (bcl.boot.loader = "efi", the default), which SeaBIOS
              # cannot boot (nothing in the MBR), and the installer cannot write the EFI boot entry from a BIOS
              # boot either. Use OVMF like the aarch64 guests do.
              loader = { readonly = true; type = "pflash"; path = pkgs.OVMF.fd.firmware; };
              nvram = {
                template = pkgs.OVMF.fd.variables;
                path = "/var/lib/libvirt/qemu/nvram/${name}_VARS.fd";
              };
            } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isAarch64 {
              # NixVirt's own templates (templates/domain/base.nix) hardcode
              # `os.type.arch = "x86_64"`, `machine = "q35"|"pc"`, and
              # `devices.emulator = ".../qemu-system-x86_64"` unconditionally,
              # regardless of the host's actual architecture. On an aarch64
              # host this means every VM defined via these templates is
              # ALWAYS an x86_64 guest requiring slow QEMU TCG software
              # emulation (no KVM acceleration possible cross-arch), which is
              # both wrong (we want native aarch64 guests here) and was
              # additionally crashing during libvirt's capability-probing at
              # domain-definition time. Override to a genuine aarch64/"virt"
              # machine-type guest using the native qemu-system-aarch64
              # binary (see devices.emulator override below).
              arch = "aarch64";
              machine = "virt";
              # aarch64 "virt" machines have no legacy BIOS, only UEFI - need
              # an explicit pflash loader/nvram, unlike x86_64 where NixVirt's
              # templates rely on OVMF/`os.firmware` autoselection. Reuse
              # `pkgs.OVMF`, the exact same package NixOS's own qemu-vm.nix
              # (NixOS VM tests) uses for EFI firmware+variables - it's a
              # cross-arch-aware edk2 build that produces AAVMF (ArmVirtQemu)
              # firmware/variables when built for aarch64, rather than a
              # separate/adhoc firmware source.
              loader = { readonly = true; type = "pflash"; path = pkgs.OVMF.fd.firmware; };
              nvram = {
                template = pkgs.OVMF.fd.variables;
                path = "/var/lib/libvirt/qemu/nvram/${name}_VARS.fd";
              };
            };
            devices = base.devices // {
              # vhost (packet handling in the host kernel instead of the qemu process) with one queue per vCPU, so the
              # network load is spread on all the guest CPUs.
              interface = base.devices.interface // {
                driver = { name = "vhost"; queues = lib.min vm.vcpu 8; };
              };
              # The memory of the guest is fixed, the host never inflates the balloon. Only free page reporting is
              # kept: the guest reports the pages it frees to the host, which gets them back (and the host page
              # cache, ksm... can use them) without the guest losing anything. Needs the guest kernel to have
              # VIRTIO_BALLOON and PAGE_REPORTING (both are built in on the NixOS kernels).
              memballoon = {
                model = "virtio";
                freePageReporting = true;
              };
              disk = [{
                type = "block";
                device = "disk";
                driver = { name = "qemu"; type = "raw"; cache = "none"; io = "native"; discard = "unmap"; };
                source = { dev = "/dev/data/${name}"; };
                target = { dev = "vda"; bus = "virtio"; };
              }] ++ (
                # Additional passthrough disks, attached in order as vdb, vdc, etc.
                lib.imap0 (i: bd: {
                  type = "block";
                  device = "disk";
                  driver = { name = "qemu"; type = "raw"; cache = "none"; io = "native"; discard = "unmap"; };
                  source = { dev = bd.path; };
                  target = { dev = "vd${builtins.substring i 1 "bcdefghijklmnop"}"; bus = "virtio"; };
                  serial = bd.serial;
                }) vm.blockDevices
              ) ++ (
                # NixVirt's templates (templates/domain/base.nix) attach the
                # install CDROM via bus="sata" (q35's cdtarget). aarch64
                # "virt" guests use AAVMF/ArmVirtQemu firmware, which
                # (unlike x86_64 OVMF) has no AHCI/SATA driver at all - the
                # CDROM is never visible as a bootable device, so the VM
                # starts but silently never boots the install ISO. Move it
                # to virtio-scsi instead (see the matching "scsi" controller
                # added below), which ArmVirtQemu does support.
                if pkgs.stdenv.hostPlatform.isAarch64 then
                  map
                    (d: if d.device == "cdrom" then d // { target = { dev = "sda"; bus = "scsi"; }; } else d)
                    base.devices.disk
                else
                  base.devices.disk
              );
            } // lib.optionalAttrs (vm.pciDevices != [ ]) {
              # Host PCI devices (e.g. an iGPU) passed through via VFIO.
              # managed = true tells libvirt to unbind the device from its
              # current host driver and bind it to vfio-pci before starting
              # the domain, then reattach it to the host after the domain
              # stops.
              # rom.bar = "off" disables the device's ROM BAR in the guest.
              # Many iGPUs expose an invalid/non-VBIOS "shadowed ROM" (seen
              # as "Invalid PCI ROM header signature" in host dmesg), which
              # guest firmware can hang trying to probe/execute during boot
              # if left enabled.
              hostdev = map (addr:
                let p = parsePciAddress addr;
                in {
                  mode = "subsystem";
                  type = "pci";
                  managed = true;
                  source = {
                    address = { domain = p.domain; bus = p.bus; slot = p.slot; function = p.function; };
                  };
                  rom = { bar = false; };
                }
              ) vm.pciDevices;
            } // lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isAarch64) {
              # x86_64 guests: ISA 16550 serial + its pty console, to get `virsh console <vm>` (the guest needs
              # `console=ttyS0`, see hardware/devices/vm.nix). aarch64 gets the pl011 one below.
              serial = {
                type = "pty";
                target = { type = "isa-serial"; port = 0; model = { name = "isa-serial"; }; };
              };
              console = {
                type = "pty";
                target = { type = "serial"; port = 0; };
              };
            } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isAarch64 {
              emulator = "${pkgs.qemu}/bin/qemu-system-aarch64";
              # Unlike q35/pc, the aarch64 "virt" machine type has no
              # implicit USB controller - libvirt refuses to define a domain
              # whose devices (base.nix's `input` tablet and `redirdev` SPICE
              # USB channels, both bus="usb") reference USB without one
              # ("unsupported configuration: USB is disabled for this
              # domain, but USB devices are present in the domain XML").
              # Add an explicit xHCI USB controller, as libvirt/QEMU expect
              # for aarch64 "virt" guests. Also add a virtio-scsi controller
              # for the install CDROM (moved off bus="sata" above, since
              # ArmVirtQemu firmware has no AHCI driver).
              controller = (base.devices.controller or [ ]) ++ [
                { type = "usb"; model = "qemu-xhci"; }
                { type = "scsi"; model = "virtio-scsi"; }
              ];
              # base.nix's QXL video model (chosen above via virtio_video =
              # false, for SPICE listening on 127.0.0.1 without needing GL)
              # is an x86-specific legacy VGA-compatible PCI device - aarch64
              # "virt" machines have no legacy VGA, so libvirt rejects it
              # ("domain configuration does not support video model
              # 'qxl'"). Use virtio-gpu instead, which aarch64 supports.
              video = { model = { type = "virtio"; heads = 1; primary = true; }; };
              # base.nix's mouse/keyboard use bus="ps2" (legacy PS/2
              # controller, another x86-specific device absent on aarch64
              # "virt" machines: "ps2 is not supported by this QEMU
              # binary"). Move them to the USB controller added above
              # (tablet already uses USB).
              input = [
                { type = "tablet"; bus = "usb"; }
                { type = "keyboard"; bus = "usb"; }
              ];
              # aarch64 "virt" guests have no legacy VGA text mode, so
              # nothing is ever shown on the SPICE video output until the
              # guest OS's own virtio-gpu driver initializes (10-20+ seconds
              # into boot) - firmware, GRUB, and early kernel messages are
              # all invisible on video. This is because ACPI's SPCR table
              # advertises a pl011 serial UART as the primary console, so
              # that's where all early output actually goes. Without an
              # explicit serial/console device, none of this is viewable at
              # all. Add the standard aarch64 pl011 serial + its pty
              # console, so all boot output (firmware/GRUB/kernel, well
              # before video comes up) can be viewed via `virsh console`.
              serial = {
                type = "pty";
                target = { type = "system-serial"; port = 0; model = { name = "pl011"; }; };
              };
              console = {
                type = "pty";
                target = { type = "serial"; port = 0; };
              };
            };
          } // lib.optionalAttrs vm.restartOnChange {
            # A reboot of the guest (kured, ...) stops qemu instead of resetting it, bcl-vm-restart then starts it again with the
            # declared definition. Without it the reboot keeps the same qemu process, so the old definition.
            on_reboot = "destroy";
          }
        );
        active = vm.active;
        # NixVirt's default ("detect restart") behavior deactivates a
        # running domain whenever its redefined XML differs from the
        # currently-defined one - including just the install CDROM's
        # source path (e.g. bcl.vm.defaultIso pointing at a
        # new ISO, or a per-VM installIso change). That's disruptive for a
        # VM that's already installed and running; changing the attached
        # ISO shouldn't force a reboot. Never restart automatically here;
        # any other definition change that genuinely needs a restart
        # (e.g. memory/vcpu) can be applied by manually stopping/starting
        # the VM.
        restart = false;
      }) cfg.vms;

    # Create or grow (never shrink) the LVM thin volume backing each VM's root disk,
    # before libvirtd starts the VMs that need them.
    systemd.services = (lib.mapAttrs' (name: vm:
      lib.nameValuePair "bcl-vm-lv-${name}" {
        description = "Create/grow LVM thin volume for VM ${name}";
        wantedBy = [ "multi-user.target" ];
        before = [ "libvirtd.service" ];
        serviceConfig.Type = "oneshot";
        path = [ pkgs.lvm2 pkgs.coreutils ];
        script = ''
          set -e

          # lvm2's autoactivation-generator (lvm-activate-data.service, run at
          # boot on "PV online" udev events) can occasionally have its own
          # `vgchange -aay` interrupted mid-thin_check (observed via
          # journalctl: "wait4 child process ... failed: Interrupted system
          # call" / "Check of pool data/thinpool failed" / "device-mapper:
          # remove ioctl on (major:minor) failed: Device or resource busy").
          # This leaves the pool's private component LVs
          # (thinpool_tdata/thinpool_tmeta) stuck ACTIVE while the public
          # thinpool LV itself never gets activated. LVM then refuses ANY
          # further activation of the pool ("Activation of logical volume
          # data/thinpool is prohibited while logical volume
          # data/thinpool_tmeta is active."), which in turn blocks
          # lvcreate/lvresize below until the strays are cleared. Self-heal
          # this before touching the pool.
          thinpoolOutput=$(lvchange -ay data/thinpool 2>&1) || true
          if echo "$thinpoolOutput" | grep -q "is prohibited while logical volume"; then
            echo "$thinpoolOutput" >&2
            echo "Detected stray-active thin pool component LV(s) blocking activation of data/thinpool; deactivating strays and retrying..." >&2
            lvchange -an data/thinpool_tdata data/thinpool_tmeta
            lvchange -ay data/thinpool
          fi

          if ! lvs "data/${name}" >/dev/null 2>&1; then
            lvcreate --yes -V ${vm.diskSize} -n "${name}" --thinpool="thinpool" "data"
          else
            current=$(lvs --noheadings --units b --nosuffix -o lv_size "data/${name}" | tr -d ' ')
            target=$(numfmt --from=iec ${vm.diskSize})
            if [ "$target" -gt "$current" ]; then
              lvresize -L ${vm.diskSize} "data/${name}"
            fi
          fi

          # The same interrupted autoactivation leaves the thin volumes inactive (no /dev/data/<name>), and nothing else activates
          # them: libvirt can not start the VM, nor resume it from its managed save ("Cannot access storage file '/dev/data/<name>'"
          # then "unexpected fatal signal 13" of libvirt_iohelper, which fails nixvirt.service). Idempotent when it is active.
          lvchange -ay "data/${name}"
        '';
      }
    ) cfg.vms) // {
      # libvirt ships virt-secret-init-encryption.service, which on first
      # libvirtd start generates a random secret and encrypts it via
      # `systemd-creds encrypt` (default "auto" key selection) into
      # /var/lib/libvirt/secrets/secrets-encryption-key. This is only needed
      # for libvirt's "secret" objects (e.g. LUKS passphrases referenced by
      # a domain's disk XML), which we don't use here (VM root disks are
      # plain LVM thin volumes, no libvirt secrets involved). On hosts with
      # a tmpfs root (impermanence) and no TPM2 (e.g. aarch64 orangepi
      # boards), systemd-creds' "auto" mode has neither a TPM2 nor a
      # persistent host key to encrypt with, so it fails with "TPM2 not
      # available and host key located on temporary file system, no
      # encryption key available.", which nixos-rebuild switch treats as a
      # hard failure of the whole switch (exit status 4).
      #
      # NOTE: don't `enable = false` (mask) this unit - libvirtd.service
      # itself has `Requires=`+`After=virt-secret-init-encryption.service`,
      # and starting a *masked* required unit as part of a fresh systemd
      # transaction (e.g. `systemctl restart libvirtd`/anything that pulls
      # libvirtd in, like this module's own nixvirt.service) fails outright
      # with "Unit virt-secret-init-encryption.service is masked." (this
      # only went unnoticed at boot because boot's initial transaction is
      # more lenient about Requires= on masked units than an explicit/later
      # restart is).
      #
      # NOTE #2: don't turn this into a no-op (e.g. `bin/true`) either -
      # libvirtd.service's OWN unit (`LoadCredentialEncrypted=
      # secrets-encryption-key:/var/lib/libvirt/secrets/secrets-encryption-key`)
      # hard-requires that encrypted-credential file to exist and be
      # loadable; skipping its creation makes libvirtd itself fail at
      # startup with "Failed to set up credentials: No such file or
      # directory" / "Failed at step CREDENTIALS spawning .../libvirtd".
      # So the file must genuinely be created - just not with `--with-key=auto`
      # (which requires TPM2/persistent host key). `--with-key=null` stores
      # the credential without real encryption (fine here: we don't use any
      # libvirt "secret" objects, so this key is never actually used to
      # protect anything sensitive).
      #
      # NOTE #3: this unit's main ExecStart comes from libvirt's own shipped
      # unit file (via `systemd.packages`), not a NixOS-authored one, so
      # our drop-in's `serviceConfig.ExecStart` only APPENDS a second
      # ExecStart= line rather than replacing the first - systemd runs
      # multiple ExecStart= lines in sequence, so the original (failing on
      # TPM2-less tmpfs-root hosts) would still run first. The empty ""
      # entry is required to clear the inherited ExecStart list before
      # adding ours (systemd unit-file semantics: an empty ExecStart=
      # resets any previously defined ExecStart= commands).
      virt-secret-init-encryption = {
        overrideStrategy = "asDropin";
        serviceConfig.ExecStart = lib.mkForce [
          ""
          ''
            ${pkgs.bash}/bin/sh -c 'umask 0077 && (${pkgs.coreutils}/bin/dd if=/dev/random status=none bs=32 count=1 | ${pkgs.systemd}/bin/systemd-creds encrypt --with-key=null --name=secrets-encryption-key - /var/lib/libvirt/secrets/secrets-encryption-key)'
          ''
        ];
      };

      # See the "lvm-activate-data.service" comment above services.udev.extraRules:
      # force this generator-created unit to wait for /nix to be mounted, since
      # thin_check_executable (from services.lvm.boot.thin.enable) lives in the
      # /nix store. A NixOS systemd.services override creates a drop-in for this
      # unit name regardless of it being generator-produced rather than
      # package/module-declared, so this reliably applies.
      lvm-activate-data = {
        after = [ "nix.mount" ];
        requires = [ "nix.mount" ];
      };

      # The data disks are unlocked asynchronously (crypttab `nofail`, see disks.nix), and nothing orders nixvirt.service after them:
      # on a boot where it ran before the last LUKS device was open, libvirt failed with "Cannot access storage file '/dev/mapper/hdd7'"
      # and the VM (nas1) was never defined/started. Wait for the devices the VMs use (`wants`, not `requires`: a missing disk
      # must not block the other VMs).
      nixvirt = {
        after = blockDeviceUnits;
        wants = blockDeviceUnits;
      };

      # Applies the definition of the VMs (`restartOnChange`). NixVirt redefines a running domain without restarting it (`restart = false`
      # above), so the running qemu keeps the previous definition until it is stopped and started again. The definition the running
      # qemu was started with is not available from libvirt: its hash is recorded the first time a started qemu is seen, and compared
      # with the persistent definition afterwards. The install CDROM is left out, changing the ISO must not restart anything.
      bcl-vm-restart = lib.mkIf (restartVms != { }) {
        description = "Restart the VMs whose definition changed, and start the ones that were stopped for it";
        wantedBy = [ "multi-user.target" ];
        # after libvirt-guests: at the host shutdown the watcher stops first, it must not start again the VMs that libvirt-guests shuts down
        after = [ "libvirtd.service" "libvirt-guests.service" ];
        path = [ pkgs.libvirt pkgs.xmlstarlet pkgs.coreutils ];
        serviceConfig = {
          Restart = "always";
          RestartSec = 5;
          # the state is the VMs' one, it must outlive the service but not the host (the VMs are started again with it)
          RuntimeDirectory = "bcl-vm-restart";
          RuntimeDirectoryPreserve = "yes";
        };
        script = ''
          set -uo pipefail
          export LIBVIRT_DEFAULT_URI=qemu:///system
          state=/run/bcl-vm-restart
          flag='{"execute":"guest-exec","arguments":{"path":"/run/current-system/sw/bin/touch","arg":["/run/vm-restart-required"]}}'

          vms=(${lib.concatStringsSep " " (map (name: ''"${name}"'') (builtins.attrNames restartVms))})

          definitionHash() {
            virsh dumpxml --inactive "$1" </dev/null | xmlstarlet ed -d "//disk[@device='cdrom']" | sha256sum | cut -d' ' -f1
          }

          check() {
            name=$1
            current=$(virsh domstate "$name" </dev/null 2>/dev/null) || return 0

            if [ "$current" = "shut off" ]; then
              # stopped by the reboot of its guest: start it with the declared definition
              if [ -e "$state/$name.seen" ]; then
                echo "$name: stopped, starting it"
                virsh start "$name" </dev/null && rm -f "$state/$name.seen"
              fi
              return 0
            fi
            [ "$current" = "running" ] || return 0

            # one qemu process = one start
            ident=$(virsh domid "$name" </dev/null):$(cat "/run/libvirt/qemu/$name.pid" 2>/dev/null)
            hash=$(definitionHash "$name") || return 0
            touch "$state/$name.seen"
            if [ "$(cat "$state/$name.ident" 2>/dev/null)" != "$ident" ]; then
              echo "$name: started, definition $hash"
              echo "$hash" > "$state/$name.hash"
              echo "$ident" > "$state/$name.ident"
              return 0
            fi
            [ "$(cat "$state/$name.hash")" != "$hash" ] || return 0

            # idempotent, and repeated: a reboot of the guest not followed by a restart of the VM would lose the flag
            virsh qemu-agent-command "$name" "$flag" --timeout 10 </dev/null >/dev/null \
              || echo "$name: definition changed, cannot reach the guest agent to ask for a restart"
          }

          while true; do
            for name in "''${vms[@]}"; do
              check "$name"
            done
            sleep 15
          done
        '';
      };
    };
  };
}
