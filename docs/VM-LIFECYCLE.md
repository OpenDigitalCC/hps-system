| `vm-state-save <vm> --leg iscsi:<portal-ip>:<target-iqn>` | The pause of a warm migration (WORKLOADS.md "Migrate a running workload"). Refuses (3) a guest that is not running, one with a disk held in memory, a node without `mkfs.ext4` and a scratch volume with less room than the guest's memory, all before the guest is touched. Then, in the one run: `leg-resolve` logs the scratch volume in, `mkfs.ext4`, mount in the host's mount namespace (through `systemd-run`, where libvirtd sees it) under `<run dir>/vmstate/<vm>`, `virsh save --running` onto it, `sync`, umount, `iscsiadm` logout and node record delete; a failure leaves the volume unmounted and logged out, and a guest that the save stopped is brought back; every failure ends with `VM-STATE-SAVE-FAILED <vm> <reason>`. `--check` prints `vm-state-save ok` and does nothing. Last line `VM-STATE-SAVE <vm> <bytes>` | 0, 2, 3, 4 not defined, 1 |
| `vm-state-restore <vm> --leg iscsi:<portal-ip>:<target-iqn>` | The end of the pause. The VM must be defined and shut off. In the one run: log the scratch volume in, mount, `virsh restore` the saved file, remove the file (a restore consumes the state; a restore that failed keeps it), umount, log out. Refuses (3) a volume with no state for the VM and a VM that is running. After the restore has succeeded an unmount or logout failure is a warning, exit 0. `--check` prints `vm-state-restore ok`. Last line `VM-STATE-RESTORE <vm> running` | 0, 2, 3, 4 not defined, 1 |
| `vm-compat [<vm>]` | Read-only: what the node can tell about taking a guest's saved memory. Lines `COMPAT-CPU vendor= family= model= stepping= name=`, `COMPAT-FEATURES` (the host CPU features libvirt lists), `COMPAT-QEMU <version>`, `COMPAT-MACHINES`, `COMPAT-TOOL mkfs.ext4 present or missing` and, with a VM, `COMPAT-VM <vm> machine=<type> cpu=<mode>` from its domain. `--check` prints `vm-compat ok`. The preflight of a migration reads it from both hosts | 0, 2, 4 not defined, 1 |
# VM lifecycle node scripts

The scripts the IPS calls (through ctrl-exec, profile `node`) to put a guest on a
compute node, run it and take it away again. One script per action; each logs
every command as `+ <command>` on stderr and prints one result line last on
stdout. Everything runs as root on `$NODE`. Names: `$VM` is
`^[a-z0-9][a-z0-9-]{0,31}$`; `$POOL` is the node's ZFS pool.

The unit tests do not use real libvirt or QEMU: they use shimmed `virsh`,
`qemu-img`, `curl` and `sha256sum` (none are on the development host). The
real runs are the lab's.

## Order

For a new guest the IPS calls:

1. `image-fetch` – the base qcow2 into the images dataset of `$POOL` (once per image).
2. `mirror-create` (CS-3.2) – the guest's disk mirror, `/dev/md/<name>`.
3. `vm-image-write` – base image onto the fresh mirror.
4. `vm-seed-write` – only for a VM with a `seed`: the cloud-init NoCloud seed onto the root partition of that disk.
5. `vm-define` – the libvirt domain.
6. `vm-start`.

Taking it away: `vm-stop`, then `vm-undefine`. Data (zvols, mirrors, images) is
removed by the IPS's `hps-workload destroy`, never by these
scripts. `vm-status`, `vm-console-log` and `vm-confinement-report` are read-only
and can run at any time.

## Scripts

