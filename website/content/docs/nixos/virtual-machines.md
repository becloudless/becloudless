+++
title = "Virtual Machines"
weight = 50
description = "Declaring VMs on a host, and how much memory to give them"
+++

A host can run virtual machines (libvirt/qemu, declared with NixVirt). They are declared on the host in `bcl.vm.vms.<name>`, and each VM is itself a NixOS system with its own directory under `systems/`.

```nix
{ ... }:
{
  bcl.vm.vms = {
    "lmr2" = {
      vcpu = 16;
      memory = "15G";
      diskSize = "2500G";
      bridge = "br50";
      blockDevices = [
        { serial = "hdd1"; path = "/dev/mapper/hdd1"; }
      ];
    };
  };
}
```

## Options

| Option | Default | Description |
|---|---|---|
| `memory` | `"4G"` | RAM of the VM, `<number><K\|M\|G\|T>`. Fixed: see [Memory](#memory) |
| `vcpu` | `2` | Number of virtual CPUs |
| `diskSize` | required | Size of the LVM thin volume backing the root disk. Created, and grown when increased |
| `bridge` | `"br0"` | Network bridge the NIC attaches to |
| `blockDevices` | `[]` | Existing host block devices attached as extra disks, each with a stable `serial` (`/dev/disk/by-id/virtio-<serial>` in the guest) |
| `pciDevices` | `[]` | Host PCI devices passed through with VFIO (ex: an iGPU) |
| `restartOnChange` | `true` | Restart the VM when its running definition is not the declared one, see [Applying a change](#applying-a-change) |
| `active` | `true` | Whether the VM should be running |

The full list, with descriptions, is in `nixos/modules/nixos/bcl/vm.nix`.

## Memory

The memory of a VM is **fixed**. There is no ballooning: the host never takes memory back from a guest. The guest only reports the pages it frees to the host (free page reporting), which loses nothing for the guest.

### How much can be given

The memory of all the VMs of a host, plus what qemu uses beyond that, plus what the host needs, must fit in the RAM of the host:

```text
sum(memory of the VMs) + sum(qemu overhead of the VMs) + host reserve <= host RAM
```

| Term | Value |
|---|---|
| Host RAM | `MemTotal` in `/proc/meminfo`, not the advertised size: a "16 GB" board shows about 15.1 GiB and a "32 GB" one about 30.9 GiB |
| qemu overhead | the qemu process uses more than the guest RAM: about 1 GiB for a big VM (many vCPUs and disks), a few hundred MiB for a small one |
| Host reserve | about 2 GiB. The host's own services use about 1.2 GiB, the rest is for the weekly NixOS upgrade (peak 1.3 to 2.4 GiB on a normal run, 3.5 to 5 GiB on a large update) |

Examples:

| Host | RAM | VMs | Overhead | Reserve | Total |
|---|---|---|---|---|---|
| 16 GB board, one VM | 15.1 GiB | 12 | about 1 | 2 | 15.0 |
| 32 GB board, two VMs | 30.9 GiB | 15 + 11 | about 1.5 | 2 | 29.5 |

The sum is a hard limit, because the memory of the VMs is not swapped out by the host (see below): when it is exceeded, the host kills a qemu process instead of slowing down.

### How little can be given

A VM must keep more than the guest really needs: `MemTotal - MemAvailable` inside the guest, plus a margin for spikes. Page cache counts as available, so a guest that shows a lot of used memory that is mostly cache can often be given less. Keep extra margin for the control-plane nodes (etcd).

### Checking a host

- Compare `MemTotal` of the host with the sum of the `memory` of its VMs and the overhead above.
- `memory.current` of `/sys/fs/cgroup/machine.slice` (all the VMs) must stay well below the host RAM minus the reserve.
- Inside a guest, `MemAvailable` in `/proc/meminfo` shows how much it could still give up.

## Swap

By default the host does not swap out the memory of the VMs (`MemorySwapMax=0` on `machine.slice`):

- the host cannot tell which pages of a guest are cold, so it stalls the guest on pages it believes are in RAM;
- a page that the guest then swaps itself must first be read back from the host swap (two disk operations for one page).

The guests manage their own memory pressure with their own swap. The services of the host (`system.slice`) keep the swap file of the host for their spikes, such as a NixOS upgrade.

Set `bcl.vm.allowVmSwap = true` on a host to let it swap out the VMs too.

`bcl.vm.hostMemoryReservePercent` (default `2`) is a last-resort cgroup backstop: the VMs are throttled above `100 - n` percent of the host RAM (`MemoryHigh`) and the host services are protected up to `n` percent (`MemoryLow`). It does not replace the rule above.

## Applying a change

A new definition (memory, vCPUs, devices, ...) only applies when qemu starts again: a reboot of the guest is not enough on its own. With `restartOnChange` (default), the host tells the guest through the qemu guest agent, and the guest reboots itself when it can:

- a kube node asks kured, which drains it, respects its window and restarts one node at a time;
- other guests reboot in the window of `bcl.role.vmRestartRequired`.

A reboot of the guest stops the VM and the host starts it again with the declared definition. When the host itself is upgraded (weekly, `boot` operation) it reboots and the VMs restart with the new definition.

When changing the sizes of several VMs, mind the quorum of etcd: one control-plane node at a time.
