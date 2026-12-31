+++
title = "Install NixOS"
weight = 5
description = "Installing a system on a host, including small VPSs"
+++

`bcl nixos install` installs a system of the flake on a host reachable over SSH. It runs
[nixos-anywhere](https://github.com/nix-community/nixos-anywhere), which partitions the disks with disko and installs
NixOS. **⚠️ destructive**: the disks of the host are erased.

```bash
bcl nixos install --host <ip> --user root --system <hostname>
```

By default, nixos-anywhere replaces the running Linux (any distribution) with its NixOS installer, loaded in memory
with kexec.

## Hosts with less than 2 GB of memory

The kexec installer needs about 1.5 GB of memory: on a VPS with 1 GB, it fails with out of memory. `bcl` refuses to
kexec below 2 GB (a host sold with 2 GB, which reports a bit less, is accepted). Boot the host on the NixOS installer
iso instead:

1. Mount the NixOS minimal iso on the host (most providers have it in their iso list, otherwise upload it) and boot on it.
2. From the console of the provider, let `bcl` log in: add your public key to `/root/.ssh/authorized_keys`, or set a
   password with `passwd` (and add `--ask-password`).
3. Install:

   ```bash
   bcl nixos install --host <ip> --user root --system <hostname> --build-on local
   ```

The writable store of the iso is a tmpfs of half the memory: the disko closure, copied before the disks are formatted,
does not fit in it. On an installer with less than 4 GB, `bcl` adds a compressed swap in memory (zram) and grows that
tmpfs before the install. `--build-on local` builds the system on your machine, and copies it to the formatted disk,
instead of the installer.

The install reboots on the iso while it is still mounted: unmount it at the provider and reboot again.

## Firmware of cloud VMs

The hardware `vm-cloud` boots with a legacy BIOS, `vm-cloud-efi` with UEFI: pick the one of the provider, else the host
does not boot after the install.

```nix
bcl.system.hardware = "vm-cloud-efi";
```