| Script | Does | Exit codes |
| --- | --- | --- |
| `image-fetch <name> --from http://<ips>/<path> --sha256 <hex> --dest <dir>` | curl (http only, no redirects) to `<dir>/<name>.qcow2.part`, checks sha256, renames. File present with the right hash: no download. Last line `IMAGE <name> <sha256> <path>` | 0 ok, 2 usage, 3 refused (scheme/host/URL shape, bad name or hash, sha256 mismatch), 1 command failed |
| `storage-controller show|release --tool-url http://<ips>/vendor/hpe/<file> --tool-sha256 <hex> [--slot N --drives A,B --confirm-drives A,B [--apply]]` | HPE Smart Array controller with HPE's `ssacli`, which it fetches from the boot server (plain http, no redirect), checks against the sha256 and unpacks under `/run/hps/vendor/hpe/`, and runs through the node's own glibc loader with an explicit library path. `show` is a read with serial numbers and WWIDs replaced by `-`; `release` makes the two named drives available to the OS, refusing (exit 3, nothing changed) when a drive is not OK, the array holds another drive or logical drive, or the logical drive is a boot volume, mounted, in a pool or has a pool label; without `--apply` it only prints the commands (`docs/STORAGE-CONTROLLER.md`) | 0 done, 2 usage, 3 refused, 1 failed |
| `vm-define <vm> --memory <MiB> --vcpus <n> --disk <dev> [--disk <dev>...] --net <bridge> [--mac <mac>] [--net ...]... --image <qcow2> [--serial-log <path>] [--replace]` | Renders the domain XML (q35, OVMF, one raw disk per `--disk` (1 to 8, each path once; targets `vda`, `vdb`, ... in the order given, see `--disk-bus`), virtio NIC per bridge, serial console to a log, no graphics) and `virsh define`s it. Every NIC gets `<mtu size='N'/>`, N read from `/sys/class/net/<bridge>/mtu` on the node (a bridge it cannot read: refused, 3, named). Same definition again: no change. A different one: refused unless `--replace` (guest must be shut off); the MTU elements are not part of the definition, so a guest defined without them is left as it is until `--replace`. Never reads or copies `--image` (recorded in the metadata only). Last line `VM <vm> defined`. `--boot network` (CS-3.12a) instead: OVMF netboots from the first NIC (`<boot dev='network'/>`, then the disk if any), `--disk` and `--image` are optional (a guest may have no disk), `--mac` (lower-case unicast) fixes the MAC of the `--net` before it (else libvirt generates one) and the last lines are one `VM <vm> defined mac=<mac>` per NIC. `--boot-nic <n>` (with `--boot network` only; 0 is the first `--net`, a number below the count of NICs) makes NIC n boot first: `<boot order='1'/>` inside that NIC and, when there is a disk, `<boot order='2'/>` in the first disk, in place of the OS-level `<boot dev=.../>` list (libvirt refuses both forms together). Without it the XML and the spec hash are what they always were; a node script older than the option exits 2, `unknown argument` | 0, 2, 3 refused (bad argument, different definition, running with `--replace`), 1 |
| `vm-image-write <vm> --disk <dev> --image <qcow2> [--force | --resume-own]` | `qemu-img convert -f qcow2 -O raw` onto the one disk named (a VM with several disks: the first, the boot disk; the others are never touched), only if its first 512 bytes are zero (or `--force`) and the guest is not running. Every write that passes the check leaves `/run/hps/image-write/<vm>` holding the disk path; `--resume-own` writes over data on that very disk when that marker names it (a write that was cut, or ended unrecorded, is made again) and is refused (3) like a plain call for any other disk with data (`--force` and `--resume-own` are not given together). Logs the image sha256. Last line `IMAGE <vm> <sha256> written` | 0, 2, 3 refused (data in first sector, guest in use, bad argument), 1 |
| `vm-seed-write <vm> --disk <dev> [--partition 1]` | stdin (`input = raw`): `{"user_data": "...", "network_config": "...", "meta_data": "..."}`, `user_data` required. Finds the partition read-only (`partx -g`, no kernel change), checks it is ext4 (`blkid -p` at its offset), mounts it through a loop device at that offset (`mount -o loop,offset,sizelimit,nodev,nosuid,noexec`) on a private directory under `/run/hps`, writes `/var/lib/cloud/seed/nocloud/user-data`, `meta-data` (default `instance-id: <vm>`, `local-hostname: <vm>`) and `network-config` (only when given; an old one is removed), mode 0600 root, and unmounts. Refuses a symlink anywhere on that path and a partition with no `/etc`. Second run: the same files again. cloud-init reads the seed on the guest's first boot only, so a changed seed needs a fresh disk (destroy and create). Last line `SEED <vm> written user-data=<bytes> meta-data=<bytes> network-config=<bytes\|->` | 0, 2, 3 refused (guest not shut off, no such partition, not ext4, not a root filesystem, symlink, bad input or argument), 1 |
| `vm-start <vm> [--priority <1-5>] [--provides-storage]` | Checks the guest memory budget (below), then `virsh start`, waits up to 30 s for running, then applies the fabric-port VLANs recorded by `vm-define` (below). Running already: nothing to start, VLANs re-applied. Asks the balloon for nothing: a guest defined below its maximum (`<currentMemory>` under `<memory>`) keeps the maximum for about 75 s on the lab, until its own balloon driver loads, whatever the host asks (a `setmem` after the start was tried and changed nothing), then records the stop order (`<priority> <0\|1>`, default `3 0`) in `/run/hps/guests/<vm>` for `hps-shutdown-storage` (`docs/WORKLOADS.md` "Stop order on a node"). Last line `VM <vm> running` | 0, 2, 3 (paused or other odd state, or over the guest memory budget: see "Resource limits and the host reserve"), 4 not defined, 1 not running in time |
| `vm-stop <vm> [--timeout 60] [--force]` | `virsh shutdown`, waits. `virsh destroy` only with `--force` after the timeout. A paused guest cannot act on a shutdown: refused (3) naming `vm-resume` and `--force`; with `--force` it is destroyed at once, with no graceful wait. Last line `VM <vm> shut off` | 0, 2, 3 (paused, no `--force`), 4 not defined, 1 still running |
| `vm-resume <vm> [--any-reason]` | Resumes a guest the hypervisor paused on a disk I/O error (`error_policy stop`), after checking every disk it has: a mirror (`/dev/md/<name>`) assembled, not failed or inactive, with a leg in sync (`mdadm --detail`); a zvol with its pool ONLINE (`zpool list`). Then `virsh resume`, and the guest must be running and still running after a short settle. Refused (3, last line `REFUSED <code> <reason>`): `not-paused`, `operator-paused` (any reason but an I/O error, unless `--any-reason`, which skips the reason check, not the disk check of an I/O-error pause), `disk` (what is unhealthy; also a disk that is neither a mirror nor a zvol, or no disk to check), `broken-mirror` (the kernel marks the mirror broken: `vm-reassemble`). State that cannot be read, a failed `virsh resume` and a guest that pauses again are exit 1. Not `hps-workload resume` (that is `vm-restore`). Last line `VM <vm> running` | 0, 1, 2, 3, 4 not defined |
| `vm-reassemble <vm>` | For a guest paused by an I/O error on a mirror the kernel calls broken (`array_state`): `vm-stop --force`, `mdadm --stop`, `mirror-assemble --drop-bbl` from the sidecar legs, `vm-start` with the guest's priority. Refused (3, `REFUSED <code> <reason>`, nothing changed): `not-paused`, `not-ioerror`, `no-broken-mirror`, `legs` (names each leg not present or not logged in). The guest is powered off and started, not resumed: its memory is lost (`docs/STORAGE-FAULTS.md` "A broken mirror"). Last line `VM <vm> running` | 0, 1 (after the stop: the guest is off), 2, 3, 4 not defined |
| `vm-disk-resize <vm> <target\|/dev/zvol/<pool>/enc/[vm/]<name>\|/dev/md/<mirror>>` | After `storage-zvol-grow` (for a mirror, after `mirror-grow`; the source is then the md device `/dev/md/<mirror>`). `--probe` prints `PROBE vm-disk-resize 2` and exits 0 (an older node has no `--probe`, so grow-disk can tell it). The disk: the disk (found in `virsh domblklist` by its target or its source) is set to its source device's size (`blockdev --getsize64`) with `virsh blockresize`, so a running guest sees the new size. A shut off guest needs nothing (it sees the size at start). Never larger than the device, so never a shrink of the zvol. Last line `VM-DISK <vm> <target> source=<device> bytes=<n> resized=<yes\|no>` | 0, 2, 3 (no such disk, not a device), 4 not defined, 1 |
| `mirror-grow <mirror> --leg <spec> --leg <spec> [--size N[MGT]] [--check]` | Grows an assembled mirror to what both legs offer: `mdadm --grow /dev/md/<mirror> --size=max`, once BOTH legs have grown (`--size`: each leg's `blockdev --getsize64` must reach it, else refused 3 "has not grown yet"). Refused (3, nothing changed) when the array is not assembled, is degraded, a leg is not an active in-sync member, or a resync is running (the kernel refuses a size change then); an array already at the size exits 0 `grown=no` even while the resync of an earlier grow runs. The internal bitmap is resized by the kernel; no leg is failed, removed or added. `--check` is read-only (with `--size` the grow is intended before the legs have grown, so the refusals apply). `--probe` prints `PROBE mirror-grow 1`. Last line `MIRROR-GROW <mirror> used_kib=<n> was_kib=<n> grown=<yes\|no> resync=<yes\|no>` (`MIRROR-GROW-CHECK <mirror> used_kib=<n> avail_kib=<n> need=<yes\|no> intend=<yes\|no>`) | 0, 2, 3, 1 |
| `leg-rescan <spec> [--size N[MGT]]` | The initiator sees a grown LUN: `iscsiadm -m node --rescan` and the SCSI device's sysfs rescan, repeated each second up to `HPS_RESCAN_WAIT` (10 s) until the device reads `--size`, else refused (3). Never logs in or out: no session is refused (3). A local leg only has its size read and checked. `--probe` prints `PROBE leg-rescan 1`. Last line `LEG-RESCAN <spec> dev=<dev> bytes=<n> was=<n>` | 0, 2, 3 |
| `iscsi-lun-size <pool>/enc/[vm/]<name> --iqn <iqn> [--size N]` | On a storage host, read-only: the zvol is exported (a block backstore of it with a LUN under the iqn) and the device reads at least `--size` (waits `HPS_LUN_WAIT`, 5 s). LIO's iblock backstore reports the volume's live size, so the target needs nothing done for a grown zvol. `--probe` prints `PROBE iscsi-lun-size 1`. Last line `LUN-SIZE <zvol> iqn=<iqn> backstore=<name> bytes=<n> volsize=<n> lio=<targetcli's size text\|->` | 0, 2, 3 |
| `vm-disk-hotplug <vm> detach\|attach <target>` | Failure drills (the "pulled drive"): `detach` saves the running guest's `<disk>` element for that target (source, driver, serial) under `/run/hps/hotplug/` and unplugs it live; `attach` plugs back exactly that saved element. Live only: the persistent definition is unchanged, so a restart also brings the disk back. The boot disk is refused. |
| `vm-nic-set --probe <vm>`, `vm-nic-set <vm> move <mac> <bridge>`, `add <mac> <bridge> [<model>]`, `remove <mac>` | The cable swap of `define --replace` of a machine that exists (`docs/WORKLOADS.md`): the card is found by its MAC; a running guest is changed live and in its persistent definition (`domif-setlink` down, `update-device --live` then `--config` with the new `<source bridge>`, `domif-setlink` up; `attach-device` / `detach-device --live --config`), a shut-off guest in its definition. Exit 5: not applied, nothing changed (no free PCIe slot, another MTU, VLAN port settings). Last line `VM-NIC <vm> <mac> moved\|added\|removed\|already-...`. `--probe` changes nothing: `VM-NIC-PROBE <vm> <state> free-slots=<n\|unknown>`. |
| `vm-disk-add <vm> <device> --position <N> [--iops <n>] [--mbps <MiB/s>]`, `vm-disk-add --probe <vm>` | The disk added by `define --replace` of a machine that exists (`docs/WORKLOADS.md`): appended after the guest's disks (target the next letter on their bus, serial `<vm>-d<N>` as `vm-define` gives it, the guest must have exactly N-1 disks); a running guest gets it live and in its persistent definition (`attach-device --live --config`), a shut-off guest in its definition. The guest's disks are READ BACK: the disk must be there under its serial, else `VM-DISK-FAILED <vm> <target> <why>` on stderr and exit 1. Exit 5: not applied, nothing changed (no free PCIe slot). Last line `VM-DISK <vm> <target> added\|already-added <serial>`. `--probe` changes nothing: `VM-DISK-PROBE <vm> <state> free-slots=<n\|unknown> disks=<n> bus=<bus>`. |
| `vm-resources-set <vm> memory <MiB> [--wait <s>]`, `vm-resources-set <vm> vcpus <n>`, `vm-resources-set --probe <vm>` | The live change of `define --replace` of a running machine defined with maximums (`docs/WORKLOADS.md`, "Live memory and CPUs"): memory by `virsh setmem --live --config` (the virtio balloon every guest has) up to the guest's maximum (`<memory>`, `vm-define --memory-max`) and not under 256 MiB, then the balloon's own figure read back (`virsh dommemstat`, `actual`) for up to `--wait` seconds (default 20); a raise that does not arrive is exit 1 (`VM-RES-FAILED`), a lower is a request to the guest, which gives back what it can: `VM-RES <vm> memory lowered|requested asked=<MiB> actual=<MiB>`, never forced. CPUs by `virsh setvcpus --live --config`, upward only, up to the maximum (`<vcpu current=>`), the count read back (`virsh vcpucount`); a decrease is refused (3). Last line `VM-RES <vm> memory\|vcpus raised\|lowered\|requested\|unchanged asked=<n> actual=<n>`; the guest must bring added CPUs online (`VM-RES-NOTE`, which also says "of which the guest has online: not known to HPS": a Debian 13 cloud image does not do it by itself, the guest writes `1` to `/sys/devices/system/cpu/cpuN/online` or carries the udev rule `SUBSYSTEM=="cpu", ACTION=="add", TEST=="online", ATTR{online}=="0", ATTR{online}="1"`, which is the tenant's to seed; observed on the lab: memory raise 11 s, lower 30 s, vCPUs 7 s). `--probe` changes nothing: `VM-RES-PROBE <vm> <state> memory-max=<MiB> memory-now=<MiB> vcpus-max=<n> vcpus-now=<n> floor=256`. Exit 0, 1 failed, 2 usage, 3 refused, 4 not defined, 5 not applied |
| `vm-status` `RES` line | Before the `VM` line of every guest: `RES <vm> memory-max=<MiB> memory-now=<MiB> balloon=<MiB\|-> vcpus-max=<n\|-> vcpus-now=<n\|->`: `<memory>`, `<currentMemory>`, the balloon's own figure (`virsh dommemstat`, `actual`; `-` when the guest is not running or reports none) and `virsh vcpucount` (live for a running guest, the definition's otherwise). What cannot be read is `-`, never a failure. |
| `vm-save <vm> --state /<pool>/enc/state/<vm>.save [--discard]` | Suspend: `virsh save --running` writes the running guest's memory to the file and stops it; the definition stays. Creates the dataset `<pool>/enc/state` on first use with `mountpoint=/<pool>/enc/state` (it inherits the pool's encryption; an existing unmounted one is mounted). Refused when the guest is not running, the pool is not imported or `<pool>/enc` is locked, the file exists, or the dataset has less free space than the guest's memory (figures named). `--discard` only removes the state file. Last line `VM-SAVE <vm> <path> <bytes>` | 0, 2, 3, 4 not defined, 1 |
| `vm-restore <vm> --state /<pool>/enc/state/<vm>.save` | Resume: `virsh restore` of the file onto the defined guest, which carries on running; then removes the file. Refused when there is no state file (the message says whether the dataset is missing, not mounted, or empty of it) or the guest is already running. Last line `VM-RESTORE <vm> running` | 0, 2, 3, 4 not defined, 1 (the file is kept) |
| `vm-status [<vm>]` | Read-only: `virsh list --all`, `dominfo`, `domblklist`, and per NIC a line `NIC <vm> <index> <tap|-> <bridge> <mac> vlans=<...|-> mtu=<n|->` (the last field, read from `virsh dumpxml`: the MTU the card is given; `-` for a guest defined before vm-define wrote it). A paused guest also gets `PAUSED <vm> reason=<token>` (`ioerror`, `user`, ..., `unknown`) before its VM line. Last line per guest `VM <vm> <state>`, or `no VMs` | 0, 2, 4 |
| `vm-undefine <vm>` | `virsh undefine --nvram` of a shut-off guest. Not defined: no-op. Does not touch disks (however many), mirrors or images; the store of a disk held in memory (`--mem-disk`) is the one thing it removes. Last line `VM <vm> undefined` | 0, 2, 3 (not shut off), 1 |
| `vm-console-log <vm> [--lines 200] [--qemu]` | Read-only tail of `/var/log/libvirt/qemu/<vm>-serial.log`; `--qemu` tails `<vm>.log`, the QEMU process log (where "process exited while connecting to monitor" explains itself) | 0, 2, 4 no log |
| `vm-confinement-report [<vm>]` | Read-only confinement checks; see `CONFINEMENT.md`. Last line `CONFINEMENT model=... qemu_user=... seccomp=... apparmor_kernel=... label=...` | 0, 2 |

## Resource limits and the host reserve

`vm-define` writes, for every guest, `<memtune><hard_limit>` (default
`--memory` + 256 + `--memory`/16 MiB) and `<cputune><shares>` (default 100
per vCPU, at most 10000). Asked for, it also writes the vCPU cap
(`--cpu-max-pct`: `<period>100000</period><quota>pct×1000</quota>`), the
I/O weight (`--io-weight`: `<blkiotune><weight>`) and, per disk,
`<iotune>` (`--disk-iops`, `--disk-mbps` after that `--disk`). They are part
of the spec hash: another value is a different definition (3, or
`--replace`). `hps-workload` passes them from the definition
(`docs/WORKLOADS.md` "Resource limits").

`vm-start` checks the guest memory budget before `virsh start`: the memory each
running guest has NOW ("Used memory" of `virsh dominfo`, `<currentMemory>`: what a balloon leaves it) plus the START figure of the guest to start
(`<currentMemory>` of its definition) must fit `machine.slice`'s `memory.max`; over it, refused (3). Never a maximum: the host's room counts
what a machine has (IPS-50), and the one check on maximums is the ceiling `host_memory_max_ratio`, made by the boot server at define and placement.
The refusal says what is counted. A guest holds its maximum for about a minute after its start, until its own balloon driver loads (75 s on the
lab), and `dominfo` says so for that time, so a guest started in the last minute is counted at that; nothing waits for it. The same figure is the
`memory_mib` of the `GUESTS` line of `host-resources` (one helper text, `guest_now_kib`, in both scripts, compared by a test). No node script
counts a maximum of CPUs: `vcpus_max` is read by `vm-define`, `vm-status` and `vm-resources-set` (the cap of a raise) alone; the host's CPU ratio is
the boot server's and counts the CPUs a machine has now. No limit on the slice
(`max`, or host-reserve-apply has not run): not checked, logged.

Two host scripts, profile `node`:

| Script | Does | Exit codes |
| --- | --- | --- |
| `host-reserve-apply` | Reads `host_reserve_cpus`, `host_reserve_mem_mib`, `zfs_arc_max_pct` from the IPS (absent, unreadable or out of range: the default). Role SCH: writes the ARC cap to `/sys/module/zfs/parameters/zfs_arc_max` and `/run/modprobe.d/hps-zfs-arc.conf`. Role TCH: `systemctl set-property --runtime machine.slice AllowedCPUs=<the others> CPUWeight=50 IOWeight=50 MemoryMax=<budget>M`. Records the values in `/run/hps/host-reserve`. Run at every boot by `hps-host-reserve.service` (before `hps-node-init`); safe to run again. Last line `HOST-RESERVE roles=... cpus=... host_cpus=... guest_cpus=... mem_total_mib=... host_mem_mib=... arc_max_mib=... guest_mem_max_mib=...` | 0, 2, 1 (`systemctl` failed) |
| `host-resources` | Read-only: the record, `machine.slice` as systemd and the cgroup hold it, the ARC (`arcstats`), memory, running guests and their memory. The line `GUESTS running=<n> memory_mib=<A> memory_max_mib=<B>`: `memory_mib` is the memory the guests have now (`Used memory` of `virsh dominfo`, what a balloon leaves them; the figure `COMMITTED` and the allocation count) and `memory_max_mib` what they can be given (`Max memory`: the sum of the maximums, the figure the cluster key `host_memory_max_ratio` bounds against the host's guest memory); a guest with disks held in memory adds their MiB to both, and a node whose `dominfo` gives no `Used memory` reads the figure now as the maximum. Through the operator API: `hps-node resources <host>` | 0, 2, 1 |

## Repeating a call

Every script can be run twice with the same arguments and the second run changes
nothing: `image-fetch`, `vm-define`, `vm-start`, `vm-stop` and `vm-undefine`
succeed with a no-op; `vm-image-write` refuses (3) because the disk is no longer
fresh; `vm-seed-write` writes the same seed files again.

## A VM on the provisioning segment (CS-3.12a)

A VM node is the same thing as a metal node: it DHCPs from the IPS, netboots
the audit image and is onboarded, assigned and pinned. For the VM to reach both
the IPS and its own host, the host's boot NIC must be a bridge member (macvtap
cannot carry guest to host traffic). Host key `boot_bridge=<br-name>`
(`^br-[a-z0-9-]{1,12}$`) goes on the kernel command line as `hps.bridge=<name>`;
`hps-net` then writes `08-hps-boot-bridge.netdev` (the bridge, with the boot
NIC's MAC), `11-hps-boot-member.network` (the NIC, `Bridge=`) and moves
`10-hps-boot.network` (DHCP) to the bridge. Without the key nothing changes. The
layout entry `{"cidr": ..., "bridge": "<br-name>", "purpose": "provisioning",
"uplink": "boot"}` names the bridge for workloads; `net-bridge-ensure` checks it
and leaves it alone, apart from the DHCP timeout of a NetworkManager host's stored profile (below). `iscsi-login-test <portal-ip> <iqn>` is the node-side proof
(log in, read 1 MiB, log out, delete the node record; last line
`ISCSI <iqn> <device> <bytes> OK`).

The boot bridge keeps its guests through a boot server outage. On a NetworkManager host (the starter
bundle, `node-manager/bundle/adapter/nixos.sh`) the bridge profile `hps-boot-bridge` holds the host's
address by DHCP, with a lease of one hour. NetworkManager's default is to give up a DHCP transaction
after 45 seconds and fail the activation; with the boot server away for longer than the lease, every
failed activation took the bridge device down and made it again, every 45 seconds, and each time every
guest tap (`vnetN`) fell off the bridge: the guests ran, cut off, and stayed so after the boot server
came back. The profile is now made with `ipv4.dhcp-timeout 2147483647` (infinity; NetworkManager's
documentation: "Set to 2147483647 (MAXINT32) for infinity"), so the activation waits for a lease for as
long as it takes and the bridge and its members stay. A host that has the older profile gets the setting
from `hps-node net-apply <host>`: `net-bridge-ensure` sets it on the stored profile with `nmcli connection
modify` and says so in one line (`boot bridge br-prov: profile hps-boot-bridge: ipv4.dhcp-timeout set to
infinity ...`). It never activates, deactivates or reapplies the profile or the device, because the host
is reached over that bridge: the running device reads the setting at its next activation. The
systemd-networkd form (`hps-net.sh`, the pinned images) makes the bridge as a `.netdev` and has no
activation that can fail: a lease that runs out drops the address, not the bridge, so it has no such fault.
A guest whose tap is off its bridge is an issue (`guest-nic-off-bridge`, `docs/ISSUES.md`) and
`hps-node net-replug <host>` repairs it (`docs/OPERATOR.md`, "A guest cut off from its bridge").

### Emulated switch ports and emulated hardware (scale test)

`vm-define` takes more options. Per-NIC ones follow the `--net` they belong to,
once each, like `--mac`:

| option | meaning |
| --- | --- |
| `--nic-model virtio\|e1000e\|rtl8139` | the NIC model (default `virtio`) |
| `--vlan-pvid <1-4094>` | the NIC's native (untagged) VLAN on a VLAN-aware bridge |
| `--vlan-tagged <v[,v...]>` | its tagged VLANs (distinct, 1-4094, not the pvid) |
| `--disk-bus virtio\|scsi\|sata` | VM level, the bus of every `--disk` (default `virtio`, targets `vda`, `vdb`, ...); `scsi` adds one virtio-scsi controller (targets `sda`, `sdb`, ...); `sata` uses the q35 AHCI controller, one port per disk (`sda`, `sdb`, ...) |
| `--mem-disk <MiB>` | takes the place of a `--disk` (same order, serial and per-disk limits): a disk held in the memory of the host, 64 to 65536 MiB. Made by `vm-start` (one sparse file of exactly the size per disk under `/run/hps/memdisk/<vm>/d<N>/` on the tmpfs that holds `/run/hps`, which must be a tmpfs with the disks free; nothing is mounted; the file is unlinked once QEMU holds it), gone when QEMU ends. Written as a `<disk type='file'>` with cache `writeback`, I/O `threads`, discard `unmap`, and recorded as `<hps:memdisk index= mib=/>`. The default `--mem-hard-limit` counts the disks. Not disk 1 of a `--boot disk` guest (refused: the image would be lost at the first stop). `vm-start` refuses (3) on a host with swap, too little available memory, or a `/run/hps` that is not a tmpfs or has too little free, counts the disks in the memory budget (guest memory + disks), prints one `memory disk` line each, and removes what it made when the start fails; `vm-stop`, `vm-undefine` remove the directories; `vm-status` prints `MEMDISK <vm> <target> <MiB> present\|absent`; `vm-save` refuses such a guest; `host-resources` adds the disks to the memory the guests hold (`docs/WORKLOADS.md` "A disk held in memory") |
| disk serial | every `--disk` gets `<serial>` `<vm>-d<N>` (N = 1-based position in the `--disk` order, so the first disk is `<vm>-d1`), at most 20 characters (the virtio-blk and ATA limit): a longer one keeps its last 20, so the disk number survives. Two disks of one VM with the same serial are refused (3). Single-disk VMs have one too. This is what lets a guest name a disk (and a storage VM its pool and wipes) by `/dev/disk/by-id` instead of `sdX`/`vdX`. How the guest sees it: virtio, `/dev/disk/by-id/virtio-<serial>` (confirmed: udev `60-persistent-storage.rules`, `virtio-$ATTRS{serial}`); sata, `/dev/disk/by-id/ata-<model>_<serial>` (the form `ata-$ID_SERIAL` is confirmed in the same rules; that `ata_id` builds ID_SERIAL as QEMU's model, `QEMU_HARDDISK`, plus the serial is unverified); scsi, `/dev/disk/by-id/scsi-<id>` with the serial in it, for example `scsi-0QEMU_QEMU_HARDDISK_<serial>` or `scsi-SQEMU_QEMU_HARDDISK_<serial>` (unverified, depends on `scsi_id`). Check with `ls -l /dev/disk/by-id` in the guest before relying on a form |
| `--smbios vendor=<v>,product=<p>[,serial=<s>]` | VM level; the guest's SMBIOS system manufacturer, product and serial (`<sysinfo type='smbios'>` and `<smbios mode='sysinfo'/>`). Values: letters, digits, space, `.`, `_`, `-`, first character alphanumeric, at most 63 |

A fabric bridge is a network layout entry with `kind: fabric` (see
`docs/CLUSTER-CONFIG.md`): `net-bridge-ensure` builds it as a bridge with
`vlan_filtering 1`, no member NIC, no address and MTU 9000 (or the entry's
`mtu`), and takes the bridge's own port out of VLAN 1. A tap port on it passes
nothing until it has a VLAN, so `vm-define` refuses (3) a NIC on a bridge that
has `vlan_filtering 1` (read with `ip -d link show dev <bridge>`) and no
`--vlan-pvid`. libvirt configures no VLANs on the tap of a Linux bridge, so
`vm-define` only records them in the domain metadata
(`<hps:nic index='<n>' pvid='<p>' tagged='<a,b>'/>`, part of the definition hash,
so a changed VLAN is a different definition) and `vm-start`, after the guest
runs, reads each NIC's tap (`<target dev=>` in `virsh dumpxml`, the NIC at that
index) and runs, per NIC with VLAN metadata:

    bridge vlan del dev <tap> vid 1          (only while the port is in VLAN 1)
    bridge vlan add dev <tap> vid <pvid> pvid untagged
    bridge vlan add dev <tap> vid <v>        (per tagged VLAN)

A guest with no VLAN options runs no `bridge` command. `bridge` is in iproute2,
which is already on the ctrl-exec script path. A failing `bridge` command makes
`vm-start` exit 1 with the guest left running.

## Assumptions to confirm in the lab

* OVMF firmware: `/run/libvirt/nix-ovmf/edk2-x86_64-code.fd` and
  `edk2-i386-vars.fd` (the files the nixpkgs 26.05 libvirtd module links);
  `HPS_OVMF_CODE` and `HPS_OVMF_VARS` override them.
* The guest's QEMU user (`qemu-libvirtd`) can write the serial log under
  `/var/log/libvirt/qemu/` (libvirt's DAC driver relabels it).
* OVMF's network boot (virtio-net PXE) finds the IPS through the bridge, and
  `systemd-networkd` builds the bridge with the NIC's MAC before the DHCP
  client starts; neither is verified here.
* `virsh`, `qemu-img` and `curl` are on the ctrl-exec script path of the node.
