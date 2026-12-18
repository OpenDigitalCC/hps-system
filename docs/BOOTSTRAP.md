# The bootstrap image and the boot disk

A disk host (a storage host or the DRH) has two layers: a small Debian system on its boot disk or disks, and the
cluster VM above it (`plans/steps-12-14-design.md`, step 13). This document covers the first part of step 13: the
image of that small system, and the layout of the disk it lives on. The tools are `bin/hps-bootstrap build`,
`bootstrap/scripts/boot-disk-layout`, and the inputs in `bootstrap-image/`. Writing the image to a disk and the
slots are "Deployment" and "The slots and the boot menu" below, the units of the layer are "The layer at run time", and
the update of a deployed host is "Updating the image", and the cluster VM the layer starts is "The cluster VM", or the host VMs of a host that has none, "Host VMs".

The image is generic and small: the operating system and its packages, and nothing of HPS. What the layer does it does
from the layer bundle, which the boot server serves at run time and the disk keeps for a cold start ("The layer's
bundle" below). A fix of a layer script is an edit on the boot server and one `hps-node bundle-refresh <host>`, not an
image and not a reboot ("How a script fix reaches a layer host").

Both tools make no network call. They run as root, the build on the boot server and the layout on the disk host.

## The image

What it is
:   One squashfs root image (`rootfs.squashfs`) with its kernel (`vmlinuz`) and initrd (`initrd`) beside it, built
    from a held set of Debian 13 packages by `debootstrap --variant=minbase` and `mksquashfs`. It boots with
    Debian's live-boot, from the boot disk or into RAM from the boot server (the boot parameters belong to the
    deployment part of the step).

What it holds
:   The packages of `bootstrap-image/packages` and what they depend on: the kernel, the initramfs tools and
    live-boot; GRUB for EFI and for BIOS and `efibootmgr`; systemd with networkd and timesyncd, `iproute2`,
    `iputils-arping`, avahi and `libnss-mdns`; `cryptsetup`, clevis, jose, tang, curl, jq, openssl and the full
    perl; podman with crun and netavark; qemu, OVMF, libvirt; the ctrl-exec agent and its common package; the monitoring programs (`ctrl-exec-agent-plugins`, which holds `nagios-check`, and `monitoring-plugins-basic`); and the
    tools of the disk layout (`gdisk`, `dosfstools`, `mdadm`). It holds no sshd and no ZFS: a package of either
    in the set the image would need refuses the build.

What HPS puts into it
:   Nothing of its own: no script, no unit, no allowlist, no perl module, no `hps-conf.sh`, no defaults file.
    `HPS::Bootstrap::Image` copies only the files of `bootstrap-image/overlay`, which are the operating system's
    own configuration: `/etc/fstab` (the mount of the partition the kept bundle is on), `/etc/mdadm/mdadm.conf`
    (assembles the boot pair), the initramfs `modules` (efivarfs), apt's periodic jobs off, and
    `/etc/systemd/timesyncd.conf.d/10-no-fallback.conf` (an empty `FallbackNTP=`, so no public time server is
    asked before `init` names the boot server). These are in the image because the kept bundle lives on a
    partition that the operating system must assemble and mount before any script of the bundle can run. A test
    (`t/520-bootstrap-image.t`) lists the image's files and finds no HPS script, unit or allowlist in it.

How it is wired
:   The units named in `bootstrap-image/units` are enabled (a link in the `.wants` directory of each `WantedBy=`
    of the unit's own `[Install]`; a unit that no package or file of the image provides refuses the build): the
    operating system's own `systemd-network-generator`, `systemd-networkd`, `systemd-networkd-wait-online` and
    `systemd-timesyncd`. The units of `bootstrap-image/masks` (apt's four timer and service units) are masked.
    The package of the agent must leave an `/etc/ctrl-exec-agent/agent.conf`; without it the build is refused (the
    bundle's `init` adds the allowlist and the profile to it at run time). `ctrl-exec-agent.service` is not
    enabled: it has no certificate before the host is paired. The RAM boot's kernel line carries `ip=dhcp`, and
    `systemd-network-generator` turns it into a networkd profile (not verified on a real boot, see "What is not
    established"), so that the boot hook reaches the boot server before the bundle is there. The OVMF paths of
    the bundle's `defaults` are checked against the packages of the image at build time (the file is read from the
    tree, not copied into the image).

Size
:   The same packages as before and fewer files: the image is what the package set makes it. The HPS files were a
    few hundred kilobytes of text before compression; the layer bundle that replaced them is about 240 KB
    (gzip) and travels over the wire. The image's size has not been measured on a real build (not verified).

### The held package set

A held set is one or more directories of `.deb` files, each with a `SHA256SUMS` or a `manifest.json` of schema
`hps-pkgset/1` (what `hps-cnh-publish --index` writes). The default directory is
`<resources>/bootstrap/debs/`; `--debs DIR` names others and may be repeated. Before anything is built:

- every `.deb` is checked against its checksum, a file the checksums do not list and a listed file that is not
  there refuse the build, and so does a held directory with neither kind of checksum file;
- a package of another architecture than `amd64` or `all` refuses it;
- when more than one version of a package is held, the newest is used;
- the Packages index and the Release file that debootstrap needs are written from the files themselves in the
  work directory, so the held directory needs no index of its own.

The closure of the image is worked out from the control data of the files, with no network: the packages of
`bootstrap-image/packages`, every package that is `Essential` or of priority `required`, and the `Depends` and
`Pre-Depends` of each, taking the first held package of an alternative (`a | b`) and a provider for a virtual
name. Version constraints are not evaluated and `Recommends` are not followed. This is a check made before
debootstrap, so that every missing package is named at once. debootstrap is then given every package of the closure in
`--include` (about 310 names, 7 kB), because its own resolver does not follow `Provides` and would leave out the provider
of a virtual name (`perl-openssl-abi-3`, `default-logind`); it fetches nothing but the `file://` repository the build
gives it. After it, the packages installed in the tree (its `var/lib/dpkg/status`) must be exactly the closure, by
name: a difference is refused (exit 3) and named, and nothing is published.

When the held set lacks a package the image needs, the build refuses (exit 3) and names each package with what
needed it:

```
hps-bootstrap: the held package set lacks 2 package(s) the image needs; the build fetches nothing:
  qemu-system-x86 (needed by the package list)
  tang (needed by the package list)
```

### Filling the held set

`hps-bootstrap sync` fills `<resources>/bootstrap/debs/` from the Debian archive, as `hps-starter sync` fills the
starter: on the boot server, as root, through the cluster's proxy, and with every byte checked.

```
hps-bootstrap sync [--proxy http://HOST:PORT] [--mirror URL] [--security-mirror URL] [--release SUITE]
                   [--extra NAME=DIR ...] [--keyring FILE] [--out DIR] [--resources DIR] [--dry-run]
```

Where it fetches from
:   The suites `<release>` and `<release>-updates` on the mirror and `<release>-security` on the security mirror,
    component `main`, architecture `amd64`. The defaults are `trixie`, `https://deb.debian.org/debian` and
    `https://security.debian.org/debian-security`; the cluster keys `bootstrap_debian_release`,
    `bootstrap_debian_mirror` and `bootstrap_debian_security_mirror` name others, and the options override the keys.
    The only way out is the proxy: `--proxy`, else the cluster key `egress_proxy`. With none, and an address that is
    not `file://`, the sync is refused (exit 3). A proxy that refuses is reported with its address and the host it
    was asked for, exit 1. The hosts the proxy is asked for are the two mirrors.
    The defaults are `https://` because the cluster's egress proxy relays CONNECT only: a plain `http://` address
    gets a 405 from it, and the error then says that the proxy does not relay plain http and that an https mirror
    is the answer. An `http://` mirror a site sets is still accepted.

What is verified
:   The signature of each `InRelease`, with `gpgv` against the archive keyring
    (`/usr/share/keyrings/debian-archive-keyring.gpg`, the Debian package `debian-archive-keyring`); the Release it
    yields must name the suite as its `Codename` and must not be past `Valid-Until`. Each `Packages.xz` is checked
    for size and sha256 against that Release, each `.deb` for size and sha256 against the index. A failure of any
    of these refuses the whole sync (exit 3) and the held set stays as it was; the work directory is removed. After
    the files are fetched every `InRelease` is fetched again and must be the one the closure was worked out from: an
    index that changes during a sync refuses it.

What it fetches
:   The newest version of each package, over the three suites, of the closure of an empty system: the packages of
    `bootstrap-image/packages`, every `Essential` and `Priority: required` package, and their `Depends` and
    `Pre-Depends`, by the same function the build uses (`HPS::Bootstrap::Image::closure`), so that what the sync
    fetches is what the build asks for. The boot server's own installed set is not consulted: it holds what the boot
    server needs and not what a machine installed from nothing needs, and it differs from one boot server to the
    next. `debootstrap --download-only` would give the resolver's answer but needs root, a cache of its own and
    leaves no record of the indexes it read; the sync's own resolution reads only the signed indexes and records
    them. A package the indexes lack is named with what needs it, and nothing is fetched.

What is not from the archive
:   `ctrl-exec-agent`, `ctrl-exec-common` and `ctrl-exec-agent-plugins` (named in `bootstrap-image/local-packages`, `NAME DIRECTORY`) and the
    optional extras of the cluster key `bootstrap_extra_packages` (`NAME=DIRECTORY` entries; not in the default list)
    come from sets the boot server holds under `<resources>/DIRECTORY` (the directory itself or a version directory
    below it), the newest `NAME_<version>_<arch>.deb` that the set's `SHA256SUMS`, or `<file>.sha256`, vouches for.
    A vendor's package is not kept in a directory of its own for this: it lives once, under `vendor/<vendor>/` with
    its `.sha256` (`hps-vendor add`, `docs/STORAGE-CONTROLLER.md`), and an extra names it as `NAME=vendor/VENDOR`, for
    example `ssacli=vendor/hpe`. That reference is resolved by the same code as the node's fetch (`HPS::Vendor->find`),
    so the same rules apply: exactly one file matches `NAME-<version>_<arch>.deb` (or `NAME_...`), it has its
    `.sha256`, and its bytes match it. A file with no checksum, or one that does not match, refuses the sync. The
    network is never used for them. An extra is added to the roots
    of the build through `SYNC.json` (`extra_roots`).

What it writes
:   A new set in `<out>/sets/<stamp>/`: the `.deb` files, `SHA256SUMS` and `SYNC.json` (the suites with the `Date`,
    `Valid-Until` and sha256 of each verified Release, the roots, the extras, the counts, the time). A file that the
    `manifest.json` of any published image names and that the new set no longer has (the archive moved on) is copied
    from the set that is live, so a published image can still be built again from it; the build takes the newest
    version of a package, so the older file is kept and not chosen. `<out>/debs` becomes a link to the new set by one
    `rename` of a new link over the old name. When `debs` is still a plain directory it is moved aside once as
    `sets/previous-<stamp>`. The live set and the two before it are kept. The last line is
    `SYNCED <stamp> packages=N fetched=M bytes=B sets/<stamp> kept=K`.

`--dry-run` does everything up to the fetch of the packages, names each package it would fetch with its size and
prints `SYNC-PLAN packages=N fetch=M bytes=B`; it writes nothing outside a work directory that is removed.

Tools
:   Before any fetch, a sync (a dry run too) checks `gpgv`, `curl`, `xz` and the keyring file, and names every one that
    is missing at once, for example `gpgv is not installed on the boot server (Debian package gpgv)`, with exit 4, the
    status the build uses for a missing tool. A missing `gpgv` is never reported as a signature that does not verify.

Admission and audit
:   Like `hps-starter sync`, `sync` is run by an operator on the boot server and is not open to the operator API
    (`ips-admin` allows `hps-starter list` and `verify` only, because a sync fetches). The operator API admits
    `hps-bootstrap sync --dry-run` and no other form of the verb ("Through the operator API"). Its record is `SYNC.json` and
    the output, which names the suites and their dates.

What the boot server image gains
:   `debootstrap` and `squashfs-tools` (the build), and `debian-archive-keyring` (the keyring the sync verifies
    against). The rest it has already: `curl`, `xz-utils` and `dpkg` (`hps-container/Dockerfile`). The sync also needs `gpgv`, which is its own Debian
    package and which `gpg` does not bring.

### The version and the bytes

The version is the first 12 hex digits of the sha256 of the inputs: the name, version, architecture and sha256 of
every package the image holds; the path, content and mode of every file of `bootstrap-image/overlay`; the lists of
`bootstrap-image/`; and the build format (`$HPS::Bootstrap::Image::BUILD_FORMAT`,
raised when a change of the build steps changes what an image holds). The same inputs give the same version, in
any directory, and a changed package, overlay file or list gives another version. A changed script, unit or allowlist of the layer does
not: they are not in the image (`t/520-bootstrap-image.t` holds this). Nothing that depends on
the clock is an input. The version is written into the image as `/etc/hps-bootstrap-release`.

The bytes are made the same by these steps: every file time in the image is `1767225600` (`SOURCE_DATE_EPOCH`
for debootstrap and the initramfs, `-all-time` and `-mkfs-time` for `mksquashfs`, `-reproducible`); the build
runs with `umask 022`, `LC_ALL=C` and `TZ=UTC`; the files a package install leaves with a time or a random value
are removed from the tree (the ldconfig cache, the systemd random seed, logs, the apt lists and caches, the
`*-old` files of dpkg and debconf, `/tmp`, `/run`), and `/etc/machine-id` is empty. The owners the packages gave are kept (`mksquashfs` is not given `-all-root`): `ctrl-exec-agent.service` runs as the user `ctrl-exec-agent`, which reads `/etc/ctrl-exec-agent` by the group the package gave it (`root:ctrl-exec-agent`, `0750`); an image with every file owned by root made the agent exit 78 (`cannot read ... (Permission denied)`) at every start. What the build cannot
control is the packages' own maintainer scripts and the initramfs: a script that writes a time or a random value
in a place not listed gives other bytes for the same version. The build does not hide this:

- `hps-bootstrap build` of a version that is published and verifies prints `built already` and builds nothing;
- `hps-bootstrap build --rebuild-check` builds again and compares the bytes with the published image; other bytes
  are refused (exit 3) with `the build is not reproducible here`, and nothing is published or replaced;
- a build whose version is published with other bytes is refused, not published over it.

The first real build on the boot server is the proof that the steps above are enough. It ran on the lab's boot server on 6 December 2026 and a second build followed (changelog fragments `2026-12-06-bootstrap-keep-failure-log.md`, `2026-12-06-bootstrap-index-last-stanza.md` and `2026-12-06-bootstrap-closure-to-debootstrap.md` record the faults those builds found and the fixes). Layer images built this way were deployed to the test host `bsltest-1` and, on 11 December 2026, to the two SAS disks of the lab's DL360 (`plans/PLAN.md`, "Record, 8 December 2026" and "Record, 10 December 2026").

### What is published

`<resources>/bootstrap/<version>/` (`--out` names another directory):

```
vmlinuz  initrd  rootfs.squashfs  packages.list  manifest.json  SHA256SUMS
```

`packages.list` is every package of the image as `name`, `version`, `architecture` (tab separated), read from the
image's dpkg status, so it is what the image holds and not what was planned. `manifest.json` (schema
`hps-bootstrap/1`) holds the version, the inputs digest, the suite and architecture, the kernel version, the size
and sha256 of the four data files under `files` (the shape the starter package sets use) and every package with
the sha256 of the held file it came from under `packages`. `SHA256SUMS` lists the five other files; the build
writes it last, and publishes the directory by one rename, so a half-written version is never in `<out>`. The
last line the build prints is

```
BOOTSTRAP <version> sha256=<rootfs.squashfs sha256> bootstrap/<version>/ files=6
```

### Running it

```
hps-bootstrap build [--debs DIR ...] [--out DIR] [--tree DIR] [--work DIR] [--dry-run | --rebuild-check]
```

`--dry-run` verifies the held set, works out the closure and the version, names every missing package, and
writes nothing; it needs no root, but checks `debootstrap` and `mksquashfs` up front and names each missing one (exit 4). A real build needs `debootstrap` and `squashfs-tools`
(Debian packages) and runs as root, because debootstrap makes device nodes and mounts `/proc`. The work directory
is `<out>/.work-<pid>`; it is removed at the end, whether the build succeeded or not, and is left in place with a
message when a mount is still under it (never removed through a mount). The published files take the owner of the
`--out` directory, so nothing root-owned is left outside `<out>/<version>/` and what is there is owned by the
caller's account. Exit: 0 done, 1 failed, 2 usage, 3 refused, 4 something named is not there (the held directory,
a tool).
When debootstrap fails, its own log (`debootstrap/debootstrap.log` of the failed tree) is copied to
`<out>/failed-<stamp>.log` before the work directory is removed, and the error names the path.

## The boot disk

The layout is the one of the design ("The boot disk"), on one disk or on a mirrored pair (the ruling of 1 December
2026: where a host has a pair of boot disks they are mirrored). The DL360 has the pair; a storage host with one
boot disk has one.

```datatable
columns: Part | Name | Size | Filesystem | Holds
widths: 1cm | 2.2cm | 2cm | 3cm | X
bold: 1
---
1 | hps-bios | 1 MiB | none | BIOS boot area (the GRUB core under BIOS firmware)
2 | hps-esp | 512 MiB | FAT32 | the EFI system partition: GRUB at the removable path `EFI/BOOT/BOOTX64.EFI`
3 | hps-boot | 8 GiB | ext4 | the two image slots and the GRUB entries (written by deployment and update)
4 | hps-persist | 1 GiB | ext4, label `hps-persist` | `bootstrap.conf`, the Tang keys, the wrapped state key
5 | hps-state | the rest | none: `state-key init` makes the LUKS2 volume | the state volume
```

`bootstrap/scripts/boot-disk-layout` makes it. The disks are named by stable id (`--boot-disk`, once or twice);
the script is given the data disks as well (`--data-disk`, all of them) so that it can refuse a boot disk that is
one of them.

One boot disk
:   The five parts as they are. `STATE_DEVICE` of `bootstrap.conf` is the by-id path of part 5, and
    `hps-persist` is part 4.

A pair
:   Parts 4 and 5 are RAID1 (`mdadm`, metadata 1.2, internal bitmap) as `/dev/md/hps-persist` and
    `/dev/md/hps-state`; `STATE_DEVICE` is `/dev/md/hps-state` and `state-key` opens the LUKS volume on the
    array. Parts 1 to 3 are not mirrored: each disk has its own, identical in size and in what deployment writes
    to them. Both tables have the size of the smaller disk's. The second disk's labels are `HPS-ESP-B` and
    `hps-boot-b`, so that no label names two filesystems. The image's `mdadm.conf` ignores the host name, so the
    arrays assemble on the RAM image and on the disk image alike.

What makes the pair start with either disk absent
:   Each disk holds a complete boot path of its own: its BIOS boot area and its ESP, GRUB installed on it from
    its own ESP and its own `hps-boot` (`grub-install --removable --no-nvram` under EFI, so the firmware finds the
    loader at the fallback path of whichever ESP is present and needs no entry of its own; `--target=i386-pc` onto
    the disk under BIOS), and its own copy of the slots. GRUB on a disk reads that disk's `hps-boot` by its UUID,
    never the other disk's. With one disk gone the other starts the host; `hps-persist` and `hps-state` assemble
    from the one member, degraded, and the mirror is rebuilt when a disk is added back. Both an ESP and a BIOS boot
    area are made on every disk, so a disk starts under either firmware kind; the loader of the firmware found
    (`--firmware auto` reads `/sys/firmware/efi`) is installed. The slots on the second disk are the deployment
    part's to write: this script makes the filesystem, the loader and no `grub.cfg`.

What it refuses (exit 3), before any command runs, for every disk
:   A name that is not a whole disk under `/dev/disk/by-id/` (`sda`, a path outside by-id, a partition, a name that
    is not there); the same disk twice, or one disk under two ids; a boot disk that is a data disk, by id or by
    device; a device that is not a whole disk or is read-only; a disk with a mount point or swap on it or on what is
    on it; a disk too small to leave the state part its minimum (`--min-state`, 16 GiB); a pool label
    (`zfs_member`) anywhere on the disk, with or without the flag; and a disk that holds a partition table or a
    signature (a filesystem, RAID or LUKS header). The script cannot tell its own table from another, so any
    table counts as one it did not write: a boot disk is laid out once, and `--first-deployment`, the operator's
    word that these disks may lose what they hold, is what permits the wipe. With the flag the plan wipes the
    signatures of each part, then of the disk, then the table, in that order. A missing tool is exit 4.

A host that is deployed again
:   A RAM boot of a deployed host assembles its arrays and mounts its `hps-persist` at `/hps-persist` (the image's
    `fstab`), so its boot disks are in use. That one mount is the layout's own: with `--first-deployment` the plan
    begins with `umount /hps-persist`, then wipes the signatures of each array on the boot disks and stops it
    (`md_stop`: `mdadm --stop` after `udevadm settle`, tried up to ten times a second apart, because udev opens an
    array again just after its wipe), each array once, and goes on as for any disk that holds something. Without the flag the
    refusal names it. Any other mount, or swap, is refused whatever the flags. The certificate and the
    trusted-dispatcher map are not lost: the deployment writes them to the new `hps-persist` from
    `/etc/ctrl-exec-agent`, where the RAM boot's pairing put them.

What it never does
:   Touch a disk that is not named by `--boot-disk`: every device in the plan is a boot disk, one of its
    partitions or one of the two array names (a test reads the plan and fails on any other path).

Two steps of the plan are functions of the script and not tools. `rereadpt <disk>` makes the kernel read the new table: it settles udev,
calls `blockdev --rereadpt`, and while the kernel answers busy (udev still holds the disk after the wipe and the new table; the
first deployment on the lab failed there with `BLKRRPART: Device or resource busy`) it waits 1 s and tries again, ten times at most
(`HPS_LAYOUT_REREAD_TRIES`, `HPS_LAYOUT_REREAD_PAUSE`), then fails the step and says that something holds the disk open.
`check_esp_loader <mount>` runs after `grub-install` and before the ESP is unmounted: `EFI/BOOT/BOOTX64.EFI` must be there and not empty,
or the step fails, so a deployment that left no loader on an ESP stops there and does not report done.

`--dry-run` runs every check, prints every command as `+ <command>`, then the summary lines, then
`DRY-RUN nothing was changed`, and changes nothing. A run without it prints the same lines and runs each command in
order, stopping at the first that fails (exit 1) with its step number and the disks it may have begun. The summary
is what the deployment part reads:

```
LAYOUT mode=mirror firmware=efi boot_disks=<id>,<id>
LAYOUT boot_partitions=<path>,<path>      the hps-boot parts, to write the image slots to
LAYOUT esp_partitions=<path>,<path>
LAYOUT persist_device=<path> persist_label=hps-persist
LAYOUT state_device=<path>                STATE_DEVICE of bootstrap.conf
```

## The slots and the boot menu

`bootstrap-slot-write` writes a published image (`bootstrap/<version>/`) into a slot of every boot partition, so that
either disk of a pair starts the host alone. Each of the three big files is checked against `manifest.json` before
anything is written, and again from the disk after it is written and the partition has been unmounted and mounted
again. A slot is built as `slots/<N>.new`, and the old slot of that number is kept until the new one has verified.
`grub/grub.cfg` is written for the slots present, with one entry per slot and a selection block that is the same on
every partition:

- `saved_entry` is the default. A first deployment sets it (`--default`).
- An update names the new slot as `next_entry` for one boot (`--oneshot`). `grub.cfg` clears `next_entry` before it
  boots and falls back to `saved_entry`, so an image that never reaches `--set-default` is not started a second time:
  the next power cycle starts the previous slot. `--oneshot` (and `--arm`, for a slot that is written already) also records
  `trial` (the slot started once and not yet confirmed) and `previous` (the slot that was the default); `--confirm N` and
  `--set-default N` make N the default and clear `trial`; `--default` clears both ("Updating the image").
- The kernel line is `boot=live live-media=/dev/disk/by-label/<label> live-media-path=/slots/<N> hps.mac= hps.ips=
  hps.bridge= hps.bundle=kept systemd.run=/hps-persist/hps/bootstrap.sh systemd.run_success_action=none
  systemd.run_failure_action=none systemd.wants=kernel-command-line.service console=tty0 console=<port>,115200n8`. The console
  words are the RAM boot's: the screen and one serial port, `ttyS0` unless the deployment names another (`--console`, else the host key
  `boot_console`, written as `BOOT_CONSOLE` of `bootstrap.conf`), and GRUB's own menu is on the same serial port. Until 7 December 2026 the
  line had no `console=` word when none was asked for, and a deployed host showed nothing on the serial console after `EFI stub: Loaded
  initrd` (lab job 41). The `hps.` parameters are where every
  node script looks for them (they are read from `/proc/cmdline`). The last four words before `console=` are the disk
  boot's hook ("The disk boot"): they hold no space and no quote, so GRUB needs no quoting for them.

## Updating the image

A deployed disk host gets a new image with `hps-bootstrap update <host>`, without the wipe of `--first-deployment`: the partition
table, the state volume (`hps-state`), the wrapped key and `hps-persist` (but the slot and menu files on `hps-boot`) are not touched,
and so is the slot that runs. Until 8 December 2026 the only way to a new image was a first deployment again.

```
hps-bootstrap update <host> [--image VERSION] [--dry-run] [--apply]
hps-bootstrap update <host> --rollback [--dry-run] [--apply]
```

The verb runs the node script `bootstrap-update` (allowlisted, profile `bootstrap`) on a registered host of TYPE BSL, with the boot
server's URL of the newest published image, or of `--image`. Without `--apply` it is a dry run: the host runs every check, fetches the
image into RAM and checks it against its manifest, prints `UPDATE ... dry-run` and `DRY-RUN nothing was changed`, and writes nothing.
`--dry-run` says so in words; the two together are a usage error.

What the host decides. The slots are the two image slots of "The slots and the boot menu". The running slot is the
`live-media-path=/slots/N` of the kernel line, and the target is the other one. The default is `saved_entry` of
`grub/grubenv`. The update writes the target on every boot partition, checked before and after as `bootstrap-slot-write` does
for a deployment. The running slot's files are not opened for writing. A partition that the host holds mounted read-only (live-boot's
medium on a disk boot) is remounted read-write for the write and read-only after it, because the kernel refuses a second read-write
mount of a device that is mounted read-only.

The refusals, each one line (`refused: ...`, exit 3), each before anything is written:

```datatable
columns: Refused | Said as
widths: 5cm | X
bold: 1
---
A host that runs from RAM | `this host runs from RAM (a RAM boot of the image), not from its own disks`
A host with no deployment | `this host holds no deployment: no bootstrap.conf ...` (or no partition labelled `hps-boot`)
A held record it cannot read | `the kept layer bundle cannot be read`, `bootstrap.conf cannot be read`, `the boot record of <partition> cannot be read` (no `grubenv`, a `saved_entry` that is not a slot, no free-space reading), and `the boot partitions disagree about the default`
The running image | `image <version> is the running one (slot N)`
A running slot that is not the default | `the running slot N is not the default (slotM is)`: a slot on trial, or a host started from the other menu entry; the default is the one slot to fall back to and is not overwritten
A slot partition too small | `the slot partition <device> has N MiB free and the image needs M MiB: too small` (the three files and a margin of 8 MiB, because the old file of the slot stays until the new one has verified)
A checksum that does not match | `<file> has sha256 <got>, the manifest says <want>: nothing was written`, for each of `vmlinuz`, `initrd` and `rootfs.squashfs`, and a manifest that is not `hps-bootstrap/1` or names another version than the URL
```

Not a refusal of the host: a boot server that holds no such image (`bootstrap/<version> is not published`, exit 4), a registered host that is not
TYPE BSL (exit 3), and the rule below.

The one-shot entry, the trial and the fall back. The update leaves `grub/grubenv` of each partition with
`next_entry=slot<T>`, `trial=slot<T>` and `previous=slot<R>` (the slot that was the default), and `saved_entry` unchanged. At the next
boot `grub.cfg`'s selection block starts the target once and clears `next_entry` before it boots. This is the whole of the fall back:
a power cycle starts `saved_entry`, the previous slot, whatever the new image did, with no one asked and no counter. `trial` is a record,
not a switch: it stays until a boot confirms it.

The mark of a good boot. Nothing marked one before this update. The simplest form of the design's "when the new image reaches
multi-user state and passes its health check" that this code can honour is this: at the end of the layer's `init` on a boot from the
host's own disks (`init local`, started by the kept `bootstrap.sh`), after every step of it has succeeded and none has failed,
`init` runs `bootstrap-trial-confirm`. If the slot that runs is the slot named by `trial`, it becomes `saved_entry` on every boot partition
(`bootstrap-slot-write --confirm N`), `trial` is cleared, and the slot that was the default is recorded as `previous`. Where the trial is
another slot, or empty, nothing is written. The units that `init` starts with `--no-block` (the state volume, the boot server container,
the bridges) are not waited for, and no health check of the boot server or of the machines of the cluster is part of the mark: the mark is
"init finished without a failed step". An image whose `init` fails, or that does not boot, is not confirmed, and the next power
cycle returns to the previous slot. `bootstrap-trial-confirm` is not allowlisted: the boot server cannot call it.

A repeated update with the same image. When the target slot already holds the image on every boot partition and each of its three files
matches the manifest, nothing is written: the menu is armed again (`bootstrap-slot-write --arm N`, the same three variables), so the
end state is the same. After a trial that fell back (the one shot spent, `trial` still on record) the repeat starts the new slot once
more. A slot with a damaged copy is written again.

Rolling back. `hps-bootstrap update <host> --rollback --apply` makes `previous` the default (`bootstrap-slot-write --set-default`, which
clears `next_entry` and `trial` and records the slot it replaced as `previous`). It takes effect at the next start: the running slot keeps
running, and until the host has restarted an update is refused (the running slot is not the default). The previous slot exists only until
the next update writes it: an update after a confirmed one writes the other slot, which is the previous one. A rollback with no
`previous` on record, or whose slot is not on a partition, is refused.

```
hps-bootstrap update bsl1                        # the dry run: every check, the image fetched and checked, nothing written
hps-bootstrap update bsl1 --apply                # the slot that is not running, written; the menu armed
hps-bootstrap disk-show bsl1                     # the slots: running, default, on trial, image of each
# restart the host from its disk: it starts the new slot once; init confirms it when it has finished.
# Remotely: hps-node power-off bsl1 --restart (orderly, returns before the host goes down, not marked powered off)
hps-bootstrap update bsl1 --rollback --apply     # the previous slot is the default again
```

The holder. An update refuses to name the host that holds the running boot server, and updates the standby first
(`plans/steps-12-14-design.md`, "An update"). The holder is the host the cluster key `ips_active_host` names (the boot server writes it at its
start). `hps-bootstrap update HOST --apply` (and `--rollback --apply`) is refused (exit 3) for that host while at least one other state target exists
(a paired host of type BSL that is not the holder); the line says to update the warm instances first and then move the boot server
(`hps-bootstrap ips-float OTHER --move --apply`, "The planned move") before the holder is updated. A cluster with one layer host is not refused, a dry run
is not refused, and `--force-holder` overrides the rule. `HPS::Bootstrap::Deploy::refuse_holder` is the one place where the refusal is made. The order
is: update every warm instance (one host at a time), move the boot server to one of them, update the old holder. `t/522-bootstrap-update-verb.t`.

The operator API admits `update` ("Through the operator API").

## Through the operator API

A boot server that is not the developer's machine is managed through its operator API (`docs/OPERATOR.md`): `hps-bootstrap` and `hps-bootstrap-ips-op-input` are
tools of the `ips-admin` gate (`ips-admin/ips-admin-exec`), so `hps-op --cred FILE hps-bootstrap ips-status bsl-001` and `lab-op hps-bootstrap disk-show bsl-001` reach the
verb on the boot server that serves the API.

- **Admitted.** `deploy`, `update`, `disk-show`, `state-key`, `key-server`, `cluster-vm`, `host-vm-add`, `host-vm-change`, `host-vm-remove`, `host-vm-start`, `host-vm-stop`,
  `host-vm-resume`, `host-vm-list`, `ips-net`, `ips-image`, `ips-seed`, `ips-resources`, `ips-status`, `ips-log`, `ips-op`, `ips-float`, `ips-state-target`, `image-list`, `image-prune`, `image-export`, `image-import`,
  `build --dry-run` and `build --rebuild-check`, and `sync --dry-run`.
- **Refused, with a line that says why.** `ips-standdown` (it is run in the container of the old boot server, on its own machine), a `build` that is not a dry run or a rebuild check and a
  `sync` that is not a dry run (long and heavy: run them on the boot server), `ips-op --input` through the plain tool (its form is `hps-bootstrap-ips-op-input`, below), and every other word as a verb.
- **Options.** A verb takes the options of its own usage, by exact name; an abbreviation or another option is refused. An option that names a path on the boot server is refused
  with a line that names it: `--debs`, `--tree`, `--out`, `--work`, `--resources`, `--keyring`, `--extra` and `--ips-image-archive`.
- **Arguments.** The token rule of the gate (1 to 256 characters of `A-Z a-z 0-9 _ . , : = @ + -`, no `..`, at most 64 arguments), an IPv4 CIDR as the one `/`, and a key server URL of the exact form
  `http://<IPv4>[:port]` or `http://<name>.local[:port]` as the value after `deploy --key-server` and as each word after `state-key HOST servers`, and nowhere else. The words after `ips-op HOST VERB` are
  the verb's own and are held to the rule of `ips-op` (a token or an IPv4 CIDR), then to the gate of the container.
- **While the state is frozen** (`docs/STATE.md`, "The freeze") only the reads and the dry runs are open: `disk-show`, `image-list`, `ips-status`, `ips-log`, `host-vm-list`, `state-key HOST check` and `status`,
  `key-server HOST status`, `build --dry-run` and `--rebuild-check`, `sync --dry-run`, each verb that is a dry run unless `--apply` when `--apply` is not given, and `ips-op HOST VERB ...` when `VERB ...` is open
  on a frozen gate (so `ips-op HOST hps-state thaw` and the reads are, and a write to the container's cluster is not). Every other call is refused with the freeze line and nothing runs.
  `hps-bootstrap-ips-op-input` is never open while frozen.
- **Identity.** The caller's name the operator API gives the gate (`ENVEXEC_CALLER_NAME`) reaches `hps-bootstrap` unchanged, and the audit line of the gate (tag `ips-admin`) carries the tool, the arguments and `caller=<name>`.
- **`ips-op --input`.** `hps-bootstrap-ips-op-input HOST VERB [ARG ...]` is the input form: the gate declares it `input=raw`, puts `--input` after the host, allows `hps-workload-define`, `hps-issues-input` and
  `hps-cluster-config-apply` as `VERB`, and the run's input is the standard input of `hps-bootstrap ips-op HOST --input VERB ...`, which sends it on as described in "Operator verbs in the container"
  (`hps-op --cred FILE --input hps-bootstrap-ips-op-input bsl-001 hps-workload-define w1 < w1.json`). The three verbs that stay closed in that section stay closed here, and so does the tool itself as the verb.

Tests: `scripts/tests/test_p3_406_operator_api_batch3b_args.bats` (the arguments through the real filter), `scripts/tests/test_bsl4_16_freeze_gate.bats` (the frozen state), `scripts/tests/test_p3_190_ips_admin_wrappers.bats` and `scripts/tests/test_p3_192_ips_agent_bring_up.bats` (the wrappers and the allowlist).

## Listing and pruning the held images

A boot server keeps every image it has built under `<resources>/bootstrap/<id>/` (12 hex digits, about 541 MB each), the held package sets under
`bootstrap/sets/<stamp>/` with the link `bootstrap/debs` to one of them, and the logs of failed builds as `bootstrap/failed-<stamp>.log`.
`hps-bootstrap build` adds an image and removes none. Two verbs show and trim them, on the model of `hps-pins list` and `hps-pins prune`.

```
hps-bootstrap image-list [--json]
hps-bootstrap image-prune [--keep N] [--apply]    # a dry run unless --apply
```

Why an image is kept. `image-list` gives each image one or more of these:

- `current`: the image a new `hps-bootstrap deploy` or `update` uses, found by the rule of `HPS::Bootstrap::Deploy::published` (the newest `manifest.json`, then the highest id).
- `host HOST slot N`: the registry names it as the image slot N of the layer host HOST held when `disk-show` last read it (running or standby; a slot that is not
  running is kept because the next rollback or update starts from it).
- `host HOST bootstrap_version`: a host record that pins the image the host is served (`hps-onboard deploy-boot --version`).
- `newest`: no reference names it, and it is among the newest N unreferenced images (N is 1; `image-prune --keep N` changes it).
- `unreferenced`: none of the above. Only these are removed.

Where a host's image is known. The registry did not record which image a host's slots hold; only the host knows, and `disk-show` reads it. The key
`bootstrap_slots` on the record of a layer host (TYPE `BSL`; `docs/REGISTRY-KEYS.md`) holds the image ids found in each slot with the time of the reading.
`hps-bootstrap disk-show HOST` writes it from the `slots` section when a boot partition was read. An applied `deploy` or `update` removes it, because either can
write a slot; a rollback changes no image and keeps it. The record is as old as `read_at`: a host that was updated from another boot server is not seen.

What `image-prune` does.

- Removes the `unreferenced` images beyond the newest N unreferenced (`--keep`, default 1), by the exact path `bootstrap/<id>` and only for an id of 12 hex
  digits that is a directory of its own (a link, `.work-*` and any other name are never touched).
- Removes `failed-*.log` files older than 14 days.
- Prints each kept item with its reason, each removal with its size, and the total freed; `--apply` removes, and writes one `HPS-EVENT` line (kind `boot`, subject `bootstrap-image`).
- Never removes `current`, an image a host's slot record names or a host's `bootstrap_version`.
- Never removes a package set. The `manifest.json` of an image records the digest of its inputs and no set, and `hps-bootstrap build --rebuild-check` needs the held
  set of those inputs, so no set can be shown to be unneeded by the images that stay. `hps-bootstrap sync` already keeps the live set and the two before it.
- Is refused (exit 3), before anything is removed, when a layer host has no slot record (the message names every such host and the `hps-bootstrap disk-show HOST` to run;
  a host that was never deployed and runs from RAM reads no boot partition, so it stays without a record until it is deployed or removed from the registry) and when no
  image is published. A bad `--keep` is exit 2.

The test is `t/575-bootstrap-image-prune.t`. An image placed by `image-import` ("A boot server that receives everything by carry-in") is listed and pruned as any other. Its files are
hard links to the files of the set `packages/bsl-image/<id>/` where the filesystem allows, so removing `bootstrap/<id>` removes names and not bytes: the set stays whole and verifies
against its `manifest.json`, and `image-import` puts the image back from it. `image-prune` never removes a set, whatever links it holds.

## A boot server that receives everything by carry-in

An inner boot server in a container host (`docs/CONTAINER-HOST.md`) is fed by carry-in only: `hps-node carry-in` brings it code and package sets, and no `hps-bootstrap build` or
`hps-cnh-publish` runs there. It then holds no published layer image (`<resources>/bootstrap/<12 hex>/` with `vmlinuz`, `initrd`, `rootfs.squashfs`, `packages.list`, `manifest.json` and
`SHA256SUMS`) and no boot server container archive (`<resources>/packages/cnh/hps-container-<id>.tar` with `hps-container-<id>.tar.sha256`), which `deploy`, `update` and `ips-image` need.
The scripts of the container host are in a node image and cannot change, so both travel as ordinary package sets, and the code of the inner boot server puts them in place.

Verb | Where | Does
:--- | :--- | :---
`hps-bootstrap image-export [--image VERSION] [--archive ID] [--apply]` | the boot server that holds them | makes the set `packages/bsl-image/<VERSION>/` from the published image (default the newest) and the set `packages/ips-image/<ID>/` from the container archive and its `.sha256` (default the newest), each with the `manifest.json` (`hps-pkgset/1`) that `HPS::CnhPublish::index_dir` writes, the code of `hps-cnh-publish --index`
`hps-bootstrap image-import [--apply]` | the inner boot server | finds the sets `packages/bsl-image/*` and `packages/ips-image/*`, checks them, and puts `bootstrap/<VERSION>/` and `packages/cnh/hps-container-<ID>.tar` with its `.sha256` in place

The sets.

- `packages/bsl-image/<VERSION>/` holds `vmlinuz`, `initrd`, `rootfs.squashfs`, `packages.list`, `SHA256SUMS` and `image-manifest.json`, which is the `manifest.json` of the image. A set's `manifest.json` is the record of the
  set itself, so the image's own travels under another name and is `manifest.json` again in `bootstrap/<VERSION>/`. `<VERSION>` is the 12 hex digits of the image.
- `packages/ips-image/<ID>/` holds `hps-container-<ID>.tar` and `hps-container-<ID>.tar.sha256`. `<ID>` is the hex id of the archive, at most 32 digits (the length a set version can have).
- Each file keeps its name. `index_dir` renames an encoded epoch and a tilde and refuses a character outside `a-z A-Z 0-9 _ . + -`; the export tests every name against that rule before it writes and refuses (exit 3) a name
  that `index_dir` would change.
- Files are hard links to the originals where the filesystem allows, and copies (mode 0644) where it does not, so a set costs no space beside its image.

`image-export`. A dry run unless `--apply`. It reads and hashes the sources (the image against its `SHA256SUMS` and its `manifest.json`, the archive against its `.sha256`), prints each set with its files and bytes, and
writes nothing. It prints the two tokens to carry, `bsl-image:<VERSION>` and `ips-image:<ID>`, and the command that carries them. A set that is there and holds the same bytes is `unchanged`; a set that differs, or holds
a file that is not part of the image, is refused (exit 3), and no set is replaced. No published image or archive is exit 4; a bad `--image` or `--archive` is exit 2.

`image-import`. A dry run unless `--apply`. For each set it reads `manifest.json` and checks every file against it with `HPS::Starter`'s `check_files` (the checker `hps-cnh-publish --package` uses), that the set holds no file the
manifest does not record, that the image verifies against its own `image-manifest.json` and `SHA256SUMS` (and that its version is the set's), and that the archive's sha256 is the one its `.sha256` holds. A set that does not
verify refuses the whole run (exit 3) before anything is placed. It then puts the image in place: the files are hard linked or copied into `bootstrap/.import-<VERSION>-<pid>/`, a copy is read back against `SHA256SUMS`, and the
directory is renamed to `bootstrap/<VERSION>/`, so a published image is always complete. The archive goes to `packages/cnh/` under a temporary name and is renamed, the `.sha256` last (the archive is published when both are
there). A version in place with equal content is `unchanged`; one that differs is refused (exit 3) and never replaced. No set is exit 4. The imported image appears in `image-list` as any other, and `ips-image HOST` finds the archive.

The sequence.

1. On the boot server that holds the image and the archive: `hps-bootstrap image-export` (a dry run: the sets, their files and bytes, and the two tokens), then `hps-bootstrap image-export --apply`.
2. On the same boot server: `hps-cnh-publish --code-only --package bsl-image:<VERSION> --package ips-image:<ID>` (the tokens of step 1), which verifies each set against its `manifest.json` and lists the files.
3. `hps-node carry-in <cnh> --package bsl-image:<VERSION> --package ips-image:<ID>` (`--dry-run` first). The files land under `srv/hps-resources/packages/bsl-image/<VERSION>/` and `srv/hps-resources/packages/ips-image/<ID>/` on the container host, which is the inner boot server's `<resources>/packages/`.
4. On the inner boot server: `hps-bootstrap image-import` (a dry run), then `hps-bootstrap image-import --apply`. Through the operator API of the inner boot server these are `hps-bootstrap image-import` and `hps-bootstrap image-import --apply` ("Through the operator API").
5. `hps-bootstrap image-list` shows the image, and `hps-bootstrap deploy`, `update` and `ips-image` use it and the archive as they use their own.

The sets stay in `packages/` after step 4 and are never pruned (`hps-cnh-publish --prune` and `image-prune` never remove a package set). Tests: `t/590-bootstrap-image-sets.t` (the export, the import, the refusals,
hard links and copies, the prune that leaves the set whole), `t/520-bootstrap-image.t` (the verb list).

## bootstrap.conf

`bootstrap.conf` is on `hps-persist` (mounted at `/hps-persist`). It is parsed and never executed: each line is blank,
a comment, or `NAME=value` with a plain value (letters, digits and `_ . / : @ % + , -` and spaces, optionally in
double quotes); a name set twice and any other line are errors. `bootstrap-deploy` writes it; names a script does
not use are ignored, because one file carries the settings of every script of the layer.

Name | Used by | Meaning
:--- | :--- | :---
`STATE_DEVICE`, `STATE_NAME`, `STATE_MOUNT` | `state-key` | the state volume's device (part 5, or `/dev/md/hps-state`), its mapper name and its mount point (default `/var/lib/hps-ips`)
`KEY_SERVERS`, `KEY_THRESHOLD`, `RETRY_SECONDS`, `RECOVERY_LABEL` | `state-key` | the Tang servers (`hps-bootstrap deploy --key-server`) and the number needed, the retry time, the label of the recovery device
`IPS_ADDRESS` | timesync, `bootstrap-ips-prepare` | the boot server's address: the layer's own boot server answers on it (and a layer that does not hold the boot server asks it). It is where the layer reaches its boot server and is not changed by `ips-net`
`IPS_BRIDGE` | `layer-network`, `bootstrap-ips-prepare` | the bridge the container's address is put on and the DHCP guard probes (default `BOOT_BRIDGE`); another name is made with no port. Set by `hps-bootstrap ips-net`
`IPS_CONTAINER_ADDRESS` | `bootstrap-ips-prepare` | the container's address, `a.b.c.d/p` (default `IPS_ADDRESS` with the prefix of `HOST_ADDRESS`). Set by `hps-bootstrap ips-net`
`HOST_ADDRESS` | `layer-network` | the layer's own address with its prefix, `a.b.c.d/p`, p from 8 to 30
`HOST_GATEWAY` | `layer-network` | the default route (optional)
`HOST_NAME` | `layer-network`, `bootstrap-ips-prepare`, `hps-ips-float` | the host name (one label). `bootstrap-ips-prepare` writes it as `HOST` into `ips.env`; it is the name in the beacon and the value of the registry key `ips_active_host`
`BOOT_NIC_MAC` | `layer-network` | the MAC of the boot NIC, lower case: the NIC is found by it and not by a name that can change
`BOOT_BRIDGE` | `layer-network`, `bootstrap-slot-write` | the bridge on the boot NIC (default `br-prov`)
`BOOT_CONSOLE` | `bootstrap-slot-write` | `ttyS0` to `ttyS3`, put on the kernel line
`KVM_NESTED` | `layer-init` | `yes` (default) or `no`: nested virtualisation for the machines of the base, which run machines of their own
`IPS_IMAGE`, `IPS_IMAGE_ARCHIVE`, `IPS_IMAGE_SHA256` | `bootstrap-ips-prepare` | the boot server's container image, the archive of it on `hps-persist`, and the archive's sha256. Written by `bootstrap-deploy --ips-image-archive` or by `hps-bootstrap ips-image`; `init` starts `hps-ips.service` only when `IPS_IMAGE` is set
`IPS_OP` | `ips-op`, `ips-status` | `yes` or `no`: whether `hps-bootstrap ips-op` may run an operator verb in the container. Not set: allowed only for a cluster made by `ips-seed --new-cluster`. Set by `hps-bootstrap ips-net HOST --allow-op` or `--deny-op` ("Operator verbs in the container")
`IPS_FLOAT` | `init`, `hps-ips-float`, `ips-float` | `on` or `off` (default `off`): whether the float daemon owns the start of `hps-ips.service` on this host. Off: the daemon beacons and reports and `init` starts the unit as it always did. On: `init` does not start the unit and the daemon decides when it runs ("The floating boot server"). Set by `hps-bootstrap ips-float HOST --enable` or `--disable`
`KEY_SERVER` | `init`, `key-server-setup` | `yes` when the host is a Tang key server: `init` runs `key-server-setup` again from it at every start from the host's own disks. Set by `hps-bootstrap key-server HOST setup`
`KEY_SERVER_PORT` | `init`, `key-server-setup` | the key server's port, a whole number; read with `KEY_SERVER`
`KEY_SERVER_KEEP_PORT` | `init`, `key-server-setup` | the kept port of a move in progress (`setup --port N --keep-port M`); removed by the next `setup --port N`
`IPS_FLOAT_RANK` | `hps-ips-float` | the host's rank in the beacon, a whole number (default 100; the verb takes 1 to 999); the lower rank is the one chosen first at a takeover ("The floating boot server"). Set by `hps-bootstrap ips-float HOST --rank N`
`CLUSTER_VM_REGISTRY_MAC`, `CLUSTER_VM_NIC_MAC`, `CLUSTER_VM_MEMORY_MIB`, `CLUSTER_VM_VCPUS`, `CLUSTER_VM_BRIDGE`, `CLUSTER_VM_DISKS` | `cluster-vm-ensure`, `bootstrap-cluster-vm`, `init` | the cluster VM: its MAC (as the registry holds it and as the NIC has it), memory in MiB, vcpus, bridge (default `BOOT_BRIDGE`) and whole disks by stable id, comma separated, in the order the VM sees them. Written by `hps-bootstrap cluster-vm`; `init` starts `hps-cluster-vm.service` only when `CLUSTER_VM_NIC_MAC` is set ("The cluster VM")

The host VMs are not in `bootstrap.conf`. Each has a file `host-vms/NAME.conf` on `hps-persist`, in the same format, with `HOST_VM_NAME`, `HOST_VM_ORDER`, `HOST_VM_REGISTRY_MAC`, `HOST_VM_NIC_MAC`, `HOST_VM_MEMORY_MIB`, `HOST_VM_VCPUS`, `HOST_VM_BRIDGES` and `HOST_VM_DISKS` (used by `host-vm-ensure`, `bootstrap-host-vm`, `host-vm-status` and `init`; written by `hps-bootstrap host-vm-add`; "Host VMs").

What persists besides `bootstrap.conf`: `network_layout` (the cluster key of that name, kept exactly as the cluster
holds it, the one JSON object `net-bridge-ensure` reads and not a second format), the IPS image archive, the Tang
keys and the wrapped state key (`docs/STATE-KEYS.md`). The boot server's own data is on the state volume. Everything
else of the layer is the image and is replaced by an update.

## Deployment

A host is deployed once, from a RAM boot of the same image. The NixOS base lacks `sgdisk`, `mkfs.vfat` and
`grub-install` (it has `mdadm`), so the honest way to lay out and write the boot disks is to run the Debian image
that carries them from RAM. `ipxe_boot_debian` (`lib/functions.d/debian-boot-functions.sh`) is the smallest part of a
Debian network booter that does this: it serves the stage 1 files of a published image to one named host and
installs nothing. The IPS web server serves `<resources>/bootstrap/` at `/bootstrap/` and denies `debs/`, `sets/`
and dot files.

1. On the boot server: `hps-bootstrap sync`, then `hps-bootstrap build`. The image is published as
   `bootstrap/<version>/`.
2. Register the host: `hps-onboard add <mac> --type BSL,BASE --hostname <name> --ip <address>` (the one host that
   carries the base's machines) or `--type BSL` (a layer that holds no machines). `add` also sets the host key `deploy_pending=true`: a layer host that is added and not deployed
   yet is answered with the hold script ("<name> is a layer host that is not deployed yet; waiting for its deployment", asking again every `hold_retry_seconds`), never with its blank disk,
   until `deploy-boot` sets the deployment boot; `hps-onboard deploy-boot <host> --off` removes the key and the host then boots from its disk. A layer host that already runs from its disk and is added
   by hand (nothing to deploy) needs `deploy-boot <host> --off` once; a layer host added before the key existed has no key and boots from its disk as before. `hps-onboard deploy-boot <host>` makes the host's next network boot the bootstrap image: it sets the host key
   `RESCUE=true` (the boot server answers a rescue host with the network boot of its OS whatever its state is) and
   `os_id` `x86_64:debian:13`, which `ipxe_network_boot` routes to `ipxe_boot_debian` without an OS record: the image is
   published under `bootstrap/<version>/`, it is not an OS of the OS registry, so a host with RESCUE and exactly that
   `os_id` is the deployment boot, and any other host with no OS to boot is refused with a message naming it. `deploy-boot <host> --version <12 hex digits>` (the host key `bootstrap_version`)
   names the image; without it the newest published one (by the date of its `manifest.json`) is booted.
3. Open the host's pairing window: `hps-onboard pair-open <host>` (60 to 600 seconds, `--seconds N`). A host registered by hand
   with `hps-onboard add` answers `no_window` to its agent's pairing until a window is open, and the deployment cannot
   reach it. Then start the host from the network. It RAM-boots the image, `hps-agent-pair.service` requests the pairing (see "The agent at the RAM boot"), and the host answers
   `hps-run.sh --ping`. If the window ended first, open it again; the image asks again by itself (`bootstrap-agent` repeats a
   refused pairing every 30 s for 15 minutes), so the host pairs as soon as a window is open in that time. A window is never longer
   than 600 seconds (a limit that stays); the cluster launch (step 11) opens another one before each ends.
4. Dry run: `hps-bootstrap deploy --host <name> --boot-disk <id> [--boot-disk <id>] [--data-disk <id> ...]
   --host-address <a.b.c.d/p> --boot-nic-mac <mac> [--key-server http://<name>.local ...]`. The disks are named by stable id (`/dev/disk/by-id/...`); a data
   disk is every disk of the host that is not a boot disk, and is never touched. For a two-disk host with one data
   disk:

   ```
   hps-bootstrap deploy --host bsl1 --boot-disk ata-DISK_A --boot-disk ata-DISK_B --data-disk ata-DISK_C \
       --host-address 192.0.2.10/24 --boot-nic-mac aa:bb:cc:dd:ee:01 --first-deployment
   + fetch http://192.0.2.5/bootstrap/0123456789ab/manifest.json
   + boot-disk-layout --boot-disk ata-DISK_A --boot-disk ata-DISK_B --data-disk ata-DISK_C --first-deployment --dry-run
   + <every command of the layout, as in "The boot disk">
   LAYOUT mode=mirror firmware=efi boot_disks=...
   DRY-RUN nothing was changed
   + fetch vmlinuz initrd rootfs.squashfs (N bytes) into RAM and check them against the manifest
   + write bootstrap.conf and network_layout on hps-persist
   + KEY_SERVERS of bootstrap.conf: none (state-key init refuses until key servers are given)
   + bootstrap-slot-write --slot 1 --default on every boot partition
   DEPLOY version=0123456789ab boot_disks=2 dry-run
   DRY-RUN nothing was changed
   ```

   Every refusal of `boot-disk-layout` applies (a disk with anything this tool did not write is refused without
   `--first-deployment`; a data disk is never a boot disk). The deploy script refuses a MAC no NIC of the host has, an
   image URL that is not the boot server's `bootstrap/<version>`, a manifest that is not `hps-bootstrap/1` or names
   another version than the URL, and less free RAM than twice the image. Its work directory is on the tmpfs of
   `/run`, which holds a fraction of the RAM; when that has less room than the image, the script mounts a tmpfs of
   its own for the image (`+ mount a tmpfs of N MiB on /run/hps-deploy/img`, shown in the dry run), before the layout.
5. Run it: the same command with `--apply`. The order is the layout, the three files fetched into RAM and checked
   against the manifest, `bootstrap.conf` and `network_layout` on `hps-persist`, and `bootstrap-slot-write --default`
   on every boot partition. A failure names where it stopped and the disks it had begun; look at them, and run the command again with `--first-deployment`
   (the layout lays a disk out once and takes a disk with a table it did not write only with that word). The last lines are `DEPLOY version=<v> mode=<single|mirror> boot_partitions=<n>`
   and `DEPLOY done: restart this host from its disk`.
6. Put the boot server's image archive on `hps-persist` (the file named by `IPS_IMAGE_ARCHIVE`, its sha256 in
   `IPS_IMAGE_SHA256`); the `--ips-image-archive`, `--ips-image` and `--ips-image-sha256` options of the deploy write
   those keys.
7. Restart the host from its disk. `hps-onboard deploy-boot <host> --off` first, or the host RAM-boots again. The state volume is made next ("The state volume" below); the
   layer's units then start in the order below.

### The agent at the RAM boot

`hps-agent-pair.service` (the bundle's unit, started by `init`) runs `bootstrap-agent` (in the bundle with `agent-setup`, whose
request step it reuses, not its package install). Two cases, told apart by the kernel line, and one console line says which was taken:

A RAM boot from the boot server (`hps.ips=` and `hps.mac=` on the kernel line, no `hps.bundle=kept`; `hps.domain=` is there too)
:   A fresh pairing is always requested, whatever `hps-persist` holds. The console says `RAM boot from the boot server: requesting
    pairing with <ips> as <name>`. The host's registered name is asked of the boot server (`cmd=host_variable&name=HOSTNAME`, as the stock
    starter does; `hps-<mac without colons>` when none is registered) and made the FQDN with `hps.domain`. `agent-setup --pair-only`
    then requests pairing under that name, waits out the pairing window (`hps-onboard pair-open <host>`), and the agent is enabled and
    started when the certificate arrives. A refusal (`403 no_window`, the window ended before the host was up) ends `agent-setup` with
    exit 3; `bootstrap-agent` then runs it again after 30 s, for up to 15 minutes (`HPS_PAIR_RETRY_PAUSE`, `HPS_PAIR_RETRY_SECONDS`), and
    only when that is over exits 3, which the unit does not retry. This is in the layer bundle (`bootstrap/scripts/bootstrap-agent`, the
    unit `hps-agent-pair.service`), which a RAM boot fetches: no new image is needed. Once paired, the copy on `hps-persist`, when it is mounted, is REPLACED by the new certificate. A
    certificate that is in `/etc/ctrl-exec-agent` on a RAM boot was made by this boot (the unit ran before): it is kept, no second pairing
    is requested, and the console says `this boot has paired already`.

A boot from the host's own disk (`hps.bundle=kept`)
:   The certificate the host was paired with is put back from `hps-persist` (`/hps-persist/ctrl-exec-agent`: `agent.crt`, `agent.key`,
    `ca.crt`, and `ctrl-exec-dispatchers`, the map of trusted dispatchers; written by `bootstrap-deploy` and by every RAM-boot pairing), the agent is enabled and started, and nobody is asked:
    `disk boot: certificate put back from /hps-persist`. With none anywhere, the console says
    `disk boot: no certificate ...` and names the way out, and the agent is not started.

Why a RAM boot never uses the kept certificate, and what `serial mismatch` is. `ipxe_boot_debian` calls `nixos_pairing_boot_begin`
(`lib/functions.d/nixos-boot-functions.sh`, called from `lib/functions.d/debian-boot-functions.sh`): every network boot of a Debian
host deletes `ctrl_exec_paired`, `ctrl_exec_paired_at` and `pair_window_at` of the host's record in the boot server's registry and notes that the
boot server expects a pairing. The dispatcher's pairing window opens when the booted image makes its first request, `cmd=node_bootstrap`
(the squashfs is in RAM by then; `ce_pairing_window_start`) (`docs/BUNDLE.md` "On the IPS: what makes a starter host pair"). That clears HPS's own marker, not what the agent and the
dispatcher hold, so by itself it does not make a kept certificate stale; but the boot server then expects a pairing from the host, so a RAM
boot always requests one (the rule above), whatever is kept.

What changes the pairing, from the code. Only an approved pairing (`Exec::Pairing`, ctrl-exec) writes a new certificate for the agent and the
dispatcher's certificate serial to the agent's map of trusted dispatchers, and a rotation of the dispatcher's certificate adds a serial
there. `hps-onboard pair-open` opens a window and changes nothing; `hps-onboard deploy-boot` sets `RESCUE` and `os_id` and changes nothing
of the pairing; a network boot through `ipxe_boot_debian` clears the registry marker and, when the image asks for `cmd=node_bootstrap`, opens a window; the pass through
`ipxe_boot_from_disk` (`lib/functions.d/ipxe-menu-functions.sh:42`) only emits `exit` and touches no record, so a deployed host that goes
through PXE on its way to its disk changes nothing about its pairing.

The cause of `forbidden: serial mismatch` (lab jobs 40 and 41, read from the code; not reproduced on a host). `serial mismatch` is the
AGENT refusing the dispatcher: the agent accepts a request only from a dispatcher whose certificate serial is in its map of trusted
dispatchers, `/var/lib/ctrl-exec-agent/ctrl-exec-dispatchers` (the agent's default `trusted_dispatchers_path`; ctrl-exec `Pairing.pm`
names exactly this: an agent that trusts no serial "rejects every request as a serial mismatch"). Pairing writes that map. The kept copy
held only `agent.crt`, `agent.key` and `ca.crt`, so a certificate put back on a fresh root (a RAM boot or a disk boot: the image's root is
new every boot) came with an agent that trusted no dispatcher: it listened, a window stood open, and every call was refused. The map is
now kept and put back with the certificate (`bootstrap-agent` `save_cert` and `restore_cert`, and `bootstrap-deploy` copies it to
`hps-persist` with the certificate); it holds serials, no secret. A host deployed before this change has a kept certificate and no map:
the console says so and names the way out below. That the missing map is the whole cause is not verified on the lab host (its map was
not read); a rotation of the lab dispatcher's certificate between the pairing and the boot would give the same refusal, and only a new
pairing cures that.

How an operator re-pairs a deployed host
:   If on a disk boot the dispatcher refuses the kept certificate, the host cannot know it, and nothing probes for it. The operator
    does what a deployment starts with: `hps-onboard deploy-boot <host>`, `hps-onboard pair-open <host>`, restart the host. It RAM-boots
    the image, pairs anew and replaces the kept copy on `hps-persist` (the persist partition is mounted by the image's `fstab`); then
    `hps-onboard deploy-boot <host> --off` and restart it again from its disk. No redeployment and no disk write besides the kept
    certificate. A test of each case is `scripts/tests/test_bsl3_03_agent_pair.bats`.

`--pair-only` skips the package set, the agent install and the configuration (the image carries them) and does the pairing
and the agent unit. No secret is on the kernel line: the operator's window on the boot server approves, and the request
counts only for the registered name. `agent-setup` restarts the agent only when the certificate, the key and the CA are all stored (`request-pairing --background` stores them one after the other in a child it leaves running). A certificate put back from `hps-persist` is given the group `ctrl-exec-agent`, as `request-pairing` gives it. When the agent is not listening within 30 s, `agent-setup` prints to the console (stdout of the unit) the last 40 lines of `journalctl -u ctrl-exec-agent --no-pager`, `systemctl status ctrl-exec-agent --no-pager -l` and the owner and mode (names only; no file is read) of `/etc/ctrl-exec-agent`, before its failure line, so that a failed start can be read without a login. A refusal by the boot server (exit 3) is not retried by the unit; any other failure
is, every 30 seconds.

### EFI variables

The initramfs mounts `/sys/firmware/efi/efivars` at its start. `efivarfs` is a module of the Debian kernel, and the initrd
the kernel package made held no copy of it, so the console said `mount: /sys/firmware/efi/efivars: unknown filesystem type
'efivarfs'` at every EFI boot. `bootstrap-image/overlay/etc/initramfs-tools/modules` names it, and the build makes the initrd
again in the tree after the overlay is laid (`update-initramfs -c`, with the build's fixed time). Nothing of the deployment
needs the variables: `boot-disk-layout` installs GRUB with `--removable --no-nvram`, so no UEFI boot entry is written and
the firmware finds `EFI/BOOT/BOOTX64.EFI` on the ESP; no script of the layer calls `efibootmgr` (it is in the image for an
operator). `disk-show` (below) calls it, read only, to say which entries the firmware holds.

### Reading the boot disks

`hps-bootstrap disk-show` is the read for a layer host (TYPE BSL). A NixOS starter host that is assigned and running has `hps-node disks <host>` (`docs/OPERATOR.md`), which reads its disks as they are now and stores nothing.

`hps-bootstrap disk-show <host>` runs the allowlisted script `disk-show` on a registered host of TYPE BSL. The script takes no
argument and changes nothing; it works on a host RAM-booted for deployment and on a host started from its own disks, and needs
root (the agent's bootstrap profile is). It prints these sections, each with `== name ==`:

- `host`: `firmware: efi` or `bios` (whether `/sys/firmware/efi` is there) and the layer's kernel parameters (`boot=`, `live-media*`,
  `hps.*`, `console=`; no other word of the kernel line), which say whether the host runs from RAM or from a slot.
- `lsblk`: size, type, filesystem, label, partition label, partition type GUID, serial and mount points of every device.
- `md`: `mdadm --detail --scan` and `/proc/mdstat`.
- `esp <device>`, for each partition with the EFI system partition type GUID (`c12a7328-f81f-11d2-ba4b-00a0c93ec93b`) or the
  partition label `hps-esp`: the files under `EFI/` with their sizes, and the text of every `grub.cfg` there (the first 100 lines).
  The partition is mounted read only (`ro,nodev,nosuid,noexec`) on a temporary mount point under `/run/hps-disk-show` and unmounted
  again; one that is mounted already is read where it is and left as it is.
- `boot <device>`, for each partition labelled `hps-boot` or `hps-boot-b` (mounted read only, without the journal replay): each
  slot's `VERSION`, the variables of `grub/grubenv` (`saved_entry`, `next_entry`) and the `menuentry` and `linux` lines of `grub/grub.cfg`.
- `slots`: which slot runs (the `live-media-path` of the kernel line; none on a RAM boot) and, for each boot partition read, which slot
  is the default (`saved_entry`), which is on trial (`trial`), the one-shot entry still waiting (`next_entry`), the previous slot, and the
  image id (`VERSION`) of each slot, each slot marked `running`, `default` or `on trial`.
- `keyserver`: `key server: yes, port N` when the drop-in of `key-server-setup` for `tangd.socket` is there, else `key server: no`, and the
  state of `tangd.socket` (enabled and active, as `systemctl` says), and `recorded: yes, port N` when `bootstrap.conf` records the role
  (`KEY_SERVER=yes`) or `recorded: no (it will not survive a restart: run key-server HOST setup)` when the drop-in is there with no record.
- `efibootmgr`: `efibootmgr -v` when the host started under UEFI.

It changes nothing on the host. On the boot server it writes the images of the slots to the host's registry key `bootstrap_slots` when a boot partition was read ("Listing and pruning the held images"), and says so on a last line. It reads no key file, mounts no state volume and no persist partition, and prints nothing from them. A section that cannot be read
says why on one line (for example `cannot mount /dev/vda2 read-only: ...`) and the next section follows; the exit is 0 whenever the
script ran. Exit 3 is a caller that is not root, 4 a missing `lsblk`. The test is `scripts/tests/test_bsl3_04_disk_show.bats`.

What to read for a deployed host that the firmware does not start from its disk: under `esp`, that `BOOT/BOOTX64.EFI` is there and not empty, and what the `grub.cfg` of `EFI/BOOT` (the stub that finds `hps-boot` by its UUID) says; under
`boot`, that the slot and its `grub.cfg` are there; under `efibootmgr`, which entries the firmware holds (the host is read from a RAM boot: `hps-onboard deploy-boot <host>`, restart; that `efibootmgr -v` shows
all of the firmware's entries needs `efivarfs`, which the image mounts, and is not verified on a real machine).

### The state volume

The layer's state volume (LUKS2 on part 5, `docs/STATE-KEYS.md`) is made from the boot server with no terminal on the host.
The key is wrapped by key servers; the fallback is a second key server, the recovery key server (`docs/STATE-KEYS.md`, "The
recovery key server"). Every call below goes through ctrl-exec to two wrappers of the layer's allowlist, `state-key-remote` and
`key-server-remote`. Each is a few fixed calls and takes no argument, except `state-key-remote servers`, which takes 1 to 8 key
server URLs and refuses (3) any other argument, and `key-server-remote setup`, which takes `--port N [--keep-port M]`: `state-key` and `key-server-setup` are not on the allowlist, so the boot server
cannot open, rotate or close a volume, and the key is never an argument, a log line or a reply.

1. Give the host its key servers when it is deployed (step 4 above): `--key-server http://<name>.local`, once for each, an http
   URL of a Tang server (a name or an address, an optional port, plain characters). They become `KEY_SERVERS` of
   `bootstrap.conf`, and the dry run shows them (`+ KEY_SERVERS of bootstrap.conf: ...`). A host never lists itself: the
   address and the host name of the host being deployed are refused. A Tang server is a host of the cluster (the twin disk host or the key device), set up in step 2.
   With no key server `init` refuses. A host deployed with no `--key-server` is given its first list afterwards:
   `hps-bootstrap state-key HOST servers URL [URL ...]` on a host with no `state.jwe` and no volume yet checks that every URL
   answers `GET /adv` (a URL that does not answer is refused, exit 3, and nothing is written), writes `KEY_SERVERS` of
   `bootstrap.conf` (the old file kept as `bootstrap.conf.prev`), wraps nothing and says that `state-key HOST init` is the
   next step. A host whose volume exists and has no `state.jwe` (a lost wrap) is refused as before. For a pair of hosts that
   are each the other's key server the order is: deploy both (no `--key-server`), `key-server HOST setup --port N` on both,
   `state-key HOST servers http://OTHER:N` on both, then `state-key HOST init` on both.
2. Make a host a key server: `hps-bootstrap key-server <host> setup [--port N [--keep-port M]]`. It runs `key-server-setup` with Tang on port 80,
   advertised by mDNS as `http://<host>.local`, and its keys under `/hps-persist/tang`; the last lines are the URL and the key
   thumbprints. `hps-bootstrap key-server <host> status` says the same and changes nothing. A host is a key server only when `key-server-setup` made it one: the package `tang` starts `tangd.socket` on port 80 when it is installed, and the image build leaves the socket disabled (`bootstrap-image/disables`), so a layer host listens for Tang on no port until `key-server-setup` has run. `init` stops and disables `tangd.socket` at every start (boot, refresh and disk start) on a host that has no `/etc/systemd/system/tangd.socket.d/10-hps.conf`, the drop-in `key-server-setup` writes, and leaves it alone where the drop-in is there; this covers an image built before the disable. A host whose `bootstrap.conf` has `IPS_IMAGE` runs the boot server, whose web server binds port 80 of the host's network: `key-server-setup` refuses port 80 there (exit 3, one line naming `--port`), and the lab's key servers use `--port 7500` (a URL `http://<host>.local:7500`). `hps-bootstrap disk-show <host>` says in its section `keyserver` whether the host is a key server and on which port. `hps-bootstrap key-server <host> setup --port N` (N a whole number from 1024 to 65535, digits only; any other form is a usage error, exit 2, at the verb and again in `key-server-remote`) sends the port: `key-server-remote setup --port N` runs `key-server-setup --key-dir /hps-persist/tang --port N`. Without `--port` the call is port 80, which is refused on a host that has `IPS_IMAGE`. On a host that is already a key server on port 80, `setup --port N` moves it: the socket drop-in is rewritten to port N, `tangd.socket` is restarted, the mDNS service file names port N, and the keys in the key directory are kept (new keys are made only where the directory has none), so the keys are the same. The URL that other hosts name changes, and their state volumes are wrapped under the old one: `state-key OTHER servers` must unwrap `state.jwe`, whose header names the old URL, and fetch the advertisement at the new URL, so both ports must answer at the same moment. A key server that other hosts are wrapped under is therefore moved in three steps: (a) `hps-bootstrap key-server <host> setup --port N --keep-port 80` (the socket listens on N and on 80, mDNS and the printed URL are N, the keys are kept; M of `--keep-port M` is 80 or 1024 to 65535, differs from N, digits only, and `--keep-port` without `--port` is a usage error; it is allowed on a host with `IPS_IMAGE`, where it prints a note that the boot server cannot start there until port 80 is dropped), (b) on each host that lists it, `hps-bootstrap state-key <other> servers http://ADDRESS:N`, (c) `hps-bootstrap key-server <host> setup --port N`, which drops port 80. A move without (a) leaves the other hosts unable to rewrap or to unlock at their next boot until the old port answers again; the way back is `hps-bootstrap key-server <host> setup --port N --keep-port 80`. `key-server <host> status` and `disk-show` name the kept port on a line of its own while a move is in progress. A pair of layer hosts that float the boot server (docs/adr/0013-the-boot-server-floats.md) are each the other's key server, and each runs it on a port other than 80 (the lab uses 7500): `hps-bootstrap key-server <host> setup --port 7500`, named in the other's `--key-server http://ADDRESS:7500`. The drop-in does not survive a restart of a live-boot host, whose `/etc` is in RAM, so `key-server-setup` records the role on `hps-persist`: when it succeeds with `--key-dir /hps-persist/tang` (the form `key-server-remote` always uses) on a host that has a `bootstrap.conf`, it sets `KEY_SERVER=yes` and `KEY_SERVER_PORT=N` there, and `KEY_SERVER_KEEP_PORT=M` while a move is in progress (a run without `--keep-port` removes that line); the old file is kept as `bootstrap.conf.prev`, as `state-key servers` does, and a run that changes nothing writes nothing. A host with no `bootstrap.conf` (a key device) or another key directory records nothing and says so. At every start of a layer host from its own disks (boot, refresh and disk start) the `tang` step of `init`, which runs before the `services` step that starts `hps-state.target`, runs `key-server-setup --key-dir /hps-persist/tang --port N [--keep-port M]` from the record: the keys in `/hps-persist/tang` are kept and never made again, the socket listens on the recorded port or ports, the drop-in and the mDNS service file are written, and a second run in the same boot changes nothing. `/hps-persist` is mounted by the image's fstab before `init` runs, and the key server needs nothing of the state volume, so a host serves its keys while its own state volume is still closed. A host with the drop-in and no record (set up before the record existed) says `recorded: no` in `key-server <host> status` and in `disk-show`, and `init` logs that the drop-in is gone at the next restart; `hps-bootstrap key-server <host> setup --port N` again, with the same port, writes the record and leaves the keys as they are. A host with a record whose port is missing or not a number fails the `tang` step, with a line naming the record, and the rest of `init` runs. Not covered: `key-server-setup` has no way to stop being a key server, so nothing clears the record (remove the three keys from `bootstrap.conf` by hand), the mDNS name is the host's short name and is not recorded, and a redeployment (`bootstrap-deploy`) writes a new `bootstrap.conf` without the record. After a power cut of both hosts of a pair each needs the other's key server before it can open its state volume; both key servers now start at boot with no state volume, so the pair comes back by itself. A recovery key server stays the fallback for every other case and was not built here. Do this on the other host (or the
   key device) before the host that lists it makes its volume.

   A key server that HPS did not set up needs no verb. A key server is a URL: `http://<name>.local` or `http://a.b.c.d` with an optional port (`HPS::Bootstrap::Deploy::check_key_servers`, `bootstrap/scripts/state-key`, `HPS::KeyServers`: `http://name.local or http://address:port`, port 1 to 5 digits, no path), and the host only asks `GET <url>/adv` and unwraps with it. A Tang server that already runs at `http://ADDRESS:PORT` (the lab's, on port 7500 of a machine that is no layer host) is named at deployment, `hps-bootstrap deploy ... --key-server http://ADDRESS:PORT --apply`, or on a deployed host, `hps-bootstrap state-key HOST servers http://ADDRESS:PORT [URL ...]`. `key-server KEYHOST setup` is the verb that makes a layer host a key server and is not run for it. The server must not be the host being deployed (by name or by address) and must answer before `init`; a second URL gives the volume its fallback. Two things are not shown by the code: that the host reaches that address from its network at its first start, and that a Tang server set up by other means advertises keys the host can wrap under (`state-key HOST check` reads `GET /adv` and `init` proves the wrap by unwrapping it). Tests of the port form: `t/522-bootstrap-deploy-verb.t` (`http://192.0.2.7:7500` through `deploy` and `state-key servers`) and `scripts/tests/test_state2_07_servers.bats`.
3. Check the way: `hps-bootstrap state-key <host> check`. It lists the commands, the configuration, the device, and each key
   server (`GET /adv`: does it answer and advertise). It changes nothing.
4. Make the volume: `hps-bootstrap state-key <host> init`. The host makes the state key in memory (tmpfs, 32 bytes from
   `/dev/urandom`), wraps it under the key servers and proves the wrap by unwrapping it, formats the volume and closes it.
   It is refused, with nothing written, when the device already holds a LUKS header or a signature, when `state.jwe` is
   there, or when a key server does not answer. The last line is
   `fallback: ...`: with two or more key servers and a threshold below their count it says so (`fallback: 2 key servers,
   threshold 1: any 1 opens the volume; start the recovery key server to open it when the others are down`); with one key
   server it says the volume has no fallback and names the way, a second key server with `state-key servers`. The volume has
   the network-key slot only.
5. `hps-bootstrap state-key <host> status` reports the volume, the wrapped key, the key servers and
   `recovery key:  none` or `present`, and the `fallback:` line. Every refusal that would have used the recovery key says
   plainly when the volume has none.
6. Give the volume its fallback, a second key server: make the recovery key server a Tang server (`key-server-setup`, in a
   container with its key volume kept safe, normally not running), start it at an address the host reaches, and run
   `hps-bootstrap state-key <host> servers <LAN key server URL> <recovery key server URL>`. The host checks that its present
   key unwraps and that every server answers (the recovery key server must be running for this), writes `KEY_SERVERS` of
   `bootstrap.conf` (the old file kept as `bootstrap.conf.prev`) and rewraps the key (the old wrap kept as `state.jwe.prev`).
   When anything fails after the configuration was written the old configuration is put back and the verb says so. The
   volume is not formatted again, and `KEY_THRESHOLD` is not changed by the verb. Then stop the recovery key server.
   The key typed at the console (`state-key recovery-add`) and the recovery device remain as further ways, and are not the
   first one. Until a second key server or a recovery key exists, a cold start with no key server answering waits for ever.



## The boot server on a disk host

A disk host of the layer runs the boot server as the container `hps-ips.service` starts, for ONE host that starts itself: no standby,
no holder rule, no OpenSVC. Three verbs of `hps-bootstrap` bring one up on a deployed host (TYPE BSL), each through ctrl-exec, each a
dry run unless `--apply`, each refusal one line before any write (exit 3), each write atomic. The node scripts are in the layer's
allowlist with the `bootstrap` profile and take only the arguments the verb builds.

Verb | Node script | Makes | Refuses
:--- | :--- | :--- | :---
`hps-bootstrap ips-net HOST --bridge br-NAME --address A.B.C.D/P [--service-address] [--apply]` | `bootstrap-ips-net` | `IPS_BRIDGE` and `IPS_CONTAINER_ADDRESS` in `bootstrap.conf` (the old file kept as `bootstrap.conf.prev`). `--default` removes both; `--allow-op` and `--deny-op` set `IPS_OP` alone (the container may run) | `hps-ips.service` running; a bridge that is not `br-NAME` or is the bridge of a cluster network; the layer's own address; on the boot bridge, the cluster's `network_dhcp_ip` without `--service-address`
`hps-bootstrap ips-image HOST [--archive ID] [--image NAME] [--apply]` | `bootstrap-ips-image` | the archive `hps-persist/ips-image/hps-container-<id>.tar` and `IPS_IMAGE`, `IPS_IMAGE_ARCHIVE`, `IPS_IMAGE_SHA256` | a sha256 that is not the published one; too little room on `hps-persist` (the line names the free space and the need); an archive that holds another image than the one named
`hps-bootstrap ips-seed HOST --from-replica [--max-behind N] [--unfrozen-ok] [--apply]` | `bootstrap-ips-seed` | `srv/` and `hps-system/` on the state volume, `srv.prev` and `hps-system.prev`, and `ips-seed.meta` | the container running; no replica, or one that does not verify; a replica more than N generations (default 5) behind this boot server's generation at the time of the call; `--max-behind 0` while this boot server is not frozen, unless `--unfrozen-ok` (the verb says whether the source is frozen, see "The single-host cutover"); a tarball whose sha256 is wrong or that holds no `scripts/run-hps.sh`; the state volume not mounted or without room
`hps-bootstrap ips-seed HOST --code [--apply]` | `bootstrap-ips-seed` | `hps-system/` alone, with the code this boot server runs now ("The code of the container"), `hps-system.prev`, and the code lines of `ips-seed.meta`; `srv`, `srv/hps-resources` and the container store are not touched, and a host with no `srv` gets none | the container running; a tarball whose sha256 is wrong or that holds no `scripts/run-hps.sh`; the state volume not mounted or without room
`hps-bootstrap ips-seed HOST --new-cluster NAME --dhcp-range A-B [--iface BRIDGE] [--address A.B.C.D/P] [--domain D] [--static-range A-B] [--replace] [--apply]` | `bootstrap-ips-seed` | `srv/` of a cluster of its own (made by `scripts/cluster-bootstrap.sh`) and `hps-system/`, `srv.prev` with `--replace`, and `ips-seed.meta` | the container running; an existing `srv` without `--replace`; a name equal to the calling boot server's cluster; an address or range inside a network of that cluster unless the host has a bridge of its own; a missing setting (each is named); see "A new cluster"
`hps-bootstrap ips-image HOST --remove [--apply]` | `bootstrap-ips-image` | nothing new: it stops `hps-ips.service` if it runs or loops, removes `IPS_IMAGE`, `IPS_IMAGE_ARCHIVE` and `IPS_IMAGE_SHA256` from `bootstrap.conf` (by rename, the old file kept as `bootstrap.conf.prev`) and leaves the archive, `srv`, `hps-system`, the container store and `IPS_BRIDGE` and `IPS_CONTAINER_ADDRESS` where they are | `--archive` or `--image` with it; a host with no `bootstrap.conf`; a unit that cannot be stopped (`bootstrap.conf` is then as it was)
`hps-bootstrap ips-status HOST` | `ips-status` | nothing: it reads (see "Reading the isolation of the container") | a host that is not of TYPE BSL
`hps-bootstrap ips-log HOST [--program NAME] [--lines N] [--grep WORD]` | `ips-log` | nothing: it reads the newest lines of the container's log tree (see "Reading the log of the container") | a host that is not of TYPE BSL; a state volume that is not mounted; a `--lines` outside 1 to 500; a name or word with a character outside the set
`hps-bootstrap ips-op HOST [--input] VERB [ARG ...]` | `ips-op`, or `ips-op-input` with `--input` (`hps-workload-define`, `hps-issues-input` and `hps-cluster-config-apply` only, the input on standard input, at most 256 KiB) | nothing of its own: it runs one operator verb in the container through the gate of its operator API (see "Operator verbs in the container") | a host that is not of TYPE BSL; a verb or argument outside the token rule; a verb that takes a confidential input, without `--input` or other than the two with it; an input that is a terminal, empty or over 256 KiB; a host that does not allow it; a container that is not running
`hps-bootstrap ips-resources HOST (--set NAME ... \| --all) [--prune] [--recheck] [--apply]` | `bootstrap-ips-resources` | the files of the named sets in `srv/hps-resources` of the state volume, and the host's record of them (`.ips-resources/`); see "Resources" | a manifest that does not match the call; the state volume not mounted (a host with no `srv` gets the files in `resources.warm/` of the state volume, which a seed that makes `srv` moves to `srv/hps-resources`); too little room (the line names the free space and the need)

`hps-bootstrap disk-show HOST` reports all of it in its section `ips`: the three image keys, whether the archive is on `hps-persist` and its
size, `IPS_BRIDGE` and `IPS_CONTAINER_ADDRESS` with the defaults they stand for, and, when the state volume is mounted, whether `srv` and
`hps-system` exist (and their `.prev`), and the generation `srv` was seeded from, or `seed: new cluster NAME` for a `srv` made by `--new-cluster`,
and the container store: `container store: present at <state>/containers/storage, N MiB` or `none`, and `image in the store: yes`, `no` or
`not known`. It also prints `code: <id> since <time>`: the id of the `hps-system` the container runs (the first 16 hex digits of the tarball's sha256, the
`<id>` of `hps-system-<id>.tar.gz`) and when it was put there, from `ips-seed.meta`; a record from before `ips-seed --code` gives the seed's own tarball and
time, and no record gives `code: not known`. The verb adds a last line comparing it with this boot server's own code, made at the call: `code: the same
as the boot server's (<id>)`, or `code: older than the boot server's (host <id>, boot server <id>; compared by id; ...)`. The comparison is by id: it says the
code differs and, as the host was seeded earlier, that it is older; a boot server that went back to older code would show the same words. The image is looked for among the names of the store's `overlay-images/images.json` (a name that ends with `IPS_IMAGE`, as podman
stores `localhost/<name>`); podman is not run and nothing else of the store is read. It also reports the resources, one line per set:
`resources core: complete, 3 files, 12 MiB`, `resources starter: partial, 40 of 52 files, 300 of 410 MiB`, `resources images: absent`. A file counts when it
is there with the size the last `ips-resources` run recorded (`.ips-resources/<set>.want`); nothing is hashed.

### Port 80

The container runs on the host's network and its web server binds `<boot server address>:80`. A listener on port 80 on a wildcard
address (`*`, `0.0.0.0`, `[::]`) or on that address makes the bind fail, and the web server exits 255 inside a running container.
`bootstrap-ips-prepare` (the `ExecStartPre` of `hps-ips.service`) therefore reads `ss -H -ltn` before it touches the container store and
refuses the start (exit 3, as its other refusals, so the unit retries every 15 seconds) with one line that names the listener, for
example `refused: port 80 is already listened on at *:80, and the boot server's web server binds 192.0.2.5:80: stop that listener first`.
The address checked is `IPS_CONTAINER_ADDRESS` when it is set, else `IPS_ADDRESS`. A host with no `ss` says so and goes on. The usual
listener is `tangd.socket` of the package `tang`: the image leaves it disabled and `init` stops it where `key-server-setup` has not made the
host a key server. A host that is a key server and runs the boot server has Tang on another port, `key-server-setup --port 7500`
(which refuses port 80 where `bootstrap.conf` has `IPS_IMAGE`). `hps-bootstrap disk-show HOST`, section `keyserver`, says whether the host is a
key server and on which port.

### What the container listens on

The container shares the host's network, so a program that takes a wildcard address listens on every address of the disk host. Every listener
of the container's own programs is bound to the cluster's boot server address (`network_dhcp_ip` of the cluster registry), to loopback, or is a
unix socket. On a boot server run as a container under docker (the compose installation) the address is the container's own, and on a nested cluster's boot server on a container host
(cnh, the same launcher with host networking) it is that cluster's own address.

Program | Port | Bound to | Set in | Open
:--- | :--- | :--- | :--- | :---
dnsmasq, DNS | UDP and TCP 53 | `network_dhcp_ip`, and the addresses of `network_dns_listen` (after the permit rules are loaded); `bind-interfaces` | `create_config_dnsmasq` (`listen-address`, `interface`) | always
dnsmasq, DHCP and TFTP | UDP 67 and 69 | the same addresses and interface (`bind-interfaces`); dnsmasq opens the DHCP socket on the interface | `create_config_dnsmasq` | always
lighttpd | TCP 80 | `network_dhcp_ip` | `create_config_lighttpd` (`server.bind`) | always
rsyslog | UDP and TCP 514 | `network_dhcp_ip`; loopback with no usable address | `create_config_rsyslog` | always
chronyd | UDP 123 | `network_dhcp_ip` (`bindaddress`); no command port (`cmdport 0`) | `create_config_chrony` | always
ctrl-exec dispatcher, pairing | TCP 7444 | `network_dhcp_ip` (`pairing_bind`); loopback with no usable address | `ce_pairing_bind_apply` (`ctrl-exec.conf`) | in a pairing window only
ctrl-exec dispatcher, pairing of the IPS's own agent | TCP 7444 | `127.0.0.1` (`pairing-mode start --bind 127.0.0.1`) | `ce_ips_agent_bring_up` | at the first start of an IPS, for the pairing of `ips.<domain>`
ctrl-exec API, operator | TCP 7445, TLS | the one address `operator_api_listen` names (an address of the IPS; loopback and wildcard refused) | `ce_operator_api_configure` (`api_bind`) | only with `operator_api_listen`
ctrl-exec API, local | unix socket | the socket `ctrl-exec-api` makes, group `hps` | `ce_api_bring_up` (`api_socket`) | always
ctrl-exec agent `ips.<domain>` | TCP 7446 | `127.0.0.1` (`bind`) | `ce_ips_agent_write_config` | always
ctrl-exec executor, supervisord | unix sockets | not on the network | `configure_supervisor` | always
`hps-dhcp-guard`, the DHCP release | UDP 68 | the cluster's DHCP interface (`SO_BINDTODEVICE`, ss shows `DEVICE-BOUND`) | `HPS::DhcpGuard`, `HPS::DhcpRelease` | while a probe or a release runs

`hps-jobs`, `hps-monitor`, `hps-state-sync`, `hps-ips-warm`, `hps-issue-watch`, `hps-log-rotate` and `hps-ctrl-exec-maintain` open no listener. The state
push (`hps-state-sync`) is carried by ctrl-exec to the receiver agent of the other side, and the pages and feeds a browser reads are CGI scripts
of lighttpd on port 80.

`pairing_bind` is a key of the dispatcher (ctrl-exec 0.14.12 on); `ce_api_bring_up` writes it at each start of the IPS, and the code that
opens a pairing window sets it again first, so a cluster configured after the start is followed. The nodes pair to the address they fetch
their boot files from (`hps.ips=` of the kernel line, else the default gateway), port 7444, which is that address. With no usable `network_dhcp_ip`
(unset, not an IPv4 address, or `0.0.0.0`) the pairing listener is on `127.0.0.1` and an error is logged, never a wildcard; nodes cannot pair
until the address is set. With a dispatcher older than 0.14.12 the key cannot be set and the listener takes every address: an error says so.
Tests: `scripts/tests/test_p1_111_ips_listen_address.bats`. `ips-status` lists the sockets and classes them (see "Reading the isolation of the container").

### The container store

The layer runs from a live-boot root, which is an overlayfs. podman's default storage (`/var/lib/containers`) is on that root, and its
`overlay` driver refuses to run on an overlayfs: `Error: configure storage: 'overlay' is not supported over overlayfs, a mount_program is
required` (lab job 49, the first `podman load` of `bootstrap-ips-prepare`). The unit then failed and was tried again every 15 seconds.

The store of the boot server container is on the state volume (ext4 on LUKS, where `overlay` runs): the graph root is
`<STATE_MOUNT>/containers/storage` (`/var/lib/hps-ips/containers/storage`) and the run root is `/run/hps-ips/containers` (tmpfs). The
mechanism is one `storage.conf`, which `bootstrap-ips-prepare` writes to `/run/hps/ips-containers-storage.conf` at every start (by rename, after
it has seen that the state volume is mounted), and which is named through `CONTAINERS_STORAGE_CONF`:

- in the unit (`Environment=` of `hps-ips.service`), so that every command of the unit reads it: `bootstrap-ips-prepare` (`podman image
  exists`, `podman load`), `hps-ips-launch start` (`podman run`) and `hps-ips-launch stop` (`podman stop`);
- in the scripts' common library (`ips_storage_use` of `hps-conf.sh`, which `bootstrap-ips-prepare` calls before its first podman command and
  which exports the variable for its children), and in `ips-status`, which reads the container through the same file.

An environment variable and a file were chosen over `--root` and `--runroot` on each command because a command that one of the callers forgot to
give them would use the RAM root again, and because `podman stop` and `podman run` are run by `hps-ips-launch`, which the container host shares:
the launcher then has no argument of the layer in it. `hps-ips-launch` is changed in one place only: when `CONTAINERS_STORAGE_CONF` is set and
names no file, `start` refuses (exit 3) in one line. When the variable is not set, which is the container host's case (its unit never sets it),
the launcher runs the same commands with the same arguments as before; a test holds that.

The state volume not mounted is refused by `bootstrap-ips-prepare` (exit 3, one line: the container store lives on the state volume and is never put
on the RAM root); nothing is written, no podman command runs. The store keeps the image across boots: `bootstrap-ips-prepare` loads the archive only
when `podman image exists` says the store lacks the image, so a reboot loads the 218 MB archive no more. `ips-seed` makes and replaces `srv/` and
`hps-system/` only and does not touch `containers/`. The volume holds `replica/`, `srv/`, `hps-system/` and `containers/` (and the seed's
`.prev` copies and `ips-seed.meta`). No other script of the layer runs podman: `ips-seed`, `ips-net` and `ips-image` ask systemd whether the unit
runs, and `disk-show` reads one file of the store.

### Taking the container away

`hps-bootstrap ips-image HOST --remove [--apply]` is the way back from `ips-image`. The dry run says what it would stop and remove. With
`--apply` the node script stops `hps-ips.service` (the launcher gives the container 30 seconds), resets its failed state, and removes the three
image keys from `bootstrap.conf`, by rename with the old file kept as `bootstrap.conf.prev`. The archive on `hps-persist`, `srv/`,
`hps-system/`, the container store and the keys `IPS_BRIDGE` and `IPS_CONTAINER_ADDRESS` stay. `init` starts `hps-ips.service` only where
`IPS_IMAGE` is set, so the unit is not started again at a boot or a refresh; and a refresh on a host that names no image stops a unit that is still
retrying and resets a failed one ("The layer's init"). `hps-bootstrap ips-image HOST --apply` puts the container back: the archive is there
already (it is not fetched again), the three keys return and the store still holds the image, so the next start loads nothing.

### The code of the container

`hps-system/` on the state volume is the code the container runs: it is mounted as the container's `/srv/hps-system`. Every form of `ips-seed` gives the
host the code THIS boot server runs, never the one `packages/cnh/latest` names. At the call the verb makes the tarball of the boot server's own tree
(`/srv/hps-system`, else `HPS_SYSTEM_BASE`) with the function behind `hps-cnh-publish --source-only` (`HPS::CnhPublish::system_tarball`: the tarball
`hps-system-<id>.tar.gz` alone, no manifest, `latest` neither read nor moved), sends its name and sha256 to `bootstrap-ips-seed`, and the host fetches it
from `http://<boot server>/packages/cnh/` and checks the sha256. `latest` moves only at a full `hps-cnh-publish --pin`; the seed of lab job 51 gave the host the code
of 4 December that way, and the container ran without the fixes of the day. The same tree gives the same tarball, so a repeat call writes no new file.

A dry run writes no tarball: it builds the tarball in a scratch directory, removes it, and prints a note with the id, the tree, the sha256 and the size it
would write; `--apply` writes it to `packages/cnh` (where `hps-cnh-publish --prune` keeps it for the days its rule gives a young file). A boot server whose own tree
has no `scripts/run-hps.sh` refuses (exit 4) before any call reaches the host.

`hps-bootstrap ips-seed HOST --code [--apply]` replaces `hps-system/` and nothing else: the tarball is unpacked beside (`hps-system.new`), the old directory is kept as
`hps-system.prev` (an older one is removed) and the new one is put in place by rename. `srv`, `srv/hps-resources`, the replica, the container store and every other file
of the volume are not touched, and a refusal writes nothing. It is refused while `hps-ips.service` runs, as the other forms; a volume with no `srv` (a warm host that never served) is not refused and gets no `srv`.
`ips-seed.meta` keeps the lines it had and gets `hps_system_sha256`, `code_sha256` and `code_at` (the time the code was put there). `generation` and `seeded` are the
seed's own and `--code` leaves them. A seed that gives a tarball (both forms) writes the same three lines, with `code_at` equal to `seeded`. The record of a
`--new-cluster` seed keeps `new_cluster=NAME`.

`ips-image` takes its default archive from the files of `packages/cnh`, not from `latest`: the newest `hps-container-<id>.tar` (by modification time) that has a
`.sha256` beside it, or the one `--archive ID` names. The container image does not carry the product code (`hps-system/` is mounted over it), so the newest archive is
the image an operator built last and the same stale-manifest fault does not apply. A newer image that was built and not published to `packages/cnh` is not seen,
and `--archive` names an older one.

### New code and package sets for a boot server on a layer host

An inner boot server on a container host receives new code and package sets by `hps-node carry-in` (`docs/CONTAINER-HOST.md`). A boot server on a layer host has no outer boot
server, and `ips-seed --code` is refused while its container runs, so after a cutover onto a layer host nothing else brought it the fixes made since. Two calls do it, the
second through the operator API of the receiving boot server, which is the active one, for its own host.

1. On any boot server that holds the new tree and the package sets (a development or release boot server): `hps-node carry-publish [--package NAME:VERSION ...] [--dry-run]`.
   It is the part of `carry-in` that comes before the first call of the container host: the tarball of this boot server's own tree (`.git`, `tmp` and `log` left out, as on the container
   host path) and the files of each named package set, each verified against the set's `manifest.json`, are listed in a code-only manifest under `packages/cnh/`, served as
   `http://<this boot server>/packages/cnh/manifest-<sha256>.json`. No ctrl-exec tarball is listed. The same files give the same manifest. `--dry-run` writes nothing and says the files and bytes. The last line is
   `CARRY-PUBLISH ok manifest=<sha256> files=<n> bytes=<n> tarball=<sha256> commit=<rev> [package_sets=<n> package_files=<n>]`. The sets are the ones `image-export` makes (`bsl-image:<VERSION>`,
   `ips-image:<ID>`, "A boot server that receives everything by carry-in") and any other set that `hps-cnh-publish --index` described. `hps-cnh-publish --code-only` makes the same manifest but is not open to the operator API.
2. On the receiving cluster: `hps-bootstrap ips-carry HOST --from http://A.B.C.D[:PORT] --manifest <sha256> [--no-restart] [--apply]`. `HOST` is the layer host the boot server runs on. The verb is
   refused (exit 3) unless `HOST` is the host the cluster key `ips_active_host` names and has TYPE BSL, and the layer script refuses a host with no `IPS_IMAGE`. `--from` is `http://` and an IPv4 address with an optional port, nothing
   else (the operator API's argument filter admits exactly that form after `ips-carry --from` and refuses it anywhere else); `--manifest` is the 64 hex digits the first call printed.
   A dry run unless `--apply`: it fetches the manifest, checks its sha256, and prints the files, the bytes, the package sets and whether the code differs from the one on the host
   (`IPS-CARRY manifest=<16 hex> files=<n> bytes=<n> sets=<n> code=differs|same restart=yes|no dry-run`). With `--apply` the last line is
   `IPS-CARRY manifest=<16 hex> files=<n> bytes=<n> sets=<n> code=replaced|same restart=scheduled|no done`, or `IPS-CARRY nothing to do: ...` when everything is in place already.

What the layer script `bootstrap-ips-carry` verifies and does, in order. It fetches the manifest from `<from>/packages/cnh/manifest-<sha256>.json` and refuses unless its sha256 is the one given. It refuses a manifest
that is not `hps-cnh-manifest/1` or that lists any path but `hps-system.tar.gz` (once, `packages/cnh/hps-system-<16 hex>.tar.gz`), `srv/hps-resources/packages/<name>/<version>/<file>` (the name `cnh` excluded, each set closed
by its `manifest.json`, the path rule of `cnh-ips-bootstrap`) and `srv/hps-resources/images/<name>.qcow2` with `srv/hps-resources/images/<name>.sha256` (a guest image of the catalogue, both files listed, `<name>` held to the catalogue's rule `^[a-z0-9][a-z0-9._-]{0,63}$`
with no `..`, the url the path under `hps-resources`; a fetched `<name>.sha256` must record the sha256 the manifest gives for the `.qcow2`). It fetches every file into a work directory on the state volume and checks the size and the sha256 of each against the manifest; the tarball must list no path that is
absolute or climbs out of the tree and must hold an executable `scripts/run-hps.sh`. Nothing is put in place until every file has verified, and a refusal or a failed fetch writes nothing and leaves the running code and the resources as they were.
Then the package sets go under `<state>/srv/hps-resources/packages/<set>/<version>/`, file by file, each by rename and the set's `manifest.json` last, exactly as `carry-in` lays them down on a container host,
so `hps-bootstrap image-import` (the layer image and the container archive of the boot server) works on them unchanged; a file already there with the same sha256 is left. The code is put in place as `ips-seed --code` does it:
unpacked into `hps-system.new`, the old `hps-system` kept as `hps-system.prev` (an older one removed), the new one renamed into place, and `ips-seed.meta` given `hps_system_sha256`, `code_sha256` and `code_at`
(the other lines stay), so `ips-status` and the warm loop (`hps-ips-warm` sends the code the active container runs to the warm hosts with `ips-seed --code`) see the new id. A repeat of a finished carry
changes nothing and says so, unless the code was staged with `--no-restart` and the container has not started with it: the repeat then schedules the restart ("New code on a floating pair"). There is no downgrade guard: `carry-in` has none for the code either (a tarball that differs from the one unpacked replaces it, whichever is older), and the dry run says `code=differs`.
No secret travels: the tarball is the product tree and the files are the published package sets. The log and event lines carry 16 hex digits of a sha256; only the output of `carry-publish` holds the 64.

What a running container sees. `hps-system/` is mounted into the container as a bind mount of the directory, so the rename moves the old directory to `hps-system.prev` and the container goes on using that very
directory (the same inode) as its `/srv/hps-system` until `hps-ips.service` restarts; the new directory is mounted only at the next start of the container. The restart is what activates the code. The package sets are
visible to the running container at once (`srv/hps-resources` is its `/srv/hps-resources`). `ips-status` reads `ips-seed.meta`, so its code line shows the new id from the end of the call, before the container runs it;
the container runs it once the unit has restarted. A second carry of other code is refused while the container still runs the `hps-system.prev` of the first (the mark `<state>/hps-system.carried` holds the time of the swap and
the unit's start must be later), because the new swap would remove that directory under it; after the restart it goes ahead.

One guest image for a running boot server. `hps-cnh-publish --code-only --image NAME` (repeatable, beside `--package`) lists `srv/hps-resources/images/NAME.qcow2` and `NAME.sha256` in the code-only manifest after the
checks of `docs/CONTAINER-HOST.md` (the real sha256 of the image equals the one its `.sha256` records, else exit 3). `ips-carry` verifies and lays them down like a package file, the `.qcow2` first. The catalogue
(`hps-workload images`) reads the directory, so the image is listed at once. The restart is made only when the code differs or is staged: a manifest whose tarball is the code on the host and that lists an image fetches
the two files, puts them in place and ends `code=same restart=no done`; nothing restarts.

The restart. Unless `--no-restart`, the script has systemd restart `hps-ips.service` by a transient timer five seconds after the call (`systemd-run --on-active=5s`, the technique of `bootstrap-ips-move --stop-active`,
"The planned move"): the call's own answer leaves the container first, nothing is waited for, and the restart is never run inline. If the timer cannot be set the code stays in place, no restart is made and the call fails (exit 1) and says so.
Check with `hps-bootstrap ips-status HOST` after about a minute (the unit, the container, the code line).

The float case. On a host with `IPS_FLOAT=on` the float daemon owns the unit. A restart is a stop of the active instance, which the daemon reads as its loss: a warm peer takes over once no active beacon has been heard for
`ips_float_takeover_seconds` (default 20, 6 at least, and a probe and the election follow), the beacon goes every `ips_float_beacon_seconds` (default 2) and counts as heard for three beacons and a second, and
the stop alone is allowed 30 seconds by `hps-ips-launch` (the unit 60) before the start follows, so the active beacon is absent for as long as the stop and the start take, which can be longer than the default wait and than the shortest one. The stopped host's own daemon
reads the unit as not active and has no wait of its own to sit out (the time of the last signal it heard is that of its start). The planned stop of a move has a mark (`float.moving`), but it is the mark of a move away: the
daemon takes the service address off and treats the instance as one that returns, which a restart is not. No mark for a short absence exists and none is made here. So on such a host `ips-carry HOST --apply` without
`--no-restart` is refused (exit 3) before anything is written, and the dry run says so. With `--no-restart` the code and the sets are put in place and nothing restarts. The new code is then on the volume of the active host and runs only
when its container next starts there. A planned move (`ips-float OTHER --move`) does not activate it: the warm host starts with the `hps-system` it holds, which the warm loop sent it from the container that is still running the old code. The code
of a floating cluster therefore changes only once the active container has been restarted, and "New code on a floating pair" below gives the sequence that does it without a takeover.

While the state is frozen (`hps-config/FREEZE`) `ips-carry` with `--apply` is refused by the freeze gate of the operator API and the dry run is open; `carry-publish` is refused there as `carry-in` is.

The way back. No verb returns to `hps-system.prev`. With the existing verbs the way back is the same two calls from a boot server that holds the previous code (there is no downgrade guard), after the unit has restarted. By hand,
on the layer host with `hps-ips.service` stopped: rename `hps-system` aside, rename `hps-system.prev` to `hps-system`, and put the earlier `code_sha256` and `hps_system_sha256` lines back in `ips-seed.meta`. A verb for it is a work item.

Tests: `scripts/tests/test_bsl4_24_ips_carry.bats` (the layer script), `t/597-ips-carry.t` (`carry-publish`, the verb, and the whole path to `image-import`), `scripts/tests/test_bsl4_25_ips_carry_gate.bats` (the gate and the freeze).

### New code on a floating pair

New code is activated on a floating pair by one sequence, proved on real hosts, and a restart of the active container is made only inside it. A restart with `IPS_FLOAT=on` left on the active host is unsafe:
its own float daemon reads the stop as a crash, and a warm peer takes over once no active beacon has been heard for `ips_float_takeover_seconds`. The steps, each run through the operator API of the
active boot server, in this order:

1. `hps-bootstrap ips-float WARM --hold --apply` for every warm host. Last line: `IPS-FLOAT done: this instance never takes over and never starts alone; a container that runs is not stopped`.
   A held host takes no part in an election, so nothing takes over while the active container restarts. The warm loop leaves the code of a held host alone and still supplies its image and resources, so each
   held host keeps the previous code as the way back.
2. `hps-bootstrap ips-float ACTIVE --disable --apply`, on the host the boot server runs on. Last line: `IPS-FLOAT done: the float daemon reports only; init starts hps-ips.service as it always did (a unit that runs now is left running)`.
   The running container is not stopped.
3. `hps-bootstrap ips-carry ACTIVE --from http://A.B.C.D[:PORT] --manifest HEX64 --apply`. Last line: `IPS-CARRY hps-ips.service restarts in 5 seconds; check with hps-bootstrap ips-status afterwards`. The unit restarts
   five seconds after the call.
4. Check with `hps-bootstrap ips-status ACTIVE` after about a minute: `unit: hps-ips.service active` and, in place of the staged line, `code: the container runs the code on the volume (started at <time>)`. The `code:` line before it
   names the id of the code; `hps-bootstrap ips-float ACTIVE` still reports the daemon switch as off.
5. `hps-bootstrap ips-float ACTIVE --enable --apply`. Last line: `IPS-FLOAT done: init no longer starts hps-ips.service on this host; the float daemon decides when it runs (a unit that runs now is left running)`.
6. `hps-bootstrap ips-float WARM --release --apply` for every held host. Last line: `IPS-FLOAT done: this instance takes part in the float again`. The next pass of `hps-ips-warm` sends each of them the code the
   active container now runs.

What the verb enforces. `ips-carry --apply` without `--no-restart` is refused (exit 3, nothing changed, one line that names the hosts and the verbs) while another float instance reports the role warm and not held, or while the
host has `IPS_FLOAT=on`: the line names `ips-float WARM --hold --apply` for each such peer and `ips-float ACTIVE --disable --apply` for the host. The layer script still refuses `--apply` without `--no-restart` on a host with
`IPS_FLOAT=on`. A cluster with no other float instance is not refused. A peer whose float report cannot be read is not counted, since it cannot take over either. `--no-restart` and the dry run are not refused.

A carry is not staged first. The sequence puts the carry (step 3) after the hold and the switch, so that the restart it schedules is the one that activates the code. A carry made with `--no-restart` (the code on the volume, the
container on the old code) is staged, and the same call without `--no-restart` then schedules the restart and fetches and replaces nothing: the script compares the mark `<state>/hps-system.carried` (the time of the swap) with the
start of `hps-ips.service`, and the call is the no-op again once the unit has started since. The float refusal above applies to that second call as it does to a first one, so a staged carry on a floating pair is activated
by steps 1 to 6 with step 3 repeated, not by a bare second call. `hps-bootstrap ips-status HOST` says which of the two holds: `code: staged, the container still runs the code it started with at <time>; it takes the new code at the
next start of hps-ips.service`, or `code: the container runs the code on the volume (started at <time>)`; with no mark, or with the unit not running, neither line is printed.

What else the sequence relies on, as built. The id of the code is the sha256 of the tarball of the tree, which leaves out `.git`, `tmp`, `log`, editor swap files and the marker `.hps-cnh-tarball-sha256` that a carry or a seed
writes into the unpacked tree, so a carried tree, the same tree running, and the tree published again have one id (`ips-status` no longer says "older than the boot server's" for the boot server's own host). A host that
recorded an id made with the marker holds another id than the one the boot server now makes after the upgrade: the warm loop sends it the code once and the ids agree from then on. A boot server that has just become active
has no record of what its targets confirmed (the record is not part of the copy): `hps-state status` says `not yet confirmed by this boot server` for such a target instead of `holds generation 0, N behind`, and the issue
`state-lag` is counted from the first pass after the thaw, not from the frozen start.

The float daemon is not restarted by a refresh. `hps-node bundle-refresh HOST` starts `hps-ips-float.service` (`systemctl start --no-block`, which leaves a running unit alone), so a daemon that runs keeps the script it loaded until
it is restarted or the host reboots. A restart of the daemon is safe only while no takeover, seed or planned move is under way on that host (the role is not `starting` and none of `float.grant`, `float.thaw` and `float.moving`
exists on the state volume), because the job in progress is held in the daemon's memory; a restarted daemon also sits out the settling and lone-host waits again before it can take over. No verb makes that restart.

Tests: `t/597-ips-carry.t` (the float refusal, the staged call end to end), `scripts/tests/test_bsl4_24_ips_carry.bats`, `scripts/tests/test_bsl4_07_ips_status.bats`, `t/592-float-warm.t` (the held target), `t/171-cnh-publish.t`
(the id), `t/397-state-sync.t` and `t/395-state-push.t` (the status after a takeover).

### Reading the log of the container

`hps-bootstrap ips-log HOST [--program NAME] [--lines N] [--grep WORD]` runs the allowlisted script `ips-log` (profile `bootstrap`, no input) and changes nothing.
The container's `/srv` is `<state>/srv` on the state volume, so its log tree `/srv/hps-log` is `<state>/srv/hps-log` and can be read from the host with the
container stopped or crashed. What is there: `supervisord.log` (supervisord's own: a program spawned, `exited: lighttpd (exit status 255; not expected)`, `gave up:
lighttpd entered FATAL state`); every program's stdout and stderr, which supervisord sends to syslog (`stdout_logfile=stderr_logfile=syslog`, tagged with the
program name) and rsyslog files under `ips/<program>/<date>.log`, the lines of a program with no file of its own in `ips/<date>.log`; and the audit, event and
metric logs of `docs/LOGGING.md`. The script reads the first two groups.

Without `--program` it prints, each section with `--lines N` lines (1 to 500, default 50): `supervisord.log`, the newest `ips/<date>.log`, the programs that
have a file under `ips/` (name, newest file, size) and the container's own output (`podman logs --tail`, through the same storage setting as `ips-status`, so
that a container whose rsyslogd never ran can still be read). With `--program NAME` it prints the lines of `supervisord.log` that name the program and the newest
lines of `ips/NAME/` (the newest day file, then older ones until N lines are found, at most 7 files). `--grep WORD` keeps the lines that contain the word,
case-insensitively and after redaction.

Bounded and safe: at most 500 lines a section; a line is cut at 500 characters and a character that is not printable ASCII prints as `?`; a file is read from its end,
at most 256 KiB of it, and the line the cut falls in is dropped; at most 512 KiB are printed; compressed (rotated) files are not read. A symbolic link of the tree is never
followed. A line that names a secret (a word of letters, digits and `_` that contains `secret`, `passw`, `token`, `credential`, `psk` or `private`, or is `key` or has
`key` between underscores), or holds a PEM marker, an operator token (`hpsop_`) or 64 hex digits, prints as `[redacted]`: the rule of `bin/hps-log`
(`HPS::Log::is_secret`). The script mirrors it in bash and `t/540-ips-log-redaction.t` holds the two together on a fixture of lines. (The operator's `hps-node journal` uses a narrower
rule, `HPS::Log::is_secret_line`: a PEM marker, an operator token, 64 hex digits, or a secret-named word directly followed by `=` or `:` and a value; see `docs/LOGGING.md` "Redaction".) An argument outside its form is a
usage refusal (exit 2) in the verb and again in the script; the unit's state volume not mounted is a refusal (exit 3).

### Reading the isolation of the container

`hps-bootstrap ips-status HOST` runs the allowlisted script `ips-status` (profile `bootstrap`, no input) and changes nothing. It answers, with no
shell on the host, whether a test container is isolated. The container shares the host's network, so what matters is what listens and where:

```
unit: hps-ips.service active restarts 0
container: running
state volume: mounted at /var/lib/hps-ips
bridge: br-ips   address: 10.9.0.5/24
bridge ports: none
CONTAINER-ADDRESS tcp 10.9.0.5 80 lighttpd container
WILDCARD udp 0.0.0.0 67 dnsmasq container
LOOPBACK tcp 127.0.0.1 631 cupsd host
remote 10.9.0.0/24 2
```

- The unit state, the restart count, and the container's state from podman (through the layer's `storage.conf`; `none`, or `not known` while the
  unit has not started since the boot and the file is not there). Podman is asked only when root has used the container store since the boot: the
  mark `ips-store-used` beside the `storage.conf` (`/run/hps/`), which `bootstrap-ips-prepare` and `bootstrap-ips-load` write after their first podman
  call of the boot, or while `hps-ips.service` is active (a unit started by an older `bootstrap-ips-prepare` has no mark; the scripts then write it
  when they can). Before that the line is `container: not known (the container store has not been used yet since the boot)`, and `ips-status`,
  `ips-log` and `ips-op` run no podman: the agent's executor has no `CAP_MKNOD`, and the first podman call after a boot records the overlay driver's
  check in the runroot (`/run/hps-ips/containers`) for every later podman, root's in `hps-ips.service` included. `bootstrap-ips-load` runs all of its podman
  calls as a transient unit. If `podman load` in `bootstrap-ips-prepare` still ends with `kernel does not support overlay fs`, the script says so in one
  line and names the cause and the remedy (restart the host, which empties `/run`); it deletes nothing.
- `IFACE` and `ADDRESS` of `ips.env` (no other key: not the image) and the ports of that bridge (`/sys/class/net/<bridge>/brif`).
- Every listening socket of `ss -H -lntup`, of the container and of the host: the class, the protocol, the local address, the port, the name of the
  process and the scope (`container` when a process of the socket is in the cgroup of the container's `libpod-<id>.scope`, else `host`). The class
  is `CONTAINER-ADDRESS` (bound to the address of `ips.env`), `LOOPBACK`, `WILDCARD` (`0.0.0.0`, `::`, `*`, with no device), `DEVICE-BOUND` or
  `OTHER-ADDRESS`. A wildcard line starts with the word `WILDCARD`, so a job greps `^WILDCARD`: a test container that is isolated has none of scope
  `container`. A wildcard address that `ss` prints with a device, `udp 0.0.0.0%br-test 67 dnsmasq`, is bound to that interface and answers on no other:
  it is `DEVICE-BOUND udp 0.0.0.0%br-test 67 dnsmasq container` (the address is kept as `<addr>%<dev>`) and not `WILDCARD`. A job that wants every
  socket that is not on the container's own address greps both words. A loopback or other address with a device keeps the class of its address.
- `operator verbs: allowed (...)` or `operator verbs: not allowed (...)`: whether `ips-op` may run in the container, and why ("Operator verbs in the container").
- `code: <id> since <time>`, as `disk-show` prints it (from `ips-seed.meta`; only when the state volume is mounted), and the verb's last line comparing the id with
  this boot server's own code.
- Each established TCP connection of the host counted under the /24 of its peer (`remote 192.0.2.0/24 3`; IPv6 peers counted as `remote ipv6 N`).
  The peer's port, the local port and addresses, and the payload are not printed.
- It prints no key material, no environment, no command line and no process id.

### Operator verbs in the container

A container seeded with `--new-cluster` is a cluster of its own, and its operators are not those of the boot server that made it. `hps-bootstrap ips-op HOST VERB [ARG ...]` is the way to act as an operator of that cluster from the calling boot server: it runs one operator verb in the container of HOST and returns its output and its exit code. Before it, `ips-status` and `ips-log` were the only reads; `hps-onboard list|show|assign`, `hps-issues`, `hps-node`, `hps-storage`, `hps-cluster-config show` and `hps-log` could not be run against the container's cluster.

- **How it enters the container.** The agent runs a script through the executor, which gives it a private mount namespace and drops the bounding set to the capabilities of the profile (`NODE_CAPS` in `agent-setup`: `CAP_SYS_ADMIN` is in it, `CAP_SYS_CHROOT` is not). Reads that do not enter the container (`podman inspect`, `podman logs`) work there; `podman exec` does not: the runtime's `setns` into the container's mount namespace is refused (`crun: setns `mnt`: Operation not permitted: OCI permission denied`, exit 126, lab job 56). A `setns` into a mount namespace needs `CAP_SYS_CHROOT` as well as `CAP_SYS_ADMIN`; this is inferred from `docs/BUNDLE.md` (the same refusal of `nsenter` in the node bundle) and from the profile, not read from the process of the job. So `ips-op` runs its one `podman exec` as a transient unit of systemd, as `builder-disk-prepare` does on the NixOS side: `systemd-run --wait --collect --quiet --pipe --expand-environment=no --setenv PATH=... --setenv CONTAINERS_STORAGE_CONF=... -- timeout --kill-after=5 300 podman exec ...`. The unit is run by systemd with full root, outside the script's namespace and capability set. Its environment is those two variables and nothing else of the caller's; its standard input is `/dev/null` (for `ips-op-input`, the input file) and its output goes to the script's two capture files, so the bounds are unchanged. `systemd-run --wait` returns the exit status of the command (its manual: "the return value will be propagated from the service"), so the verb's exit code and the time limit's 124 reach the script as before; the `timeout` is inside the unit so the unit ends, and a second `timeout` bounds the wait of `systemd-run` (limit plus 20 seconds). `--` ends the options of `systemd-run`, so the verb and the arguments are after the command word and are never an option or a unit property; unit properties come only from `--property` and its kind before the `--`, which no argument can supply. The token rule also holds no space, `$` or `%`, and `--expand-environment=no` keeps systemd from expanding any. The checks of the arguments run before it, so a refusal runs neither `systemd-run` nor `podman exec`.
- **What runs.** The allowlisted script `ips-op` (profile `bootstrap`, no input) runs `podman exec` in the running container `hps-ips`, through the storage setting of `ips_storage_use` (the one `ips-status` and `ips-log` use), of exactly one program: `/srv/hps-system/ips-admin/ips-admin-exec VERB ARG ...`. That is the program every `ips-admin` wrapper execs and the one the operator API runs for a request, so the gate is the container's own: its table of verbs, the narrowing of a verb to its open subcommands (`hps-log`: host, ips, dns, tenant, events, audit, attention, usage; `hps-issues`: list, show, open, resolve, note, retry; `hps-starter`: list, verify; and the rest), its argument rule, its audit line and its exit codes (2 for a refusal by the gate, whose one-line text is passed through). No shell is run and no path is the caller's.
- **Identity.** The gate records who asked in `ENVEXEC_CALLER_NAME`. `ips-op` sets it to the fixed name `layer-host`, so the container's audit line reads `run tool=<verb> args=<args> caller=layer-host` and `end tool=<verb> exit=<n> caller=layer-host` (syslog tag `ips-admin`, in the container's log: `ips-log HOST --program ...` or the container's `hps-log audit`). The verb runs as root of the container, as the operator API's own runs do, with the container's own environment (`HPS_BASE` and the cluster come from `/srv/hps.conf`, which the gate reads). No operator credential is issued, stored or shown, and none is needed.
- **Arguments.** The verb is a tool name (`a-z`, `0-9`, `-`). Each argument is 1 to 256 characters of letters, digits and `_ . , : = @ + -`, with no `..`, and at most 64 of them. This is checked by `hps-bootstrap` and again by the script. The rule is the gate's token rule, with the one `/` it admits in every tool: an IPv4 CIDR (`10.0.0.1/24`, the pattern `^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$` of the gate, the same in `hps-bootstrap` and in the scripts `ips-op` and `ips-op-input`). The gate also accepts a `/` in a storage dataset and in a key server URL, and `ips-op` does not, so a verb that needs one of those is not available in this form. A space, `;`, `$(`, a backtick, a quote, a newline and any other path are refused with exit 2 before any host is called, and again on the host.
- **Input, for three verbs.** `hps-bootstrap ips-op HOST --input VERB [ARG ...]` gives the verb an input, and only `hps-workload-define` (a workload definition, JSON: `hps-bootstrap ips-op HOST --input hps-workload-define NAME < w1.json`), `hps-issues-input` (the free text of `hps-issues resolve`, `note` and `open`, with `-` in its place) and `hps-cluster-config-apply` (the `key = value` lines of the cluster's configuration: `hps-bootstrap ips-op HOST --input hps-cluster-config-apply [--dry-run] < cluster.conf`) take one. `--input` goes straight after the host. The input is read from the standard input of `hps-bootstrap`, at most 262144 bytes (256 KiB); standard input that is a terminal, empty or over the bound is refused (exit 3, nothing sent). It is sent as the confidential input of the run to a second allowlisted script, `ips-op-input` (profile `bootstrap`, `input=raw`, as `ips-state-receive` is declared), which applies the checks of `ips-op` (the token rule, the policy, the state volume, the storage configuration, the running container), refuses any verb but the three (exit 3, one line, nothing run) and runs the same single `podman exec` with `-i`. The gate in the container sees `ips-admin-exec hps-workload-define NAME` with the input on its standard input, as the operator API gives it for an input run, so the verb validates and stores as it does for an operator (`--dry-run`, `--replace` and `--json` are the gate's own options for it; `hps-cluster-config-apply` takes `--dry-run` and `--json`). Identity, output bounds, the time limit and the exit codes are those of `ips-op`; the audit identity is `layer-host`.
- **How the input travels.** The script writes the input from its standard input, bounded to 256 KiB plus one byte so that an excess is seen, into a file `in` of a private directory of the run (`/run/ips-op-input.PID`, mode 0700, on a memory file system; the file has mode 0600) and opens that file as the standard input of `systemd-run --pipe`, which is the standard input of the transient unit, of `podman exec -i` and of the gate (today's `ips-op` gives the unit `/dev/null`). The input is never a command line argument, never in an environment, never held in a variable of the script and never written to a log: the line logged is the verb, the arguments and the number of bytes (`run tool=... args=... bytes=N caller=layer-host`), and the container's audit line carries the tool and the arguments only. The input file is removed as soon as the call has ended, and the directory on every way out (success, a refusal, a failure, the time limit, `TERM`, `INT`, `HUP`). What the verb itself prints is returned as for `ips-op`. The input crosses the agent's run (ctrl-exec refuses an input over 1 MiB, so 256 KiB is inside it) and the unit's pipe; it is not held on the host after the call.
- **What stays refused, and why.** Without `--input` the eight verbs stay refused as before, with one line (exit 3, nothing run): `hps-bmc-credential`, `hps-cluster-config-apply`, `hps-workload-define`, `hps-issues-input`, `hps-tenant-define`, `hps-tenant-login-issue`, `hps-console-password-reset` (it prints a password) and `hps-bootstrap-ips-op-input` (the operator API's own form of `--input`, which has no meaning inside a container). With `--input` every verb but the three is refused the same way. The five that stay closed carry or return secrets, or are the operator API's form of this very verb: `hps-bmc-credential` takes a BMC credential, `hps-tenant-define` is a tenant's definition under a tenant's credential, and `hps-tenant-login-issue` and `hps-console-password-reset` print a login and a password (`output=confidential`: the agent returns it to the caller and logs none, a rule this path does not carry). A test compares the five with `ips-admin-functions.sh`. `hps-cluster-config-apply` is open because its input and its output carry no secret: the gate declares it `input=raw` only (`output=confidential` is for those two alone); its document is the catalogue of `hps-cluster-config` (`docs/CLUSTER-CONFIG.md`: network, timing, retention, mirrors and the like, a public key at most), and a key named like a secret (containing `secret`, `passw`, `token`, `credential`, `psk` or `private`, or a word `key`) is refused as unknown with its value not echoed; its output is the plan, which names catalogue keys and values only. It acts as an operator of the container's cluster, as every verb of `ips-op` does. `--input` of `hps-op` is the operator API's form of the same.
- **Limits.** The output is bounded: standard output at most 2000 lines and 512 KiB, standard error at most 200 lines and 64 KiB, a character that is not printable ASCII printed as `?`, and a cut said in a last line. The call is stopped after 300 seconds (the dispatcher waits 900): exit 124 and a line on standard error; a verb inside the container may still be running then, and its `end` audit line comes when it finishes. The verb's exit code is the script's exit code. Of the codes the script uses itself, 2 is a bad argument, 3 a refusal (one line, `[ips-op] refused: ...`, on standard error) and 5 the container that could not be entered: the runtime ended with 125 or 126 (its own codes, not the gate's), the verb did not run, and the line `[ips-op] the container could not be entered: podman exec ended with N, so the verb did not run` says so, after the runtime's own message. A verb of the gate that ends with 2 or 3 gives the same number, and the line says which.
- **Refusals that run nothing.** A host that is not of TYPE BSL; a verb or argument outside the rule; a verb of the list above without `--input`, or a verb but the three with it; an input that is a terminal, empty or over 256 KiB; a host whose policy does not allow it (below); a state volume that is not mounted; no storage configuration (`hps-ips.service` has not started since the boot); a container that is not running (the line names its state or `none`). Each is refused before `podman exec`; the tests record the argv of every `podman` call and show that none is made. A verb outside the gate is not refused by `ips-op`: it is passed to the gate, which refuses it with exit 2 and its own text.

**Who may call it.** The verb travels from the calling boot server through the layer host's agent, so the operator of the calling cluster acts as an operator of the cluster in the container, with every verb the operator API opens, which includes `hps-node` and `hps-storage` on that cluster's hosts. The owner of the layer host controls the container in any case: it can stop, reseed or replace it, read its state volume and set `IPS_OP`. The host allows the verb in two cases and refuses otherwise:

1. the container's cluster was made by `ips-seed --new-cluster`: `ips-seed.meta` of the state volume has a `new_cluster=NAME` line. The layer holds one pairing, with the boot server that calls it, and `--new-cluster` is a call of that boot server, so the cluster is the calling boot server's creation. A seed from a replica (`--from-replica`) writes a record without that line, so a container seeded that way, which has operators of its own, is refused by default;
2. `bootstrap.conf` of the host has `IPS_OP=yes`. `hps-bootstrap ips-net HOST --allow-op [--apply]` sets it and `--deny-op` sets `IPS_OP=no`, which refuses in every case, a cluster made by `--new-cluster` included. Both are dry runs without `--apply`, take no other option, write nothing else (the old file is kept as `bootstrap.conf.prev`) and may run while the container runs: `ips-op` reads the value at each call.

`hps-bootstrap ips-status HOST` prints the answer as one line: `operator verbs: allowed (the cluster lab2 was made by ips-seed --new-cluster)`, `operator verbs: allowed (IPS_OP=yes in bootstrap.conf)` or `operator verbs: not allowed (...)` with the reason. The choice is the layer's record: the host does not check which boot server made the cluster beyond the one pairing it has.

Tests of the layout of a new cluster: `scripts/tests/test_p3_00_network_layout.bats` (`--prov-network`), `scripts/tests/test_bsl4_05_ips_new_cluster.bats` (the seed writes it) and `t/539-new-cluster-layout.t` (it validates, a workload on `prov` validates against it, the apply repair, no secret key accepted).

Tests: `scripts/tests/test_bsl4_12_ips_op.bats` (the argv run in the container, the exit code, the policy, the refusals, hostile arguments, the bounds, the time limit, `ips-status` and `ips-net --allow-op`), `t/538-bootstrap-ips-verbs.t` (the verb), `t/523-bootstrap-node-scripts.t` (the scripts are in the allowlist and the bundle). The same bats file holds the tests of `ips-op-input` (`-i`, the input reaching the standard input of the runtime byte for byte, the input file removed on success, failure and time limit, the refusals, the bound, no input byte in an argument, the environment or a log). Not yet shown on a real host: the byte-exact path through the agent's run and `systemd-run --pipe` from a file to the gate; see "What is not established".

### The bridge and the address of the container

`IPS_ADDRESS` stays what it was: the address the layer reaches its boot server at (its bundle, its time). It is not the container's address on a
test host. The container's own values are new keys, and both default to today's behaviour:

- `IPS_BRIDGE`: the bridge the container's address is put on and the DHCP guard probes. Default `BOOT_BRIDGE`. When it names another
  bridge, `layer-network` makes it at every start of `hps-network.service` as a `systemd-networkd` bridge with no port and no address
  (`05-hps-<name>.netdev`, `06-hps-<name>.network`): a segment of its own that nothing else is on. `bootstrap-ips-prepare` refuses to start
  while that bridge does not exist, and says which unit makes it.
- `IPS_CONTAINER_ADDRESS`: `a.b.c.d/prefix`. Default `IPS_ADDRESS` with the prefix of `HOST_ADDRESS`.

`bootstrap-ips-prepare` probes the guard out of `IPS_BRIDGE`, so a boot server answering on that segment stops the start, and writes `ips.env`
with that bridge and address. `hps-ips-launch` puts the address on the bridge with `ip addr replace`, and notes what it put there in `<state>/live.address` first.

When the unit ends, for any reason, `hps-ips-launch stop-post` (`ExecStopPost=` of the unit, run after a stop, a failed start and a container that exits) takes that address off the bridge again, so a stopped boot server leaves no address behind that the host would answer ARP for. Two cases keep the address. With no `--service-address` the container's address is `HOST_ADDRESS` itself, the layer's own address, and it stays on the bridge. When `bootstrap.conf` cannot be read or has no `HOST_ADDRESS`, the host's own address cannot be told and nothing is removed. With an `IPS_BRIDGE` of its own the container's address is on that bridge and differs from `HOST_ADDRESS`, which is on `BOOT_BRIDGE`, so it is removed; the host's own address is never touched. A restart of the unit removes the address at the stop and puts it back, with the gratuitous ARP, at the start. An address that is already gone is no error: the second removal says so in one line.

The container's services do not bind to `IPS_CONTAINER_ADDRESS`. dnsmasq and lighttpd read the cluster keys of the registry the container is
started on: lighttpd binds to `network_dhcp_ip`, dnsmasq to `network_dhcp_ip` on the interface `network_dhcp_iface`
(`create_config_lighttpd`, `create_config_dnsmasq`). A container seeded from a replica therefore serves only when `IPS_CONTAINER_ADDRESS` is
that `network_dhcp_ip` and `IPS_BRIDGE` is that `network_dhcp_iface`. `ips-net` prints a `NOTE` line for each of the two that differs. On an
layer host the interface is given by the host and stands before the key: `hps-ips-launch` passes `HPS_DHCP_IFACE` (the bridge of `IPS_BRIDGE`)
to the container, `run-hps.sh` keeps it in `/run/hps-dhcp-iface`, and `create_config_dnsmasq` and `hps-dhcp-guard` read that file first, so a
container seeded from a boot server whose interface has another name (`eth0`, `enp2s0`) serves DHCP on the bridge. The key is not changed. On an
isolated bridge the address of the real boot server is harmless, which is how a test host is built: its bridge is named as the cluster's
`network_dhcp_iface`, so its boot bridge (`deploy --bridge`) has another name.

### A new cluster

`hps-bootstrap ips-seed HOST --new-cluster NAME --dhcp-range A.B.C.D-A.B.C.D [--iface BRIDGE] [--address A.B.C.D/P] [--domain D] [--static-range A-B] [--replace] [--apply]`
makes `srv/` and `hps-system/` on the state volume for a cluster that has never existed, with no replica. It is the first start of a new site,
whose first boot server has nothing to seed from, and it is the form a test of the container takes: a container seeded from the replica of the
real boot server shares the host's network and would run a second copy of that boot server's dispatcher, jobs, healer and workload autostart
with its keys. A new cluster has no host, no workload definition and none of those keys.

The network layout
:   The new cluster's `network_layout` is one network, written by `scripts/cluster-bootstrap.sh --prov-network` (the seed passes it): `prov`, `cidr` the cluster network of `--address` (the provisioning network of the new cluster), `bridge` `br-prov` (the name a host that network-boots gives its boot bridge, host key `boot_bridge`; it is not the layer's `--iface` bridge), `purpose` `provisioning`, `uplink` `boot`. The whole layout is checked by `HPS::ClusterConfig::validate_layout`, the check of `hps-cluster-config set network_layout`. Without it the cluster has no layout, and a workload that names `prov` is refused (`net 'prov' is not in the cluster's network_layout`). A diskless `boot: network` workload on `prov` then needs, in that cluster: a compute host assigned with the host key `boot_bridge=br-prov` (`hps-bootstrap ips-op HOST hps-onboard assign MAC ... --host-key boot_bridge=br-prov`; set later with `set-key`, which needs a reboot of the host); the attachment of `prov` to the host is made by `create` itself (it writes the host key `nets` and runs `net-bridge-ensure` for a net the host does not have), so `hps-onboard nets --attach` is not needed. A seed over an existing cluster's state is not changed by this: `--replace` makes a new cluster, which has the layout, and a seed from a replica has the replica's own.
A cluster seeded before this (its layout unset) is given the layout with the third verb: write one file `network_layout = {"prov":{"bridge":"br-prov","cidr":"A.B.C.0/P","purpose":"provisioning","uplink":"boot"}}` (`A.B.C.0/P` the network of the cluster, `network_cidr` of `hps-bootstrap ips-op HOST hps-cluster-config show`) and run `hps-bootstrap ips-op HOST --input hps-cluster-config-apply < FILE` (`--dry-run` first). The same document sets any other catalogue key.
How it is made
:   `hps-system/` is the published tarball, checked and unpacked exactly as `--from-replica` does it. `srv/` is made by `scripts/cluster-bootstrap.sh`
    of that unpacked tree (it is non-interactive, takes its arguments on the command line and works against any `HPS_BASE`;
    `cnh-ips-cluster-bootstrap` runs it inside the image on a container host). `bootstrap-ips-seed` runs it on the host as root with `HPS_BASE` the
    staging directory `srv.new`, `HPS_SYSTEM_PATH` the unpacked `hps-system.new` and `HPS_RESOLV_CONF` a file of the work directory, so that the
    host's `/etc/resolv.conf` is never written. The script's own code makes the registry: `initialise_cluster`, the cluster keys (the
    `network_dhcp_*` keys, `network_cidr`, the static pool, `network_syslog_server`, `network_name_server`, `network_time_server`),
    `commit_changes` and `ACTIVE_CLUSTER` in the system registry, then its pre-start checks. Nothing of it is written by hand. A first-start
    request file for `run-hps.sh` is not needed and is not made: the container is not asked to do anything at its start that a start with a
    configured `srv` does not already do.
What is removed from the staging directory
:   `hps.conf` and `hps-log/`. `hps.conf` holds absolute paths, and those of the staging directory are not the container's; the container
    writes its own at its start (`hps_ensure_config`). The script then looks in the new `srv` for the staging path; one found is a failure and nothing is changed.
The settings
:   `--dhcp-range` is required; `--iface` and `--address` are required and default to `IPS_BRIDGE` and `IPS_CONTAINER_ADDRESS` of the host's
    `bootstrap.conf` (`hps-bootstrap ips-net` sets them), so the usual call gives only the name and the range. `--iface` must be the bridge the container
    is put on and `--address` the container's address, because the services bind to the cluster's `network_dhcp_iface` and `network_dhcp_ip`
    ("The bridge and the address of the container"); a value that differs is refused and names the bridge or address. The cluster network is the
    network of `--address` (prefix 8 to 30), the DHCP range lies inside it and does not contain the address, and the static pool defaults as
    `cluster-bootstrap.sh` defaults it (the address + 9 up to the range start - 1; `--static-range` when that is empty). `--domain` defaults to
    `cluster.local`, the script's own default. Each missing setting is named in one refusal.
What is refused
:   Before anything is written (exit 3, the old `srv` and `hps-system` untouched): the container running; an existing `srv` unless `--replace`,
    which keeps it as `srv.prev` (one generation) and `hps-system` as `hps-system.prev`; a name equal to the name of the cluster of the boot server
    that makes the call, in any case (a new cluster is never a twin of the one that made it; the verb checks it and the node script checks it
    again); an address, or a DHCP range, inside the provisioning network or a `network_layout` subnet of that cluster (the verb sends the
    subnets as `--avoid`), unless the host's `IPS_BRIDGE` is a bridge other than its `BOOT_BRIDGE`, which the layer makes with no port, so that
    nothing else is on it; no published tarball (the verb says why); the state volume not mounted or without room. A failure of
    `cluster-bootstrap.sh` itself (for example a static range that overlaps the DHCP range) is exit 1 with the end of its log, and the staging
    directories are removed. The verb takes nothing of the calling boot server but that name and those subnets.
Secrets
:   None travels. `cluster-bootstrap.sh` generates none; the new `srv` holds no `ctrl-exec/` and no keysafe. At its first start the container
    runs `ce_dispatcher_bring_up` (the dispatcher's own CA, certificate and key under `srv/ctrl-exec/conf` and `srv/ctrl-exec/state`),
    `ce_ips_agent_bring_up` (the agent of `ips-admin`), and each key of the cluster's keysafe (`clusters/NAME/keysafe`, root only) when
    first asked for, for a host or a cluster secret. These exist only on that host's state volume. Losing the volume loses the cluster and
    its CA: every host paired to it must be paired again. They are not in any replica until the container has made them and `hps-state` has
    pushed them, and nothing of the layer pushes a state volume that no boot server holds.
The record
:   `ips-seed.meta` holds `new_cluster=NAME`, the tarball's sha256 (`hps_system_sha256` and `code_sha256`), `seeded` and `code_at`, and no generation. `hps-bootstrap disk-show` says
    `seed: new cluster NAME` for it, and `seed generation: N` for a `--from-replica` seed.

### A test host on a bridge of its own

The host is deployed (`hps-bootstrap deploy`, `docs/BOOTSTRAP.md` "Deployment"), its state volume is open, and the container is tested on a
new cluster ("A new cluster"), never on a replica of the real boot server: the container shares the host's network and a copy of that boot
server's state would run its dispatcher, healer and workload autostart with its keys. The container's bridge is `IPS_BRIDGE`, a bridge with no
port that the layer makes, and the address is outside every network of the real cluster. The container's image archive is put last because
`init` starts `hps-ips.service` on a host whose `bootstrap.conf` names an image (and `hps-ips-launch` refuses a start with no `srv`,
`hps-system`; the unit would then be tried again every 15 seconds).

1. `hps-bootstrap ips-net HOST --bridge br-NAME --address A.B.C.D/P --apply`. The bridge is a name that no network of the cluster uses and
   the address is in a network that none of its subnets contains. Its dry run prints `NOTE` lines for the cluster's `network_dhcp_ip` and
   `network_dhcp_iface`: they are the real cluster's values and the new cluster takes its own, so the notes are expected.
2. `hps-bootstrap ips-seed HOST --new-cluster NAME --dhcp-range A.B.C.D-A.B.C.D`: the dry run names the interface, the address, the range and
   the tarball. Then `--apply`.
3. `hps-bootstrap ips-resources HOST --set core` (dry run: the files, the bytes to fetch, the free space), then `--apply`. `core` is what the
   container needs to start ("Resources"); further sets (`starter`, `bootstrap`, `nixos-pins`, `images`, `nix-cache`, `ips-image`) follow the same way. It
   comes after the seed because `srv` has to exist, and before the container starts because the container installs its dispatcher from
   `packages/ctrl-exec` at its first start. It may also be run while the container runs.
4. Restart the layer's network so the bridge exists (a reboot of the host; `hps-network.service` is not allowlisted).
5. `hps-bootstrap ips-image HOST --apply`. The dry run says the archive, its size and the room.
6. `hps-node bundle-refresh HOST`: its `init` starts `hps-ips.service` (or the host's next boot does).
7. `hps-bootstrap disk-show HOST` shows the `ips` section whole, with `seed: new cluster NAME`, the container store, `image in the store: yes`
   once the unit has started, and one `resources <set>:` line per set; the journal of `hps-ips` shows the guard line, `ips.env` and the container.
   Inside the container `supervisorctl status` shows `ctrl-exec-agent`, `ctrl-exec-api` and `lighttpd` running, and `hps-ips-check` exits 0 (it
   waits up to 60 seconds for the HTTP port and the dispatcher's API socket).
8. `hps-bootstrap ips-status HOST` is the isolation read, taken before anything else is done on the host: the container's bridge and address, the
   bridge's ports, and every listening socket. A line that starts with `WILDCARD` and has the scope `container` is a service reachable on every
   address of the host, which is not the isolation a test host is built for; a `DEVICE-BOUND` line answers on its device only; the `remote` lines name
   the networks the host talks to. When a program of the container is not running, `hps-bootstrap ips-log HOST --program NAME` says why
   ("Reading the log of the container").
9. `hps-bootstrap ips-image HOST --remove --apply` ends the test: the unit is stopped and is not started again at a boot or a refresh; the store,
   the archive and `srv` stay for the next run (`ips-image HOST --apply` brings the container back with no archive fetched and no image loaded).

`hps-bootstrap ips-seed HOST --from-replica` is for a host that takes over a real boot server (the cutover below), not for a test.

### The single-host cutover

The verbs run on the boot server that is running now and reach the host through its ctrl-exec, so the old boot server has to be up while
the host is prepared and is stopped only after. The container takes over the old boot server's address on the shared segment, and the
guard is what keeps the two from running together. The order is: the host is prepared whole, the old boot server is frozen so that nothing
changes after the last seed, the host is armed, the old boot server is stopped, the new one starts by itself and is thawed.

#### The runsheet

Each step names the verb, what it prints when it is settled and the way back from that step. `HOST` is the disk host (TYPE BSL, deployed,
paired, its state volume open), `BR` the boot bridge, `A/P` the cluster's `network_dhcp_ip` and prefix. Steps 1 to 12 run on the old boot
server until step 10, which stands it down. A step that is repeated says the same again.

1. `hps-bootstrap ips-net HOST --bridge BR --address A/P --service-address --apply`. Settled: `IPS-NET done: the next start of hps-ips.service runs the container on BR as A/P`. Without `--service-address` the verb refuses the cluster's own boot server address on the boot bridge and says this is the cutover form. Back: `hps-bootstrap ips-net HOST --default --apply` (`IPS-NET done: the next start of hps-ips.service uses the boot bridge and the address of IPS_ADDRESS`).
2. `hps-bootstrap ips-image HOST --apply`. Settled: `IPS-IMAGE done: hps-ips.service loads IMAGE from the archive at its next start`. Nothing starts yet: with no `srv` the unit's start is refused and tried again. Back: `hps-bootstrap ips-image HOST --remove --apply` (`IPS-IMAGE removed: hps-ips.service is stopped and is not started at a boot or a refresh; ...`).
3. `hps-state push`. Settled: exit 0 and `hps-state: every target holds the generation`. Back: none; the replica is a copy.
4. `hps-bootstrap ips-seed HOST --from-replica --apply` (the default `--max-behind 5`). Settled: `IPS-SEED done: <state>/srv holds generation N; ...` and `IPS-SEED replica-frozen=no`. This gives the resources a place (`srv`) and is repeated at step 8. Back: the old `srv` and `hps-system` are kept as `srv.prev` and `hps-system.prev`; nothing runs from `srv` yet.
5. `hps-bootstrap ips-resources HOST --all --apply` (or the sets the site needs; the room is checked first). `--all` is `core`, `starter`, `bootstrap`, `nixos-pins`, `images`, `nix-cache` and `ips-image` (the boot server's own image archive, which the host needs to make the next host warm); a set this boot server holds nothing for is skipped with a line that says so. Settled: `IPS-RESOURCES done: the sets are in <state>/srv/hps-resources`. The host fetches over this boot server's HTTP, which is why it is done now; it is repeated until it is done, what is there is not fetched again, and step 8 keeps what is there. A set of a real site is gigabytes ("Resources"); a 404 for `/nixos/` or `/bootstrap/` after the cutover is a set that was not delivered. Back: `ips-resources HOST --set NAME --prune --apply` removes a set's files; nothing needs undoing.
6. `hps-state freeze --reason cutover`. Settled: `hps-state: frozen since <UTC time> by <name> (reason cutover); generation G`. From here every change of the state is refused with that line ("The freeze" in `docs/STATE.md`); nodes that are known still boot, and nothing queues. Back: `hps-state thaw` (`hps-state: thawed; generation G+1`).
7. `hps-state push`, then `hps-state status`. Settled: exit 0, and the status says `frozen: since <time> by <name> (reason cutover); every target holds the frozen generation` and `level with the frozen generation` for HOST. Back: as step 6.
8. `hps-bootstrap ips-seed HOST --from-replica --max-behind 0` (dry run), then `--apply`. The verb says `hps-bootstrap: source: this boot server is frozen since <time> by <name> (reason cutover) (generation G)` and refuses `--max-behind 0` with `--max-behind 0 is refused: this boot server is not frozen ...` when the source is not frozen, unless `--unfrozen-ok` is given. Settled: `IPS-SEED replica=G boot-server=G behind=0 ...`, `IPS-SEED replica-frozen=yes` and `IPS-SEED done: <state>/srv holds generation G; ...`. The seed copies `FREEZE` as it is: the container will start frozen. Back: the previous `srv` is `srv.prev`; step 6's way back.
9. Arm the host: `hps-node bundle-refresh HOST` (or the host's next boot). `init` starts `hps-ips.service` because `IPS_IMAGE` is named, and the unit refuses and retries every 15 seconds while another machine answers for the boot server's address (the holder check, ARP for the container's address on its bridge) or a foreign DHCP server offers; the old boot server is found by the holder check, because an HPS boot server never answers the DHCP probe ("The armed start"). Settled: `hps-bootstrap ips-status HOST` prints `unit: hps-ips.service activating` and the journal of `hps-ips` shows `refused: another machine answers for the boot server address A on BR`. Between this step and the stand-down (step 10) the old boot server is not restarted: a restarted old boot server answers for the address again and the container, once started, shares it. Back: `hps-bootstrap ips-image HOST --remove --apply` stops the retrying unit.
10. Stand the old boot server down, from its own side, in its container (on its machine: `docker exec NAME /srv/hps-system/bin/hps-bootstrap ips-standdown`, the dry run, then with `--apply`; "The stand-down" below). It refuses while the old boot server is not frozen (step 6). The verbs of this runsheet are not available from the old boot server after it. Settled: `IPS-STANDDOWN done: 11 programs stopped; ...`. The address of the old container is still on its interface after the stand-down, and the armed start refuses while any machine answers for it (the holder check), so the old container is then stopped on its machine (`docker stop NAME`; the mark makes it start stood down if it is started again). Within about 15 seconds of that stop (the retry interval, and the probe's 3 seconds) the unit's next try finds no other machine answering for the address and starts the container: the journal of `hps-ips` on the host shows `no other DHCP server answered on BR`, `no other machine answers for A on BR` and the container, `systemctl is-active hps-ips.service` is `active`, and the DHCP and boot answers at the cluster's address come from the container. Back: before the container has started, `hps-bootstrap ips-standdown --resume --apply` in the old container (the unit's next try then finds a DHCP server and is refused again); after, "The way back".
11. `hps-state thaw` on the new boot server, through its operator API: `hps-op --ips https://A:7445 --cred FILE hps-state thaw`. Settled: `hps-state: thawed; generation G+1`. Until it runs the new boot server serves and boots known nodes and changes nothing. The operator credential of the cluster is in the replicated keysafe and the API's hook file is rebuilt from it at the container's start; the new container's API certificate is the old one. `_ce_operator_api_cert` (`lib/functions.d/ips-admin-functions.sh`) keeps `hps-api-tls.crt` and `hps-api-tls.key` in the dispatcher's config directory, which is a link to `/srv/ctrl-exec/conf`; that directory is in the state set (`HPS::State::Receive::in_set`, docs/STATE.md), so `hps-state push` replicates the pair and `ips-seed --from-replica` lays it down. The new container keeps the pair while it names the same listen address and has 30 days left, so the operator's credential file (`hps-op --ca`) is accepted with no `hps-operator ca`; a new pair is made only when the address changed or fewer than 30 days remain. `operator_api_listen` is therefore the boot server's own service address, the one that moves with it. Back: `hps-op ... hps-state freeze --reason NAME`.
12. `hps-op --ips https://A:7445 --cred FILE hps-ips-check`: exit 0. A node that boots reaches the boot manager of the new boot server; `hps-state status` on it lists the targets and their generations. Back: "The way back".

Between step 6 and step 11 nothing of the state changes on either boot server, so nothing is lost at the stop. What a node's boot would have recorded in that time (`last_boot_at`, `boot_mac_last`, a held host's audit slot) is not recorded; a host the registry does not know is not registered until the thaw. A job queued before step 6 is refused when the runner takes it and is asked for again after step 11.

#### The stand-down

From the code, what makes the old boot server stop serving at step 10: before this verb nothing in the product did. `hps-ips-launch`, `bootstrap-ips-prepare` and the unit of the host only look at the old boot server (one DHCP probe); no verb reaches it, `hps-state freeze` stops changes of the state and serves on, and the old boot server was stopped "by the means that started it" on its machine, by the operator. The container's entrypoint (`hps-container/entrypoint.sh`) only runs `scripts/run-hps.sh` of the mounted `hps-system`, which ends in `exec supervisord`; the services are the programs of the generated `services/supervisord.conf` (`lib/functions.d/configure-supervisor.sh`): `dnsmasq` (DHCP, DNS and TFTP), `lighttpd` (HTTP), `ctrl-exec-api` (the operator API on port 7445 and the dispatcher's socket), `chronyd` (NTP), and the loops `hps-jobs`, `hps-monitor`, `hps-dhcp-guard`, `hps-issue-watch`, `hps-state-sync`, `hps-ips-warm`, `hps-ctrl-exec-maintain`. Every program is `autostart=true`.

Both serving at once: two DHCP servers answer on the segment, each offering its own view of the same cluster; the new container's probe sees the old one and refuses to start (above), but a host that boots PXE in the window, or a probe that could not run, is served by either. The address is the same on both machines (`--service-address`), so a second owner of it on the segment answers ARP for it too.

`hps-bootstrap ips-standdown [--unfrozen-ok] [--apply]` (`bin/hps-ips-standdown`) is run in the container of the OLD boot server and acts on the boot server it runs on. Dry run by default: it prints the plan and changes nothing. With `--apply` it (1) refuses, exit 3, when the old boot server is not frozen (no `FREEZE` in the config base), unless `--unfrozen-ok`; (2) refuses, exit 3, when `supervisorctl pid` gets no answer; (3) writes the mark `STANDDOWN` in the config base (`since=` and `by=`), atomically, before anything is stopped; (4) writes `autostart=false` for the programs; (5) stops them through `supervisorctl stop`: `hps-state-sync`, `hps-ips-warm`, `hps-jobs`, `hps-issue-watch`, `hps-monitor`, `hps-dhcp-guard`, `hps-ctrl-exec-maintain`, `ctrl-exec-api`, `lighttpd`, `chronyd` and `dnsmasq` last, so the armed start's DHCP probe passes only when nothing else of the old boot server answers; (6) reads each program's state and prints `IPS-STANDDOWN <program>: stopped` or `still running`. A program that did not stop ends the verb with exit 1 and `FAILED`, the mark stays and the verb is run again. `rsyslogd`, `hps-log-rotate`, `ctrl-exec-agent`, `ctrl-exec-executor` and the one-shot `hps-ips-check` are not stopped. The last line is `IPS-STANDDOWN done: N programs stopped; ...`; repeating the verb says the same again.

A restart of the container: `run-hps.sh` runs `_supervisor_pre_start`, which calls `supervisor_standdown_prepare` (`lib/functions.d/supervisor-functions.sh`) after the program blocks are written; with the mark there it writes `autostart=false` for the same programs, so `supervisord` starts and the programs stay stopped (the one-shot `hps-ips-check` runs and reports the missing web server). Without the mark it writes `autostart=true`. The mark is in the state tree, as `FREEZE` is: `hps-state push` and `ips-seed --from-replica` after the stand-down carry it to the new boot server, which then starts stood down and is resumed in the same way. The hps-container repository needs no change: the entrypoint execs `run-hps.sh` of the mounted tree.

`hps-bootstrap ips-standdown --resume [--apply]` is the way back: dry run by default; with `--apply` it writes `autostart=true`, starts the programs (`dnsmasq` first), prints each state and removes the mark only when every program runs (exit 1 and the mark stays otherwise). Run it only after the unit of the new boot server is stopped (`ips-image HOST --remove --apply`), or both serve.

What the verb does not do: it removes no address. The old container's address stays on its interface until the container is stopped (`docker stop`, which the mark makes safe: the container starts stood down). Not established on a real old boot server: that `supervisorctl stop` of all ten programs finishes inside the 15 seconds of the unit's retry, and what a segment does with the address while two machines hold it.

Tests: `scripts/tests/test_move_01_ips_standdown.bats`.

#### The armed start

No verb arms the host: the loop that arms it is in the unit, and `ips-arm` is not built. What "armed" is, from the code:

- `IPS_IMAGE` is named (`ips-image --apply`), and `srv` and `hps-system` are seeded (`hps-ips-launch start` refuses a start with no `srv` or `hps-system`).
- `init` has started the unit: `step_services` adds `hps-ips.service` to the units it starts at a boot and at a refresh when `bootstrap.conf` names an image, and `hps-node bundle-refresh HOST` runs a refresh.
- The unit is `Type=simple` with `ExecStartPre=bootstrap-ips-prepare`, `Restart=on-failure`, `RestartSec=15` and `StartLimitIntervalSec=0`, and nothing exempts an exit status from the restart. `bootstrap-ips-prepare` sends one DHCP probe out of the container's bridge (it finds a foreign DHCP server, never an HPS boot server) and asks ARP whether another machine answers for the container's address (`hps-dhcp-guard holder`, which finds a running boot server), and exits 3 when either answers, so `ExecStart` (`hps-ips-launch start`, which puts the address on the bridge and runs the container) is not reached, and the unit is tried again 15 seconds later with no limit on the number of tries. The first try after the old boot server stops answering goes through.
- A probe that could not run (the guard's exit 2) does not stop the start; on a network that cannot be probed the unit starts at once, with the old boot server running or not. That is the cold-start rule of the unit and is not changed here.

The service address: with `--service-address` the container's address (`IPS_CONTAINER_ADDRESS`) is the old boot server's. The probe is made with `--own-ip` set to the layer's own address (`HOST_ADDRESS`), so an offer from the old boot server's address is an offer from a foreign server (`HPS::DhcpGuard::summarise`), and the unit stops at `ExecStartPre`. The address is put on the bridge only by `ExecStart`, which is not run after a refusal; `bootstrap-ips-prepare` puts no address anywhere. `ExecStopPost` (`hps-ips-launch stop-post`) takes it off again when the unit stops, unless it is the host's own address. So the probe and the address take-over cannot both succeed while the old boot server answers DHCP. Not shown: an old boot server that runs and does not answer DHCP (its DHCP server is down) is not seen by the probe, and `ip addr replace` does not check for a duplicate address. Tests: `scripts/tests/test_bsl4_17_ips_armed_start.bats`.

#### The way back

Back from step 10 or later, when the new boot server has started:

1. Stop the unit on the host: `hps-bootstrap ips-image HOST --remove --apply` from a boot server that is not the one being stopped, or `systemctl stop hps-ips.service` at the host's console. The verb removes `IPS_IMAGE`, so the unit is not started again at a boot or a refresh; the archive, `srv`, `hps-system`, the store and the bridge keys stay. Called from the new boot server itself the verb stops the unit that runs its caller: the answer does not arrive (the client reports a connection error about 10 seconds after the call, exit 70), the unit is stopped and `IPS_IMAGE` is removed. The stop takes the boot server address off the bridge (`hps-ips-launch stop-post`), so the host no longer answers ARP for it when the old boot server is started on its own machine; `hps-bootstrap ips-status HOST` prints `address: the boot server address ... is on ... while hps-ips.service is ...` when one is left on the bridge with the unit not active.
2. Start the old boot server again: where its container ran on, `hps-bootstrap ips-standdown --resume --apply` in it; where the container was stopped, start it (the mark makes it start stood down), then the same verb. Its state is as it was at step 6 (it was frozen and the `FREEZE` file is in its state tree), so it starts frozen, and serves and boots known nodes.
3. `hps-state thaw` on the old boot server. Settled: `hps-state: thawed; generation G+1`.
4. For each layer host whose replica is ahead (`hps-state status` on the old boot server shows its push refused with "generation N is lower than the generation M held", or the host's `ips-state-status` shows a replica of a higher generation than `hps-state generation`): `hps-state replica-setaside HOST`, the dry run, then with `--apply`; then `hps-state push --target HOST`, or wait for `hps-state-sync` to queue it. Settled: `replica-setaside` prints `setaside: generation M as archive/<UTC time>-genM-setaside; replica/current is now none`, and the push answers `sent`. The replica the new boot server pushed is kept whole in that archive on the host (`hps-bootstrap ips-float HOST` lists it) and is not merged; the issue `state-setaside` records the set-aside and is resolved by a person once read (`docs/STATE.md`, "A replica that is ahead").

What was changed on the new boot server after step 11 is kept in that archive on each layer host that held a replica of it, and is not merged into the old boot server's state; apart from that it is lost unless it is copied back, and nothing in the code copies it. Which way the state is copied after a cutover, from the code: `hps-state push` sends to `HPS::State::targets`, the hosts of the registry of TYPE BSL that are paired, and a boot server never sends to a host that is not in its registry as such. After the cutover the registry is the copy that came with the seed, so the new boot server's targets are the BSL hosts of the old cluster, which include the host it runs on, and not the machine the old boot server ran on, which has no host record of that type unless it was made a disk host. `ips-state-receive` is a script of the bootstrap layer, so the old machine can hold a replica only if it is a disk host of the layer. Not established: whether a push from the new boot server to the host it runs on is accepted (the receiver's refusal of a host that holds the boot server is described in "What is not built" of `docs/STATE.md` and not tested here), and whether the old machine can be made a replica holder; no tool copies state from the new boot server to it.

### What a container seeded this way can and cannot serve

`hps-resources` (boot images, packages; gigabytes) is NOT seeded by `ips-seed`: it is delivered by `ips-resources` ("Resources"), and until a
set is delivered the container's `/srv/hps-resources` is empty (the container makes the directory). From the code that reads `/srv`:

- Served from what is seeded: the DHCP and TFTP answers (dnsmasq, the loaders copied from the image), the boot manager of iPXE
  (`hps-system/http`), the registry and the keys of the cluster, the ctrl-exec dispatcher with its CA and agents, DNS, time and syslog; the
  node and layer bundles are built from the `hps-system` tree.
- Served from `hps-resources`, and so answered with 404 until it is filled: `/nixos/` (kernel, initrd and root of every node pin), `/bootstrap/`
  (the bootstrap image: no RAM boot of a layer host, no `hps-bootstrap deploy`, no `hps-bootstrap update`), `/distros/`, `/starter/`,
  `/images/` (guest base images), `/packages/` (the ctrl-exec tarball, the container archives, the `hps-cnh-publish` trees), `/nix-cache/`,
  `/vendor/`.
- So a booted node reaches the boot manager and then fails to fetch its kernel until the sets it boots from are delivered.
- Not served at all, with or without resources: `/bootstrap/debs`, `/bootstrap/sets` and any dot name under `/bootstrap/` (denied by the web
  server's configuration), and `hps-resources/local`, which has no alias.

### The syslog listener

The container's rsyslog takes UDP and TCP 514 on `network_dhcp_ip` of the cluster registry only (`create_config_rsyslog`), as `lighttpd` binds to
it. It used to listen on every address (`0.0.0.0:514` and `[::]:514`), and the container is on the host's network, so it was a listener on every
address of the disk host. On a boot server run as a container under docker (the compose installation) the address is the container's own. Local services log through `/dev/log` and the
senders over the network are the nodes, which send to the boot server's address (`hps.ips=` of the kernel line, else the default gateway), so there is
no loopback listener. With no usable `network_dhcp_ip` (unset, or not an IPv4 address) the listener falls back to `127.0.0.1` and an error is logged; it is
never a wildcard. `ips-status` lists the sockets and classes them. Tests: `scripts/tests/test_p1_110_ips_syslog.bats`.

### Resources

`hps-bootstrap ips-resources HOST (--set NAME ... | --all) [--prune] [--recheck] [--apply]` delivers named sets of the boot server's
`hps-resources` to `<state volume>/srv/hps-resources` of the host, which the container mounts as `/srv/hps-resources`. Dry run unless `--apply`.
`ips-seed` keeps what is there ("What a container seeded this way can and cannot serve" above, and below).

What the container needs, by purpose (from the code, not from a run)
:   (a) The dispatcher and the container's own agent: `ce_dispatcher_bring_up` installs the dispatcher from
    `packages/ctrl-exec/ctrl-exec-latest.tar.gz` (`CTRL_EXEC_DISPATCHER_TARBALL`) and the agent from the same tarball (`ce_ips_agent_bring_up`),
    and the API client from `ctrl-exec-api-plugins-latest.deb`. Both names are links to the release; with no tarball `_ce_tarball_install`
    logs `ctrl-exec tarball missing` and returns, `ctrl-exec-agent` and `ctrl-exec-api` are not on the PATH, and supervisord's start of them
    exits 127. That is the fault of lab job 50. (b) `lighttpd`: its configuration (`create_config_lighttpd`) aliases eight trees under
    `hps-resources` and checks none of them at start, so no file is needed to start; the empty trees are made by `core` so that a missing
    alias target is not a cause. The cause of exit 255 in job 50 is not established from the code ("What is not established"). (c) `pre-start-checks.sh`
    needs the `resources` path to exist and nothing in it; `hps-ips-check` warns when `nixos/latest` is absent and fails when `latest` names
    a pin that has no profile with a `boot.json`, and fails its web and ctrl-exec checks when (a) and (b) are down. (d) RAM boot of a node: a NixOS starter needs
    `starter/nixos/<release>/{bzImage,initrd,manifest.json}` and `packages/nixos/<release>/` (the repository the starter installs from); an
    Alpine starter `starter/alpine/<release>/{vmlinuz-lts,initramfs-lts,manifest.json}` and `packages/alpine/<release>/`; a pinned NixOS node
    `nixos/<pin>/<profile>/{bzImage,initrd,boot.json}`, `nixos/<pin>/ipxe/` and the firmware layers its `boot.json` names; a host of the layer
    `bootstrap/<version>/{vmlinuz,initrd,rootfs.squashfs,manifest.json}`; every node also fetches `packages/ctrl-exec/ctrl-exec-latest.tar.gz`.
    (e) A workload from an image: `images/<name>.qcow2` and `images/<name>.sha256` (`workload create` checks both; `image-fetch` on the node
    checks the sum).

The sets (`lib/ips-resource-sets.conf`, one file, name, selector, paths, directories, purpose)
:   Each selector is the "current" rule of its set. It reads what the boot server already knows and never takes every historical copy.

Set | Takes | "Current" is | Lab size, estimated
:--- | :--- | :--- | :---
`core` | `packages/ctrl-exec/ctrl-exec-latest.tar.gz` and `ctrl-exec-api-plugins-latest.deb`, as links, with the release files they name and a `.sha256` beside a link; the eight served trees, empty | the release the `latest` links name now | a few MB, in the 1.3 GB of `packages`
`starter` | `starter/<os>/<ver>` and `packages/<os>/<ver>`: the files each `manifest.json` records, and the manifest | per OS, the newest starter and every version a registered host names in `os_id` | the 0.6 GB of `starter` and the repositories, a part of `packages`; under 1.6 GB for one NixOS and one Alpine
`bootstrap` | `bootstrap/<version>/`: kernel, initrd, root image, `packages.list`, `manifest.json`, `SHA256SUMS` | the newest published (the rule of `hps-bootstrap deploy`); the held debs are not carried | the newest image only, a fraction of the 5.8 GB (the rest is debs, sets and older images); not measured
`nixos-pins` | `nixos/<pin>/` (profiles, `ipxe/`, `SHA256SUMS`), the firmware layers their `boot.json` names, `nixos/latest` | the pins `HPS::Pins` says are referenced: `latest`, the cluster's `nixos_default_pin`, a host's `system_pin` and `system_pin_previous`, a booting host's pin | 1 to 3 GB of the 5.4 GB (each layer is about 800 MB and shared)
`images` | each `images/<name>.qcow2` that has `<name>.sha256` | the catalogue: image names carry no versions, and an image with no checksum file is left out as `workload create` refuses it | 6.4 GB
`nix-cache` | `nix-cache-info`, each narinfo and the nar it names | the cache as it is: a flat store with no versions; a narinfo whose nar is missing is left out | 2.0 GB
`ips-image` | the boot server's own container image archive, `packages/cnh/hps-container-<id>.tar`, and its `.sha256` | the archive `hps-bootstrap ips-image HOST` takes with no `--archive` (the same function, `HPS::Bootstrap::Deploy::archives`): the newest published, that is the newest with a readable `.sha256`; older archives are not carried | the size of one image archive; not measured

`--all` is every set: an estimate of up to about 13 GB, which a 22.4 GB state volume with other things on it holds with little to spare.
The sets a RAM boot needs are `core`, `starter`, `bootstrap` and `nixos-pins`, an estimate of 2.5 to 5.5 GB; `images` and `nix-cache` are the first to leave out.
`ips-image` is the set that lets a boot server that moved hand its own image to the next host (`ips-image HOST`, runsheet step 5; `hps-ips-warm` needs it
on every warm instance). The `hps-system-<id>.tar.gz` code tarball in `packages/cnh` is made by the boot server at need (`ips-seed`, `hps-cnh-publish
--source-only`) and is in no set.
A set the boot server holds nothing for (no archive, no narinfo, no starter, no pin, no catalogue image, no layer image)
:   Named with `--set`, it fails with exit 4 and says what is missing. With `--all` it is skipped with one line (`NAME: skipped, nothing to supply (...)`),
    the other sets are supplied and the exit status is that of the sets supplied; if every set is empty the call fails with exit 4. A skipped set is not in the
    manifest and not in the host's delivery record (`.ips-resources/complete`), so "nothing to supply" is never "missing": `hps-ips-warm` and
    `HPS::Float::Ready` compare the manifest the boot server would make now (`resources_id`, which skips in the same way) with the one the host recorded.
    A host delivered before a set existed, or before the boot server held something for it, records another manifest and is sent what differs.
Held debs: `bootstrap/debs` and `bootstrap/sets` are denied by the web server (`create-config-lighttpd.sh`), so a host cannot fetch them over the
path every other file takes, and they are in no set. A layer image cannot be built on a test host from what `ips-resources` delivers; it is built on the boot
server that holds the debs. The answer is a refusal, not a second path: no chunked pull through the agent is made for gigabytes. Also in no set: `local`
(not served), `vendor` and `distros` (served; small, not needed by (a) to (e)).

The manifest
:   Made on the boot server at the call from the resources as they are: one line each for a directory (`D`), a symlink (`L`, path and relative target)
    and a file (`F`, path, size, sha256, mode 0644 or 0755), and a `# set` line per set. A link is carried as a link: `ctrl-exec-latest.tar.gz`
    on the host is a link to the release file, which is carried too. The call refuses a path the web server would not serve, a name outside `a-z A-Z
    0-9 _ . + @ = , -` and `/`, a link that is absolute or leaves `hps-resources`, a file that is not the size its record says, and a named set
    with nothing to carry (`hps-starter sync`, `hps-pin-fetch` or `hps-bootstrap build` first; with `--all` such a set is skipped, below). The manifest is written to
    `packages/ips-resources/manifest-<sha256>.tsv` (served at `/packages/ips-resources/`; one written more than a day ago and not current is removed at the next
    call), and the call to the host carries its URL, sha256 and size. The dry run writes this one file on the boot server.
How the sha256 is found
:   Never by reading a file that already carries it. In order: the checksum the resource records, when the file that records it is not older than
    the file it describes and the recorded size is the size on disk (`SHA256SUMS` of a pin or an image, `manifest.json` of a starter or repository,
    `FileHash` of a narinfo read from Nix base 32, the `sha256` of a firmware layer in `boot.json`; `images/<name>.sha256` and the narinfo are the
    authority and are used as they stand); then a cache keyed by path, size and mtime (`.ips-resources/sha-cache.tsv` under `hps-resources`);
    and only what neither has is hashed. The process runs at `nice -n 19` (`setpriority`) for the whole call, so the one hash that cannot be avoided,
    a large file with no record, is the lowest-priority load on the boot server and is made once. The verb's notes say how many sums were recorded, cached and
    hashed.
How the host fetches
:   `bootstrap-ips-resources` fetches the manifest from the boot server's HTTP and checks it against the call, then fetches each file from
    `http://<boot server>/<path>`, with curl, as `bootstrap-update` and `bootstrap-ips-image` fetch. A file already there with its size and sha256 is not
    fetched again: the host keeps `.ips-resources/verified.tsv` (path, size, mtime to the nanosecond, sha256) for files it wrote or hashed, and trusts a
    file while size and mtime match; a file the record does not know is hashed at `nice -n 19`; `--recheck` hashes every file. A file is fetched to
    `.<name>.ips-part` beside its place (a part file of an earlier call is continued with `curl -C -`, and a longer one is dropped), checked for
    size and sha256, given its mode and renamed into place; a link is made by rename. A second call of the same sets fetches nothing. A call that
    fails or runs past `--max-seconds` (default 840, under the 900 seconds the dispatcher waits for an agent's reply) says so, and the same call
    continues.
Room
:   Checked before the first byte: the bytes to fetch (per set) and a margin of 64 MiB against the free space of the state volume. The refusal
    names the free space and the need. Nothing to fetch needs no room.
Prune
:   `.ips-resources/<set>.want` records what the last call wanted of each set. Files that record names and the new manifest does not, and that no other
    set's record names, are the files that left the set. The dry run lists them (`stale:`, or `prune:` with `--prune`); `--apply` keeps them, as
    `X` lines of the record, and `--apply --prune` removes them and the directories they leave empty. Only files a call recorded are ever removed.
While the container runs
:   Allowed. A search of `lib`, `bin` and `scripts` finds no supervised program, job or check that opens a file of `hps-resources` for writing:
    the writers are `hps-starter`, `hps-pin-fetch`, `hps-pins prune`, `hps-cnh-publish` and `hps-bootstrap build`, which an operator runs. A file is replaced by
    rename, so a reader keeps the file it has open. No set is refused for a running unit; a call of an operator tool on the same volume while a set is delivered is
    not guarded against.
`ips-seed` and `disk-show`
:   `ips-seed` moves `srv/hps-resources` of the `srv` it replaces into the new `srv` (renames, never copies; gigabytes). The old `srv` is renamed to
    `srv.prev` first, then its `hps-resources` into `srv.new`, then `srv.new` takes the name `srv`, so a failure in between loses nothing; `srv.prev`
    then has no `hps-resources` and there are never two copies. `disk-show` reports each set complete, partial or absent with its size ("The boot
    server on a disk host").

### Not made here

`--empty` is refused and names `--new-cluster`. The container makes an empty `/srv` itself at its start (`hps_system_initialize`: `hps.conf`,
the four base directories and the system registry), but with no active cluster `run-hps.sh` says "No cluster configured - services will not
be started", and only `scripts/cluster-bootstrap.sh` makes a cluster. `--new-cluster` runs that script; nothing makes a cluster inside the
running container.

## The floating boot server

The decision is in `docs/adr/0013-the-boot-server-floats.md`: the boot server runs on one layer host of a segment, the others hold a current replica and
watch it, and a warm one takes over when the active one is gone. Six of its seven pieces are built (1 to 6). The proof on hosts (7) is not. The DR host is
not a piece of the float (ADR 0013, "The DR host").

The boot server records which hosts are its float instances in the host key `ips_float` (`on` or `off`), written by `hps-bootstrap ips-float HOST --enable
--apply` (to `on`, after the layer script succeeded) and `--disable --apply` (to `off`). Every paired layer host gets the state push; only the hosts whose
`ips_float` is `on` are supplied by `hps-ips-warm`, are named by `--move`, and count as "another instance exists" for the update rule. A layer host that
is not a float instance (one that runs the container of another cluster made by `ips-seed --new-cluster`, or has no boot server set up) gets the state push
and nothing else.

### Adding a warm host

A layer host that has never served becomes a warm instance with no `ips-seed` and no `ips-resources` by hand. What a person runs, in this order:

1. The host is deployed, paired and registered with TYPE containing BSL: `hps-bootstrap deploy --host HOST --boot-disk ID --host-address A.B.C.D/PFX
   --boot-nic-mac MAC --apply` (`hps-onboard add --type BSL` first; "Deployment"). Nothing else of the deployment is needed.
2. `hps-bootstrap ips-net HOST --bridge br-NAME --address A.B.C.D/PFX --apply`: the bridge and the address of the container (`IPS_BRIDGE`,
   `IPS_CONTAINER_ADDRESS`).
3. `hps-bootstrap ips-image HOST --apply`: names the boot server image (`IPS_IMAGE`) and sends the archive.
4. `hps-bootstrap ips-float HOST --enable --apply`: the float switch (`IPS_FLOAT=on`) on the host and, once the layer script succeeded, the host key
   `ips_float=on` on the boot server. Only a host with `ips_float=on` is supplied by `hps-ips-warm`; `--disable --apply` sets both to off.
5. Optional: `hps-bootstrap ips-float HOST --rank N --apply` (the lower rank is chosen first at a takeover).

Then the boot server's own loops do the rest: the state push sends the replica, `hps-ips-warm` sends the image and loads it, sends the code
(`ips-seed --code`) and sends the resources (`ips-resources --all`). Both work with no `srv/`: `hps-system/` does not depend on it, and the resources
land in `<state>/resources.warm/`. No `srv/` is made, because a warm host keeps none it does not need and the returning-instance rule archives a `srv/` whose
generation differs from the replica. A seed that makes `srv/` (`ips-seed --from-replica`, `--takeover`, which the float daemon runs at a takeover, and
`--new-cluster`) moves `resources.warm/` to `srv/hps-resources` by a rename when the new `srv/` has none. `hps-bootstrap ips-float HOST` goes from
`ready no` (`float: missing code|image|resources`) to `warm ready` within a few passes of the loop (`ips_warm_sync_seconds`, default 300); the issue
`warm-not-ready` is raised after three intervals. `HPS::Float::Ready` reads the delivery record in `srv/hps-resources/.ips-resources/` and, when that
holds none, in `resources.warm/.ips-resources/`. `t/593-float-warm-no-srv.t`, `scripts/tests/test_bsl4_04_ips_seed.bats`,
`scripts/tests/test_bsl4_08_ips_resources.bats`.

### The planned move

`hps-bootstrap ips-float HOST --move [--apply]` moves the boot server to HOST, the warm instance that becomes active, with no state lost. It is run in the
container of the boot server that serves now (it is a verb of that boot server, not of a layer host). A dry run unless `--apply`: it prints the plan and
changes nothing. With `--apply` it refuses (exit 3, nothing written) unless HOST is a state target (`HPS::State::targets`: a paired host of type BSL that
is not the host `ips_active_host` names) whose float daemon answers, which is warm, ready, not held, not moving and has `IPS_FLOAT=on`, and which hears an
authenticated active beacon from the host this boot server runs on; and unless the state is not frozen by a person (a freeze with another reason than
`move`) and the float key is readable. The dry run also checks, as the user it runs as, what the apply needs from that user, and refuses (exit 3, one line,
nothing frozen) when it is missing: `hps-config` is writable (the freeze and the thaw), and the push has a route (step 2). Then, in this order:

1. `hps-state freeze --reason move` (the function behind it): nothing changes during the move, and the seed on HOST copies `FREEZE`.
2. The state is pushed to HOST (up to 5 tries 3 seconds apart) and the call waits (up to 10 looks 3 seconds apart) until the float
   report of HOST shows that generation as the replica it holds, warm and ready. A failure here thaws what this call froze and stops. Who runs the push
   depends on the user: where the user can read the whole state set (`HPS::State::unreadable` finds nothing; root on the boot server) the call runs
   `HPS::State::push_all` in its own process. Through the operator API the gate runs `hps-bootstrap` as the `ips-admin` profile (root with a short list of
   capabilities, no `CAP_DAC_OVERRIDE`), which cannot read all of the state set, so the call runs `bin/hps-state-push-queued --json --target HOST`, the
   program the gate runs for `hps-state push`: it queues the `state-push` job (open while the state is frozen), the root job runner runs `hps-state push`,
   and the answer comes back as the JSON of `hps-state push --json`. No privilege rule is added for it. A job that does not finish within its wait
   (exit 124) or is refused as a usage error is not tried again. The dry run refuses when the user can read neither route: the state set is not readable
   and the job queue `new/` is not writable by it or the program is missing. The freeze, the thaw and the reading of the float key for the grant run in
   the process as that user (the dry run reads the key and tests that `hps-config` is writable); the grant and the stop calls go through the layer's
   ctrl-exec, not through a file of the state set.
   The generation the move carries is the one the push delivered, not the one the freeze gave: the push job counts what ctrl-exec wrote
   (`HPS::State::count_external`, run by `push_all`) and can move the counter once or twice more. After each push the move reads the generation of this boot
   server again and takes the push as done only when the target holds exactly that generation; the wait, the grant and the output use it. A generation
   that moved again after that read, or while HOST confirmed it, is one more round, within the 5 tries; when the tries are used the move thaws and stops.
   Where the user cannot read the whole state set the move does not run `count_external` itself before the freeze (the job runner, as root, does it).
   Between the push and the stop the generation moves only when ctrl-exec writes in its own files (the sync loop of the container counts them, frozen or not)
   or a registry write gets past the freeze gate; the stop call and the layer script touch nothing of the set. The move reads the generation once more after the
   grant and before the stop call and thaws when it moved. It cannot hold the counter beyond that: a grant for a generation the replica of HOST no longer
   holds is not taken (`grant-generation-mismatch`), it runs out in 120 seconds, and the instance then takes over by the ordinary rule after the takeover wait.
3. A signed grant for HOST: `host`, `from` (the active host), `generation` (the delivered one) and a random `nonce`, authenticated with HMAC-SHA256 under the float key. It is
   not a file of the state set (the state is frozen and pushed already): it is given as arguments of an allowlisted layer script call to HOST,
   `bootstrap-ips-move --grant --from H --generation N --nonce X --mac M --apply`, which stores `<state>/float.grant` with `until` = now + 120 seconds by
   HOST's clock. The script does not check the MAC; the float daemon of HOST does, with the key of its own replica and its own host name. A failure thaws.
4. What will happen and how to check is printed, and then, as the last call, `bootstrap-ips-move --stop-active --apply` on the layer host this boot server
   runs on. It makes the mark `<state>/float.moving` and has systemd stop `hps-ips.service` 5 seconds later (a transient timer of `systemd-run`, so that the
   answer can leave the container first). That stop ends the boot server and this very call: the verb waits at most 15 seconds, a timeout is no failure, and
   the state stays frozen for HOST to thaw. A stop call that is refused thaws the state again. Nothing is called after it.

What the float daemons do:

- The old active host: its daemon sees `float.moving`, treats the stop as planned, does not start the unit again while the mark stands (the decision `held`,
  reason `moving`; it beacons `held`), has the service address taken off the bridge (not the host's own) once the unit is stopped (the stop of the unit does it, `hps-ips-launch stop-post`; the daemon repeats it and says so when it is already gone), and notes its `srv/` as the
  one of a returning instance. The mark goes when another instance is heard `active` (or after 600 seconds with none, when the rules apply again). The
  first replica the host then receives has a generation that differs from its `srv/`: the returning-instance rule archives it
  (`archive/<time>-gen<N>`, the issue `ips-met` with `how=returning`), and the host is warm.
- HOST: its daemon takes the grant when the MAC is right for its own host name, it has not run out, and the replica it holds is the generation the grant
  names. With no active or starting beacon heard in the last three beacon intervals plus one second it takes over at once (`HPS::Float::decide`, the action
  `takeover` with the reason `grant from=H generation=N`): no `ips_float_takeover_seconds` wait, no DHCP probe and no election. It beacons `starting`, runs
  `bootstrap-ips-seed --takeover --apply`, starts `hps-ips.service` (the address and the gratuitous ARP are `hps-ips-launch`'s) and beacons `active`. A grant that
  has a wrong MAC, is for another host or has run out is removed and logged once.
- The new boot server starts frozen (the seed carries `FREEZE`, reason `move`). The last step of the verb, `hps-state thaw`, cannot run on the old boot
  server, so the float daemon of HOST makes it: when HOST is active it writes `<state>/float.thaw` (from the grant, valid 900 seconds) and, when `srv/hps-config/FREEZE`
  has the reason `move`, runs `hps-state thaw` through the container with the mechanism of `ips-op`, called directly for this one fixed command and
  whatever `IPS_OP` says on the host (`ips-op` accepts nothing else when the daemon sets `HPS_IPSOP_FLOAT_THAW=1`). It is tried every 15 seconds, 10 times;
  then the marker of the issue `ips-move-frozen` is logged (the boot server serves frozen; a person runs `hps-state thaw`). A freeze with another reason is
  never thawed here. The log line is `HPS-ISSUE open kind=ips-moved host=<new> from=<old> generation=<n> seconds=<n> severity=warning` (`docs/ISSUES.md`).

Where the code gives a simpler correct order than the ADR's sentence ("on the active instance's side, a final push, stop, and a `starting` grant"): the grant is
made and sent before the stop (the grant outlives the stop by its 120 seconds and the old instance cannot send anything afterwards), the stop is the last call,
and the thaw is the new instance's, not the verb's. `hps-bootstrap ips-float HOST` (against the new boot server) shows `role active`; while a move is under way
the daemon's table and `ips-float` show `float: move moving yes|no   grant yes|no   thaw yes|no`. `t/594-float-move.t`, `scripts/tests/test_bsl4_23_ips_move.bats`.

### What is built

The holder (piece 1):

- `hps-ips-launch start` writes `<state>/live.holder` before the container starts, atomically, with the lines `host=`, `boot_id=` (the kernel's
  boot id of the layer host), `generation=` (of `<state>/srv`) and `since=` (UTC). `stop-post` removes it, also when `ips.env` cannot be read.
- The receiver of the state copy refuses every action while `<state>/live.holder` exists, and says `live.holder exists`. The older
  `<state>/live/.holder` still refuses, with its own text.
- `ips-state-status` prints `holder=yes host=H boot_id=B generation=N since=T` or `holder=no`; its `--json` has `holder` and `holder_file`.
- `bootstrap-ips-prepare` writes `HOST=<HOST_NAME>` into `ips.env` when `bootstrap.conf` has `HOST_NAME`. `hps-ips-launch` gives it to the
  container as `HPS_LAYER_HOST`. At its start the container (`scripts/run-hps.sh`, `bin/hps-ips-float-start`) makes the float key when it is
  missing and records the cluster key `ips_active_host` only when its value differs, so a restart on the same host does not move the
  generation. A container that starts frozen writes neither; `hps-state thaw` runs `hps-ips-float-start` afterwards, and the layer host
  is then read from `/run/hps-layer-host`, which `scripts/run-hps.sh` keeps from `HPS_LAYER_HOST`. `HPS::State::targets` leaves the host named by `ips_active_host` out of the hosts the state is sent to.
- `bootstrap-ips-seed --takeover` is `--from-replica` with no `--ips-generation` and no `--max-behind`: the active boot server is gone and cannot be
  asked. Every other refusal stays: the state volume not mounted, `hps-ips.service` running, no replica, a replica that does not verify, too little room. No
  `hps-bootstrap` verb calls it yet.

The beacon (piece 2):

- The float key is `hps-config/float.key`: 32 random bytes in hex, mode 0600, made once by the boot server at its start. It is in the replicated
  set, so it moves the generation once and every instance holds it. No tool, table or log prints it.
- A beacon is a UDP datagram of at most 512 bytes (`HPS::Float`, core modules only) with the cluster name, host name, role, generation, rank,
  readiness, boot id and a sequence number, authenticated by HMAC-SHA256 under the float key. A packet with a wrong or missing MAC, the name of
  another cluster, a form that does not parse, or a sequence that does not advance for its host and boot id is dropped and counted.
- `hps-ips-float.service` runs `hps-ips-float` on a host that names `IPS_IMAGE`. It sends a beacon every `ips_float_beacon_seconds` (default 2,
  1 to 60) by broadcast to port 7447, bound to the device `IPS_BRIDGE` (default `BOOT_BRIDGE`), and listens there. It writes the peers heard, with the time
  each was heard, to `/run/hps/ips-float.json`, atomically.
- The role is reported by the beacon of piece 2 alone; piece 3 (below) adds the decision. `active`: `live.holder` exists and `hps-ips.service` is active. `warm`: `replica/current` verifies
  against its MANIFEST and holds the float key. `held`: otherwise. The key comes from `srv/hps-config` when active, else from `replica/current`. With
  no key nothing is sent and nothing is checked, and the log says so once.
- `hps-bootstrap ips-float HOST [--json]` (node script `ips-float`, allowlisted, read only) prints the role, the generation, readiness, rank, the
  beacons dropped by reason and the peers heard with their age. `hps-bootstrap ips-status HOST` prints the same under `float:`.

The decision loop (piece 3):

- The switch is `IPS_FLOAT` of `bootstrap.conf`, `on` or `off`, default `off`. With `off` the daemon beacons and reports only and `hps-ips.service` starts
  exactly as before. With `on`, `init` does not put `hps-ips.service` in its start list on that host; it starts `hps-ips-float.service`, which
  decides, once a second, whether this host's boot server runs. A unit that runs when the switch is set is left running. `hps-bootstrap ips-float HOST
  --enable` and `--disable` set it, `--rank N` sets `IPS_FLOAT_RANK` (1 to 999), `--hold` and `--release` make and remove the hold mark; each is a call of
  the layer script `bootstrap-ips-float` (allowlisted), one option at a time, a dry run unless `--apply`, and none starts or stops a unit.
- `hps-bootstrap ips-state-target HOST --off | --on [--apply]` says whether this boot server sends its state to the layer host. `--off` writes the host key
  `ips_state_target=off` in the registry and nothing on the host (a dry run unless `--apply`): `HPS::State::targets` leaves the host out, so `hps-state push`,
  the freeze check and `hps-state-sync` no longer count it, `hps-state status` prints `NAME (MAC): not a state target (ips_state_target off)`, and the
  next pass of `hps-state-sync` resolves a `state-lag` issue open for it. It is for a layer host that runs a boot server of another cluster and refuses every copy.
  `--on` removes the key. `--off` is refused (exit 3) for a float instance (`ips_float` on) and for the host named by `ips_active_host`. Output: `IPS-STATE-TARGET host=NAME state-target=off|on was-state-target=on|off`, with `dry-run` and `DRY-RUN nothing was changed` for a dry run.
- Every rule is one function, `HPS::Float::decide`, which takes the own state, the peers table, the probe's result (the DHCP probe and the holder check), the router check's result, the
  clock, the settings and the decision's memory, and returns one action with a reason: `stay-warm`, `stay-active`, `wait`, `takeover`, `start-alone`,
  `refuse-no-router`, `demote` or `held`. `t/587-float-decide.t` drives it with no network and no systemd.
- A host that hears an authenticated `active` or `starting` beacon, or whose pre-takeover probe is
  answered, does not start its container. The probe is two checks as `bootstrap-ips-prepare` makes them: `hps-dhcp-guard probe` (a DHCP server answers; reason
  `dhcp-answers`) and then `hps-dhcp-guard holder` for the container's address (`IPS_CONTAINER_ADDRESS`, else `IPS_ADDRESS`) on its bridge (another machine
  answers ARP for it; reason `address-answers ip=A.B.C.D mac=M`). An HPS boot server's dnsmasq ignores the DHCP probe, so only the holder check finds
  another HPS boot server. A holder check that could not run (exit 2) counts as no answer, as the DHCP probe's does. A takeover by a signed grant (the planned
  move) makes no probe; and an active instance never asks whether another machine answers for its address (only the meeting of two active instances moves it). The active one is gone after `ips_float_takeover_seconds` (default 20, 6 to 600) with neither signal. The
  candidates are the ready warm instances heard in that time and the instance itself; the winner has the highest generation, then the lowest rank, then the
  lowest host name. A warm instance that is not ready is a candidate only when no ready one exists. A loser waits; when no `starting` beacon from the
  winner follows within 10 seconds it elects again without that host.
- A daemon that decides `stay-warm` because it hears an authenticated `active` peer (`active-heard`) stops its own `hps-ips.service` when `systemctl is-active`
  says the unit is `activating` (it is refused at its start by the holder check and tried again every 15 seconds, which is what the loser of two near-simultaneous
  elections has) or `failed`, and logs `an active instance is heard (host=H) and hps-ips.service is activating, not serving: it is stopped (systemctl stop), so that
  it does not retry`. It does not look again for 30 seconds. A unit that is `active` is not touched by this rule (a serving unit that meets another active instance is
  the meeting, below), and neither is an `inactive` one. The election rules are unchanged. `t/606-float-stop-retrying-unit.t`.
- The winner beacons `starting`, runs `bootstrap-ips-seed --takeover --apply` and `systemctl start hps-ips.service`; `hps-ips-launch start` writes the
  holder file, puts the address on the bridge and sends gratuitous ARP for it (`arping -U -c 3 -I BRIDGE ADDRESS`; a failure is logged and does not stop
  the start). When the unit is active with its holder file the daemon beacons `active`. A seed or a start that fails, or a unit that is not active 300
  seconds after its start was asked for, is given up and decided again after 15 seconds.
- The lone-host rule: a host that has heard no other instance at all since its start, in a cluster whose state names another paired host of TYPE BSL (in
  the registry of the replica or of `srv/`), waits `ips_lone_wait_seconds` (default 120, 10 to 3600) from its start, then makes the probe (the DHCP probe and the holder check) and sends ARP
  requests for the cluster key `network_upstream_router` (three tries, `arping -c 1 -w 2`). An answer means it starts alone (the replica is copied to `srv/`
  first when it is newer than `srv/`); none means `refuse-no-router`, and it asks again every 15 seconds. With no `network_upstream_router` set it starts
  after the wait and logs the marker of the issue `ips-lone-no-router`. A cluster that names no other layer host starts at once.
- An active instance (the holder file, the unit active) that hears an `active` beacon from another host keeps serving when its generation is higher, or
  equal with the lower rank, or equal with the lower host name; the other one stops its unit (`systemctl stop`) and becomes warm ("The meeting of two
  active instances and the returning instance", below).
- `--hold` makes `<state>/float.hold` on the state volume: the instance beacons `held`, takes no part in an election, never takes over and never starts
  alone, and a container that runs is not stopped. `--release` removes it.
- The daemon reads the cluster keys `ips_float_takeover_seconds`, `ips_lone_wait_seconds`, `network_upstream_router` and `ips_float_beacon_seconds`
  from the state it holds (`srv/hps-config` when active, `replica/current` when warm), as it reads the cluster name and the beacon interval. A value
  outside its range is the default.
- The issues `ips-takeover` (who took over, from whom, both generations and the seconds from the last beacon of the old one) and `ips-lone-no-router` are
  logged by the daemon as one `HPS-ISSUE` marker line each, which the layer's log forward (`hps-ips-float` is among the units it follows) takes to the boot
  server, whose rules key them (`docs/ISSUES.md`). The layer has no register of its own.
- `hps-bootstrap ips-float HOST` and the `float:` group of `ips-status` also print the switch, the hold, the last decision with its reason and its age,
  and the last election (the winner and the candidates).

The meeting of two active instances and the returning instance (piece 5):

- The loser of a meeting (`demote`) stops its unit, and the daemon waits until the unit is stopped and `<state>/live.holder` is gone (it asks for the stop
  again every 60 seconds). Then, in this order: it takes the service address off the bridge (`ip addr del ADDRESS dev IFACE` of `<state>/ips.env`), and
  only when that address is not the host's own (`HOST_ADDRESS`; the layer's own address stays); with `ips_meeting_rule=person` it makes the hold mark;
  it moves `<state>/srv` to `<state>/archive/<UTC time>-gen<N>` (`N` is the generation of that `srv/`; a rename on the one volume; a suffix `-2` is added
  when the name exists) and writes `<state>/archive/<same name>.meta`: host, its generation, the winner's host and generation, `how` (`meeting` or
  `returning`), the rule, the time, the size and what became of `hps-resources`.
- `srv/hps-resources` is large and is not state. It is not in the archive: the fresh `srv/` that is made in the place of the old one holds it, moved back by
  a rename (never a copy), and nothing else. The next seed (`bootstrap-ips-seed`, which keeps `srv/hps-resources` across a seed) and the next delivery of
  resources find it where they always do, and a `srv/` of that form is not a seeded one (it has no float key).
- The difference report. When the next replica has arrived from the winner (the replica verifies and its generation is at least the generation the
  winner beaconed at the meeting), the daemon writes `<archive>.diff`: one line each for the files of the state set (`hps-config` and `ctrl-exec`, by the
  rules of the copy, `HPS::State::Receive::in_set`) that exist only in the archive (`only-archive`), only in the replica (`only-replica`) or differ
  (`differ`), by percent-encoded path, then a line of counts. Files are compared by size and then sha256; no content is in the report; nothing is merged.
- One marker line, `HPS-ISSUE open kind=ips-met host=H with=WINNER how=meeting|returning generation_own=N generation_with=M archive=PATH severity=warning`,
  is logged per archive (`docs/ISSUES.md`). The loser stays held with `ips_meeting_rule=person` until `hps-bootstrap ips-float HOST --release --apply`; with
  `auto` (the default) it is warm at once and takes the winner's push.
- A returning instance: when the float daemon starts on a host that is not active and holds a `<state>/srv` with a float key and a cluster name and no
  `live.holder`, it notes that. When the first replica it receives (the replica held changes, or it is at least the generation of the active instance it
  hears) has another generation than that `srv/`, or the same generation and other content, `srv/` is archived in the same way (`how=returning`) and the
  report is written at once. With the same generation and the same content nothing is archived and the log says so. A host that starts its own container
  first (a takeover, or alone) is not a returning instance.
- The crash return: a stop that ran no `stop-post` (a power loss, a hard stop of the machine) leaves `<state>/live.holder` behind, and the receiver refuses
  every copy while that mark stands. A float instance that finds the mark with its unit not running, and hears an active instance (the condition of the
  decision `stay-warm`, `active-heard`), is a returning instance: it removes the mark, notes its `srv/` as above and receives copies again. The `srv/` is
  archived by the same rule when the first replica arrives (`how=returning`, one `ips-met` marker line). The log says `the holder mark ... of an earlier run
  is there, the unit is not running and another instance is active`. The float daemon of the host that returns first and alone hears no active instance and
  changes nothing: it starts from `srv/` by the lone-host rule or the election as before (the replica is copied over `srv/` only when it is newer), and the
  start writes the mark again. A running unit keeps its mark and its receiver refuses as before.
- `ips_state_keep_archives` (1 to 20, default 3) bounds the archives: when a new one is made, the older archives that this code made (those with a `.meta`),
  beyond that count, are removed oldest first with their `.meta` and `.diff`, and the newest never. Archives made by `hps-state archive` are neither counted
  nor removed. Nothing else removes an archive.
- `hps-bootstrap ips-float HOST` (and `--json`) lists the archives: name, generation, size and whether a report exists (`float: archive NAME generation N
  size B diff yes|no`).
- The layer carries `HPS::Float::Archive` beside `HPS::Float` (`bootstrap/perl-modules`); the rules of the state set moved from `HPS::State` to
  `HPS::State::Receive` (core modules only), which `HPS::State::in_set` calls.

Warm readiness (piece 4):

- A warm instance is ready (the `ready` flag of its beacon is `yes`) only when four things hold: the replica verifies and holds the float key; the code is there
  (`<state>/ips-seed.meta` names `code_sha256` and `<state>/hps-system/scripts/run-hps.sh` is executable); the image is in the container store
  (`bootstrap.conf` names `IPS_IMAGE` and `IPS_IMAGE_SHA256`, and `<state>/image-loaded`, written by `bootstrap-ips-load`, records that the archive of that
  sha256 is loaded, with the image id the store gave it); and the resources are complete (`<state>/srv/hps-resources/.ips-resources/complete`, written by
  `bootstrap-ips-resources` when a delivery ends `state=complete`, names the sets and the manifest, and every file, directory and link that the sets'''
  `.want` records list is there). The float daemon looks at the last three every 20 seconds (`HPS::Float::Ready`, core Perl only, carried by the layer);
  an active instance is ready as it was. A warm instance that is not ready is a candidate in an election only when no ready one exists.
- A returning instance (a host that held a `srv/` as active, above) is also not ready while it has received no replica since: the replica it holds is older
  than what it served and than what the active instance holds, and a takeover from it would start from old state. `hps-bootstrap ips-float HOST` says
  `float: missing replica: no replica has been received since this host stopped serving (it holds generation N, its srv/ is generation M)`, and the issue
  `warm-not-ready` follows from the existing rule. It is ready again when a replica has been received (the first push after the mark is gone). The rule uses
  no generation distance: no setting names a tolerance (`--max-behind` of `ips-seed` is an option of that verb, default 5, and its takeover form takes none).
- `hps-bootstrap ips-float HOST` shows what is missing: `float: missing code|image|resources: <why>` for each, or `float: warm ready: ...`; `--json` has
  `missing[]` (`item`, `why`) and `has` (the code id, the sha256 of the image archive and the manifest sha256 that the host holds). `ips-status` prints
  the same lines in its `float:` group.
- `hps-ips-warm` (`bin/hps-ips-warm`, a supervisor program of the boot server container beside `hps-state-sync`, stopped by the stand-down) makes a pass
  every `ips_warm_sync_seconds` (30 to 86400, default 300, read at every pass). For each float instance (a target of `HPS::State::targets` whose host key
  `ips_float` is `on`, set by `ips-float HOST --enable --apply`; the other targets get the state push and nothing else) it reads the target'''s float report
  and sends what is missing or another version: the image (`ips_image` apply, the function of `ips-image HOST --apply`, then `ips_load`, which runs
  `bootstrap-ips-load --apply` so that the image is in the store before a takeover; the script runs `podman load` as a transient unit of systemd
  (`systemd-run --wait --collect --pipe`, with `CONTAINERS_STORAGE_CONF` of the state volume), because the agent's executor keeps only the profile's
  capabilities, which hold no `CAP_SYS_CHROOT`, and podman unpacks the layers in a chroot; the exit status and the output come back to the caller. A
  failed load prints the first 40 lines of podman's error output on stderr and to the journal under the tag `bootstrap-ips-load`), the code (`ips_seed` with `code`, the function of `ips-seed HOST --code
  --apply`, only when the id of the code tarball of this boot server'''s own tree differs from the target'''s) and the resources (`ips_resources` with `all`,
  only when the sha256 of the manifest differs from the one the target recorded or the target lacks files). One target and one transfer at a time, in
  that order. A failed step does not stop the next one for the same target: the image, the code and the resources do not depend on one another, so
  the others are still sent in the pass and all the failures are in the log line. The output of a failed step is kept to 300 characters, the first
  150 and the last 145 with ` ... ` between (the cause of a failure is at the top of a tool's output). A failure for one target is logged and the others go on; the target is left alone for twice the interval, then four times, at most 3600
  seconds, and the failures start again from none after a pass that works. Nothing is done while `FREEZE` or `STANDDOWN` is in the config base, or with
  no float instance (a cluster where no host has `ips_float=on` runs the loop with nothing to do and logs nothing per pass).
- The issue `warm-not-ready` (`docs/ISSUES.md`) is opened by the loop, on the active boot server, for a target not ready for more than three times
  `ips_warm_sync_seconds`, and resolved when the target is ready.

Tests: `t/591-float-ready.t`, `t/592-float-warm.t`, `scripts/tests/test_bsl4_22_ips_warm.bats`.

Tests: `t/585-float-beacon.t`, `t/586-float-daemon.t`, `t/587-float-decide.t`, `t/588-float-takeover.t` (five daemons on loopback with shims for the seed,
`systemctl`, the probe and `arping`: the active one stops beaconing and exactly one of the others takes over), `t/589-float-archive.t` (the move, the
report, the list and the retention), `t/590-float-meeting.t` (five daemons: two losers, one with each rule, a returning instance that archives and one with
equal content that does not), `scripts/tests/test_bsl4_21_ips_float_archive.bats`, `t/538-bootstrap-ips-verbs.t`,
`scripts/tests/test_bsl4_19_ips_holder.bats`, `scripts/tests/test_bsl4_20_ips_float_switch.bats`, `t/391-state-copy.t`, `t/393-state-targets.t`,
`t/394-bootstrap-state-scripts.t`, `scripts/tests/test_bsl4_04_ips_seed.bats`, `scripts/tests/test_bsl4_07_ips_status.bats`.

### What is not built

- The DR host is not built and is not a piece of the float. By the owner's ruling of 10 December 2026 (ADR 0013, "The DR host"): a person activates it, when
  a human decides to invoke the DR plan; the float has no DR form, and a DR host is never a float instance and never takes over by itself. The backup means is
  not yet defined, so the DR host is the last component to be built.
- The proof on two test layer hosts (piece 7) is not made. The planned move and the update rule (piece 6) have run only against shims of the layer's
  calls (`t/594-float-move.t`, `t/522-bootstrap-update-verb.t`) and on no host; the time from the stop call to a serving instance is not measured. The
  thaw after a move goes through the container whatever `IPS_OP` says; when it fails in 10 tries the new boot server stays frozen, serves and boots known
  nodes (the issue `ips-move-frozen`), and a person runs `hps-state thaw` on it.
- After a move the old host archives its `srv/` when the first replica it receives has arrived (`t/590-float-meeting.t` covers the archive); the archive of
  that case after a move is not driven end to end by a test.
- With `IPS_FLOAT` off, `hps-ips.service` starts as it did: when `init` starts it, with `bootstrap-ips-prepare` refusing while another DHCP server
  offers or another machine answers for the container's address. Nothing turns the switch on by itself: a person runs `ips-float HOST --enable` on each host.
- The image is loaded into the store by the loop; the float daemon trusts the record `image-loaded` and does not ask podman. An image removed from the store
  by hand stays recorded until the next `bootstrap-ips-load`.
- The code is compared by id (the sha256 of the tarball of this boot server'''s tree, made at the pass): a target that holds the same id is not sent it.
  The beacon says ready for a code that is there, not for the same code as the active instance'''s; the loop is what keeps it the same.
- After a meeting or a return, a replica that has the generation of the archived `srv/` and other content is refused by the receiver as a split ("the two
  states have the same generation and differ"); `hps-state resync` does not exist (`docs/STATE.md`, "After a split"). Two instances that both start at the
  same moment are met by the rule above once both are active.
- A hold on the state volume is a file: a host whose state volume is not mounted has no hold, and no replica either, so it starts nothing.
- The time from the loss of the active one to a serving one is not measured (piece 7): the bound, one probe, the seed, the unit's start and the image's
  load are in it.

## The cluster VM

A disk host runs one virtual machine above the layer, the cluster VM. It holds the host's data disks whole, network-boots the stock starter and is
a storage host of the cluster like any other (`plans/steps-12-14-design.md`, "The cluster VM"). The layer defines and starts it from a record on
its own boot disk, so that it starts with no boot server answering: the boot server may be the container of this very host, or the twin's, or
not up yet.

### The record and the verb

`hps-bootstrap cluster-vm HOST --mac MAC --disk ID [--disk ID ...] [--memory MIB | --reserve MIB] [--vcpus N] [--bridge br-NAME] [--apply]` makes
the record on a deployed host (TYPE BSL), as the other verbs of "The boot server on a disk host" do: through ctrl-exec, a dry run unless
`--apply`, each refusal one line before any write (exit 3). `--remove [--apply]` takes the VM away again, and `--status` reads.

Where | Key | What
:--- | :--- | :---
registry, record of the bootstrap host | `cluster_vm` (JSON) | `registry_mac` (12 hex digits), `nic_mac` (`aa:bb:cc:dd:ee:ff`), `memory_mib`, `vcpus`, `bridge` and `disks`, the whole disks by stable id in the order the VM sees them. The VM has one MAC, so `registry_mac` and `nic_mac` are the one address in two forms
registry, record of the VM | `bootstrap_host` | the registry MAC of the bootstrap host that runs it
`bootstrap.conf` of the host | `CLUSTER_VM_REGISTRY_MAC`, `CLUSTER_VM_NIC_MAC`, `CLUSTER_VM_MEMORY_MIB`, `CLUSTER_VM_VCPUS`, `CLUSTER_VM_BRIDGE`, `CLUSTER_VM_DISKS` (the ids, comma separated) | the copy the layer starts the VM from

The verb writes the three places in this order: the registry refusals (nothing is asked of the host yet), the host's dry run of
`bootstrap-cluster-vm` (every check that needs the host; nothing is written), then, with `--apply`, the registry, then `bootstrap-cluster-vm
--apply` on the host (`bootstrap.conf`, the old file kept as `bootstrap.conf.prev`, and `hps-cluster-vm.service` started without waiting for
it). A host that does not take the record puts the registry back as it was. The registry is written through the registry API
(`HPS::Registry`), never by hand-written files, and each of the three keys is in `docs/REGISTRY-KEYS.md`.

`bootstrap_host` is written when the VM's record exists. The VM is not in the registry before it first network-boots: the boot server holds a
MAC it does not know, and a record made earlier would not be held, audited and assigned as "The VM in the registry" says. The first run therefore
writes `cluster_vm` and the host's file, says so, and the same verb run again (same arguments, no other effect) writes `bootstrap_host` once
the VM is held.

Defaults. `--memory` is the host's RAM less `--reserve`; `--reserve` is the cluster key `bootstrap_reserve_mem_mib`, else 8192 MiB, which is the
figure `host-reserve-apply` keeps for a base host (`BASE`) and so the budget `vm-start` counts guests against (`machine.slice` `MemoryMax`).
8192 is a working default and is not established ("What is not established"). `--vcpus` is every CPU of the host, `--bridge` is `BOOT_BRIDGE`
(`br-prov`). The memory is worked out once, by the host, when the record is made, and is written into the record: a later change of the cluster
key changes no record.

The refusals, before any write:

Refusal | Decided by
:--- | :---
a disk that is one of the layer's own: the boot disks, the state volume, `hps-persist`, an ESP, the recovery device (the partitions and arrays `disk-show` shows with the labels `hps-boot`, `hps-boot-b`, `hps-persist`, `hps-esp`, `hps-bios`, `hps-state` and `RECOVERY_LABEL`, `STATE_DEVICE`, and what `hps-persist` is mounted from, each followed down to its whole disks); and a layer whose own disks cannot be told | the host
a disk id that is not under `/dev/disk/by-id` or is not a whole disk (a partition, an array, a mapped device) | the host
memory above the host's RAM, above the guests' budget of the host (`guest_mem_max_mib` of `/run/hps/host-reserve`), or under 1024 MiB; vcpus above the host's | the host
a change of a VM that runs (the unit is active, or `virsh domstate` is not `shut off`); the same record again is accepted while it runs | the host
a MAC that another host record holds: listed as a NIC of another host, the cluster VM of another bootstrap host, the VM record linked to another bootstrap host or of TYPE BSL, or the bootstrap host's own | the registry
a changed MAC of an existing record, and disks that are not the old list in the old order with more after it (the VM names its disks by position and derives its ZFS host id from the MAC, so either would change what a pool on them is called; to start again take the VM away first) | the registry
a MAC that is not unicast or is the boot NIC's, more than 8 disks, a disk twice, a bridge that is not `br-NAME`, `--memory` with `--reserve` (exit 2) | the verb and the host

A record in the registry under the MAC given is the machine with that MAC (a host is its MAC), so it is accepted when it is linked to this host
or to none (the VM held before the link, or one that `--remove` took away and that is added again, which is how a change is made); the dry run says
which record it is and its TYPE and STATE.

`--remove` stops `hps-cluster-vm.service` if it runs (an ordered shutdown, bounded; see below), removes the `CLUSTER_VM_*` keys, and removes
`cluster_vm` and `bootstrap_host` (a `bootstrap_host` that names another host is left). No disk is touched. The record of the VM stays in the registry, as
a host, and the definition of the VM stays in libvirt; the next start of a VM with the same name replaces it.

### The unit

`hps-cluster-vm.service` is a `oneshot` unit with `RemainAfterExit`. `init` starts it, in the same `systemctl start` as the boot server's unit, when
bootstrap.conf holds `CLUSTER_VM_NIC_MAC` and the host runs from its disks (a RAM-booted deployed host starts none of the layer's units). It is
ordered after `hps-ips.service`, `hps-bridges.service` and `libvirtd.service` and requires none of the first: with `IPS_IMAGE` set the boot server's
container is started first (when `init` starts both), and a host with no container, or whose container fails, still starts the VM.

`cluster-vm-ensure start` waits, bounded (90 s), for each disk under `/dev/disk/by-id` and for the bridge, naming what is missing, then runs the
existing node scripts:

```
vm-define cluster-vm --boot network --memory M --vcpus N --net BRIDGE --mac MAC --host-disk ID1 --host-disk ID2 ...
vm-start cluster-vm
```

`--host-disk` is `vm-define`'s option for a whole disk of the host (the path `/dev/disk/by-id/<ID>`, the checks of "not mounted, not a member of an
array or pool, not another guest's", repeated at `vm-start`, and no write to it); the serials are `cluster-vm-d1`, `cluster-vm-d2` by position, which
is the order of the record. The CPU is host-passthrough, the NIC boots first (OVMF netboot), then the disks. A VM that runs is left as it is; a
definition that differs from the one in libvirt is made again with `--replace`, which `vm-define` does only while the VM is shut off. The firmware paths
are those of `/etc/default/hps-bootstrap` (`HPS_OVMF_CODE`, `HPS_OVMF_VARS`: the Debian ones; "The layer at run time"), and the kernel option that exposes
nested virtualisation is `layer-init`'s (`KVM_NESTED`, default `yes`): the shared node scripts are unchanged.

`cluster-vm-ensure stop` is `vm-stop cluster-vm --timeout 180 --force`: an ACPI shutdown, a power off only when the VM has not stopped in 180 seconds
(longer than the 103 seconds the pool export took with eleven guests). The unit's `TimeoutStopSec` is 270. The unit stops before `libvirtd.service`
and the bridges, and a shutdown of the host waits for it.

### The VM in the registry

The VM is an ordinary host. Its first network boot is not known to the boot server, which holds it and serves the audit image; the audit sees the
virtual hardware (virtio disks `cluster-vm-d<N>`, the NIC, the memory). The operator assigns it as any host: `hps-onboard assign <mac> --type SCH
--profile STARTER --os x86_64:nixos:26.05` (the type is whatever the operator assigns: compact mode adds `TCH`); it boots the stock starter with the
node bundle, pairs and takes its storage hook as a thin host does. The registry holds nothing that says "cluster VM" in its type; `bootstrap_host` is the
one link.

### Reading it

`hps-bootstrap cluster-vm HOST --status` runs `cluster-vm-status` (allowlisted, no argument, read only): the record, whether each recorded disk is
present under `/dev/disk/by-id` (`disk 1: <id> present=yes`), the state of `hps-cluster-vm.service` and the state of the VM (`virsh domstate`), and a
last line `CLUSTER-VM-STATUS record=yes unit=active vm=running disks=2/2`. `hps-bootstrap disk-show HOST` prints the same report in its section
`cluster-vm`.

Both also print one line, `virtualisation:`, that says whether the VM runs with hardware virtualisation. The libvirt domain says what it asks for (the `type` of `<domain>` in `virsh dumpxml cluster-vm`: `kvm` or `qemu`), `/dev/kvm` says whether the layer can give it, and the nested setting the layer applied (`KVM_NESTED`, written by `layer-init`) is read back from `/sys/module/kvm_*/parameters/nested`:

- `virtualisation: kvm (nested Y on this host)`, or `nested N`, or `nested unknown` when no `kvm_*` module has the setting: the domain is `kvm` and `/dev/kvm` exists.
- `virtualisation: emulated (no /dev/kvm)`: the domain is `qemu` and there is no `/dev/kvm`. With `/dev/kvm` it reads `emulated (domain type qemu; /dev/kvm exists)`.
- `virtualisation: kvm asked for, no /dev/kvm (the VM cannot start)`: the domain is `kvm` and the layer has no `/dev/kvm`.
- `virtualisation: not known (...)`: the VM is not defined or `virsh` is not there; the line still says whether `/dev/kvm` exists and the nested setting.

`vm-define` always writes `<domain type='kvm'>`, and it does not look for `/dev/kvm`: it neither falls back to emulation nor refuses. On a host with no `/dev/kvm` the VM is therefore asked for as `kvm`; it cannot run with that, and the third line above is what is printed for a VM that is defined. The `emulated` lines are for a domain defined by other means. `vm-define` is not changed here.

### Taking over the host's pool

A disk host that was a bare storage host (a record with `storage_pool`, `storage_state`, `storage_exports` and a key `enc` in the keysafe
under its MAC) and becomes the two layers has its pool on the very disks the cluster VM is given. The VM is a host record of its own with its
own MAC. Without help it cannot take the pool over: ZFS refuses to import by name a pool that was left active under another host id
(`storage-pool-import` never forces; the host id is derived from the host key MAC and cannot be set), the keysafe holds the pool's key under
the old MAC only (`up` refuses with `notfound` for a record with no key, and `create` would make a new one), and the pool, its exports and the
redundancy note are keys of the old record.

`hps-storage <to-host> adopt-pool --from <from-host> [--apply]` moves the pool from the record that made it to the record of the VM, and
back. It is a dry run unless `--apply` (as `hps-bootstrap ips-seed`; `--dry-run` is accepted and does not go with `--apply`). The dry run prints
the checks, every node call, the key copy, every registry write and the list of what the adopt leaves stale, and changes nothing: no registry
key, no keysafe file, no node script (the two pings that ask whether an agent answers are the only calls).

Order of work, before the disks are handed over:

1. On the bare host, `hps-storage <from-host> down` and then stop its use of the disks (the host is replaced by the layer). Its agent stops
   answering when the layer runs.
2. `hps-bootstrap cluster-vm` with the disks, the VM boots, is assigned and pairs ("The VM in the registry"), and `bootstrap_host` links it.
3. `hps-storage <vm> adopt-pool --from <old-host>`: the dry run, then the same with `--apply`.

The checks, each a named refusal (`adopt-pool refused (NAME)`, exit 3) that writes and calls nothing:

Name | Refused when
:--- | :---
`same-host` | the two hosts are one
`from-no-pool`, `from-no-state`, `from-no-key` | the old record lacks `storage_pool`, `storage_state`, or a keysafe `enc` key
`to-has-pool`, `to-has-key` | the new record has a pool of its own, or a key that is not the old record's (the VM was given a pool or a key by another route)
`already-adopted` | the old record has `storage_adopted_by` or `storage_adopted_from` already, or the new record carries a marker of another move
`not-same-machine` | the registry does not show the two records to be the two layers of one machine (below)
`to-not-paired`, `to-agent-silent` | the new record has no `ctrl_exec_paired_at`, or its agent does not answer
`from-pool-active` | the old record's `storage_state` is not `down` and its agent still answers: its pool may be imported there
`to-no-address`, `to-no-storage-address` | an export portal cannot be given an address on the new host (no `IP`; or the cluster has storage networks and the new host is not an SCH or TCH with an address on the network of the old portal)
`to-pool-imported` | the node says the pool is imported on the new host and no adopt of this pool began (nothing is changed)

How "the same machine" is established. The deployment does not turn a bare-metal record into the bootstrap host's record: `hps-onboard add --type
BSL` refuses a MAC the registry holds (as a host key or among the NICs of a host), and `hps-bootstrap deploy` writes no `TYPE`. The bootstrap host
is therefore a record of its own, and the registry holds one link only, the one the verb checks first: the VM's `bootstrap_host` names a record of
TYPE BSL whose `cluster_vm.registry_mac` is the VM (both directions). The second link is that the bootstrap host and the old record are one machine
by the registry's own definition of a machine: they are the same record, or the NIC list (`macs`, which the MAC index gives to one host) of one
holds the key of the other. Both are required, in the direction of the work (the VM is the new record) or, for the way back, in the other (the VM is
the old record). When either is missing the verb refuses with `not-same-machine` and says which link it looked for. The verb guesses nothing
from names, addresses, disk lists or pool names.

With `--apply`, in this order, each step idempotent:

1. A note in the new record's `storage_last` (`op adopt-pool`, `ok 0`, `from`), so that a rerun after a failure is recognised.
2. `storage-pool-adopt <pool> --force-foreign` on the new host (a node script; below).
3. The pool key is copied from the old MAC to the new MAC inside `HPS::Keysafe` (`copy_key`: the same permission checks as its other writes, the
   copy confirmed to the other disk hosts as a new key is). The key is in no argument, no log line and no plan.
4. On the new record: `storage_pool`, `storage_redundancy` (as the old record has it, or none), `storage_exports` with the portals rewritten to the
   new host's address on the same storage network by the function that gives a new disk's export its portal
   (`HPS::Workload::Tenant::host_storage_address`; an old portal outside the storage networks becomes the new host's `IP`), and `storage_state`
   `down`.
5. `storage_adopted_by` (the new MAC) on the old record and `storage_adopted_from` (the old MAC) on the new one. Every other key of the old
   record stays, and so does its keysafe key.
6. One `HPS-EVENT` line (`kind=storage state=done`).
7. The ordinary `up` of the new host: `storage-pool-import`, `dataset-unlock` with the copied key (as for any storage host) and every export.

A rerun after a failure between any two of these completes the work: the journal note (step 1) and the markers (step 5) say how far it went, and
a key or a pool that the new record already holds must be the old record's, else the rerun is refused. A failure inside step 7 leaves both markers; a second adopt is refused with
`already-adopted`, and `hps-storage <to-host> up` finishes it.

`storage-pool-adopt <pool> [--force-foreign]` is the node side and the one forced read-write import of the product (`storage-pool-destroy` and
`storage-pool-inspect` already force theirs, for their own work; `storage-pool-import` never does). It lists `zpool import -d /dev/disk/by-id`;
refuses unless the pool is there, ONLINE, with every device present and no leaf missing, unavailable, faulted, offline or removed; refuses a pool
imported on the host already; reports the state and the last host id and name where the listing or ZFS's refusal shows them; tries the plain
import (`-N`, no mount); and only when ZFS asks for force and `--force-foreign` is given runs `zpool import -f -N`. Without the flag it reports
whether ZFS asked for force (`force-needed`, exit 3). The verb passes the flag after the checks above, in `--apply` only.

The way back (the VM is removed again, and the bare machine runs the pool): with the VM stopped and its agent silent, `hps-storage <old-host>
adopt-pool --from <vm>`. The marker rule lets exactly this pair through: the VM has `storage_adopted_from` naming the target, the target has
`storage_adopted_by` naming the VM, the keys are equal and the pools are the same. The key is already held (nothing is copied), the exports get the
old host's portals again, and both records are marked the other way. After that both hosts carry both markers and a further adopt in either direction
is refused with `already-adopted`; the registry holds no verb that clears the markers.

What the verb does not do:

- It renames no host. Workload legs name the old host (by name or MAC), and a leg's `iqn` embeds the host name
  (`iqn.2026-11.hps.<cluster>:<host>:<workload>-<vm>-<disk>`); they are not rewritten.
- It re-points no mirror leg on other hosts: a remote leg's `portal` as stored is the old export's address and goes stale (the iSCSI target
  itself keeps its IQN, and the new host exports it).
- It does not touch the open `pool-no-redundancy` issue (keyed by the old host's name), the I/O figures, or the old record's exports and
  `storage_state`.

The dry run lists, for the next piece of work, every workload record, kept-disk record and stored definition whose legs name the old host
(host, pool, dataset, iqn and portal as stored), every export with its initiator, and what would go stale in each: `host`, `portal`, a name inside
the `iqn` or the initiator.

## Host VMs

A disk host runs either one cluster VM ("The cluster VM") or several named host VMs, never both. The host VMs are the form for a machine whose layer
runs the machines of the cluster directly, at one level: for example two storage hosts and three compute hosts on one physical machine. Each host
VM network-boots from the boot server, the container on the same host or another, as the cluster VM does, and is onboarded and assigned as a host
of the registry (`hps-onboard assign <mac> --type SCH ...` for a storage host, `--type TCH` for a compute host; "The VM in the registry"). A storage
host holds whole disks of the machine. A compute host holds none and boots into RAM.

### The record and the verbs

Verb | What it does
:--- | :---
`hps-bootstrap host-vm-add HOST NAME --mac MAC --memory MIB --vcpus N --order N [--disk ID ...] [--bridge br-NAME ...] [--reserve MIB] [--smbios-vendor TEXT --smbios-product TEXT [--smbios-serial TEXT]] [--apply]` | makes the record of one VM and starts its unit
`hps-bootstrap host-vm-change HOST NAME [--memory MIB] [--vcpus N] [--order N] [--disk ID ...] [--bridge br-NAME ...] [--reserve MIB] [--smbios-vendor TEXT] [--smbios-product TEXT] [--smbios-serial TEXT | --no-smbios] [--apply]` | changes a record; what is not given is kept
`hps-bootstrap host-vm-remove HOST NAME [--apply]` | stops the unit and takes the record away
`hps-bootstrap host-vm-start HOST NAME [--apply]` | starts the unit of one VM
`hps-bootstrap host-vm-stop HOST NAME [--apply]` | stops the unit of one VM: an ordered shutdown, bounded; the VM starts again at the next start of the host
`hps-bootstrap host-vm-resume HOST NAME [--any-reason] [--apply]` | resumes a VM that libvirt has paused (`virsh resume`) and needs it running after a short settle; "A paused host VM" gives the refusals
`hps-bootstrap host-vm-list HOST` | reads: each record, its unit, its VM and why it is not running, its disks and its virtualisation (`host-vm-status`); changes nothing
`hps-bootstrap host-vm-console HOST NAME [--lines N] [--qemu]` | reads: the tail of the serial console log of one VM (`vm-console-log`; N is 1 to 2000, default 200), or with `--qemu` the QEMU process log; changes nothing; exit 4 when the host has no such log

Each verb follows `cluster-vm`: through ctrl-exec, a dry run unless `--apply` (`list` reads only), each refusal one line before any write (exit 3), a
value that is not one exit 2, the registry refusals before the host is asked anything, the host's dry run before the registry is written, and the
registry put back when the host does not take the record. `NAME` is 1 to 17 characters of `a-z`, `0-9` and `-`, so that the serials of the VM's disks
(`NAME-d1`, `NAME-d2`) fit the 20 characters a virtio disk allows.

Where | Key | What
:--- | :--- | :---
registry, record of the bootstrap host | `host_vms` (JSON array) | one object per VM: `name`, `order`, `registry_mac`, `nic_mac`, `memory_mib`, `vcpus`, `bridges`, `disks` and, when given, `smbios`
registry, record of each VM | `bootstrap_host` | the registry MAC of the bootstrap host that runs it (the key the cluster VM's record has)
the host, `hps-persist/host-vms/NAME.conf` | `HOST_VM_NAME`, `HOST_VM_ORDER`, `HOST_VM_REGISTRY_MAC`, `HOST_VM_NIC_MAC`, `HOST_VM_MEMORY_MIB`, `HOST_VM_VCPUS`, `HOST_VM_BRIDGES`, `HOST_VM_DISKS`, `HOST_VM_SMBIOS_VENDOR`, `HOST_VM_SMBIOS_PRODUCT`, `HOST_VM_SMBIOS_SERIAL` | one file per VM, in the format of `bootstrap.conf`, the old one kept as `NAME.conf.prev`

The record has what the cluster VM's has, with a name and an order added. `order` is a number from 0 to 99 and is always given: the VMs of a lower
order start first, so a storage host takes a lower number than a compute host. `bridges` replaces the single `bridge`: the bridges the VM's NICs
join, in NIC order, 1 to 4, default the boot bridge (`BOOT_BRIDGE`, `br-prov`) as the cluster VM's is. The first NIC has the fixed `nic_mac` and boots
from the network; each other NIC gets a MAC from libvirt. `disks` is the ordered list of whole disks by stable id, 0 to 8, in the order the VM sees
them; none is the case of a compute host. `--memory`, `--vcpus` and `--order` have no default, because several VMs share the host.

`smbios` is the system manufacturer, product name and serial the guest reports, with the rule of a workload definition's `hardware.smbios`: `vendor` and
`product` together, `serial` alone optional, each 1 to 63 of letters, digits, space, `.`, `_` and `-`, starting with a letter or digit. `--smbios-vendor`,
`--smbios-product` and `--smbios-serial` give them; `host-vm-change` keeps what it is not given and `--no-smbios` takes them away. They are kept in the
registry record and in the record file (a space as `%20`), and `host-vm-ensure` passes them to `vm-define --smbios` as the workload path does, so a
machine moved from a workload to a host VM keeps the identity its audit recorded. A change of them is a change of the record and is refused while the VM
runs. `host-vm-list` shows them for each VM.

`bootstrap_host` is written when the VM's record exists, as for the cluster VM: the boot server holds a MAC it does not know when the VM first
network-boots, and the same verb run again (same arguments, no other effect) writes the link then.

### What is refused

Refusal | Decided by
:--- | :---
a host that has a cluster VM (`cluster_vm`, `CLUSTER_VM_*`), and `cluster-vm` on a host that has host VMs | the registry and the host
two VMs that name the same whole disk | the registry and the host
a disk that is one of the layer's own (boot disks, state volume, `hps-persist`, an ESP, the recovery device: the same reading as for the cluster VM), a disk id that is not under `/dev/disk/by-id` or is not a whole disk | the host
the memory of all the host VMs together above the host's RAM less the layer's reserve (`--reserve`, else the cluster key `bootstrap_reserve_mem_mib`, else 8192 MiB), or above the guests' budget of the host (`guest_mem_max_mib` of `/run/hps/host-reserve`, when `host-reserve-apply` has written it); one VM under 1024 MiB or above the host's RAM | the host
the vcpus of all the host VMs together above the host's CPUs; one VM above them | the host
a change of a VM that runs (the unit is active, or `virsh domstate` is not `shut off`); the same record again is accepted while it runs | the host
a MAC that another host record holds (listed as a NIC of another host, the cluster VM or a host VM of another bootstrap host, a VM record linked to another bootstrap host, a bootstrap host, or the bootstrap host's own), or that another host VM of the same host has | the registry and the host
a changed MAC of an existing VM, and disks that are not the old list in the old order with more after it | the registry
a MAC that is the NIC of a VM of a workload that is still recorded (one line naming the workload and `hps-workload release`; `host-vm-add` only) | the registry
a MAC that is not unicast or is the boot NIC's, more than 8 disks, more than 4 bridges, a disk or a bridge twice, a name or a number that is not one (exit 2) | the verb and the host

The cluster VM's code has a memory check (the host's RAM, the guests' budget, 1024 MiB) and no check of the vcpus beyond the host's CPUs; the host VMs keep
those checks for each VM and apply the same limits to the sum. The sum of the vcpus is not left to overcommit: the host VMs together hold no more
vcpus than the machine has CPUs. The layer's reserve applies to memory only, as it does for the cluster VM.

### The unit

`hps-host-vm@.service` is a template, one instance per VM, with the shape of `hps-cluster-vm.service`: `oneshot` with `RemainAfterExit`, ordered
after `hps-ips.service`, `hps-bridges.service` and `libvirtd.service` and requiring none of the first, `TimeoutStopSec` 270, `ConditionPathExists`
on the record. `init` starts one instance for each record, in the same `systemctl start` as the boot server's unit, when the host runs from its disks
and `bootstrap.conf` holds no `CLUSTER_VM_NIC_MAC`; with both, it starts the cluster VM and says that the host VMs are not started.

A host VM network-boots (`host-vm-ensure` defines every one with `--boot network`; the record has no other way to boot, its disks are whole disks handed
over), and a VM whose firmware finds no boot server stays in the EFI shell for ever (cluster `pm1`, 16 December 2026: the VMs were started at a cold
start before the boot server, which takes about 40 s to become active on one of the layer hosts, answered). So the start waits, after the disks and
bridges and before `vm-define`, until the boot server answers on its boot channel (`http://IPS/cgi-bin/boot_manager.sh?cmd=cluster_variable&name=network_dns_domain`;
any HTTP answer counts; IPS is `IPS_ADDRESS` of `bootstrap.conf`, else `hps.ips=` of the kernel line). The wait is bounded at 600 s (`HPS_HVM_IPS_WAIT`, a look every
10 s, `HPS_HVM_IPS_STEP`; each probe at most 5 s, `HPS_HVM_IPS_PROBE_TIMEOUT`); with no answer in that time, or no address known, the VM is started anyway and
the journal says so (`hps-bootstrap host-vm-stop`, then `host-vm-start`, cures a VM that did end in the shell). `TimeoutStartSec` is 1000 s. A VM that runs
already is left alone, and nothing resets a running VM. A manual `host-vm-start` with no boot server answering takes up to 10 minutes. A layer host that is
already deployed takes this with `hps-node bundle-refresh HOST` (script and unit are in the layer bundle, no image is involved); the unit text is in force at the next start of each instance.

The order is a drop-in per instance, `hps-host-vm@NAME.service.d/10-order.conf` in `/run/systemd/system`, that `init` and `bootstrap-host-vm` write
from `HOST_VM_ORDER`: `After=` every instance of a lower order, and nothing else. At the start an instance of a higher order is started after the
`vm-start` of those of a lower order has returned (the unit is a `oneshot`), which is the VM started, not the VM booted. Instances of the same order
have no order between them. No `Requires=` joins the instances, so a VM that does not start holds no other back. systemd stops in the reverse of that
order, so at a shutdown or a stop of the layer the compute hosts (the higher order) are asked to shut down first and the storage hosts after them,
each waiting for the one before it, each for up to its `TimeoutStopSec`.

`host-vm-ensure start NAME` waits, bounded (90 s), for each disk under `/dev/disk/by-id` and for each bridge, naming what is missing, then runs the
existing node scripts:

```
vm-define NAME --boot network --memory M --vcpus N --net BR1 --mac MAC [--net BR2 ...] [--host-disk ID1 --host-disk ID2 ...]
vm-start NAME
```

The serials are `NAME-d1`, `NAME-d2` by position. The CPU is host-passthrough, which is what `vm-define` always writes: the VM has the host's
hardware virtualisation and can run guests of its own, provided the host exposes it (`KVM_NESTED` of `layer-init`, default `yes`). The firmware
paths, the `--replace` of a changed definition and the stop (`vm-stop NAME --timeout 180 --force`) are those of the cluster VM. A VM that runs is
left as it is. `host-vm-ensure start` refuses (exit 3, not tried again) on a host that has a cluster VM.

### What bounds a start, and the order it keeps

The first run on a real layer host showed three faults, and the section says what the layer does about each.

A start that fails is bounded. The unit has `TimeoutStartSec=300` and a start limit (`StartLimitIntervalSec=1200`, `StartLimitBurst=4`): after four failed
starts in twenty minutes the unit is `failed`, with the reason in its journal, where it was tried again every 30 seconds for ever (`activating
(auto-restart)`) before. The cause seen was `vm-define` refusing a whole disk that another defined machine names: `hps-bootstrap cluster-vm --remove`
leaves the definition of `cluster-vm` in libvirt, and a host VM that takes over its disk was refused by the check "no other defined guest of this host
has it". `host-vm-ensure start` removes that definition itself: when `cluster-vm` is defined and shut off, and the record names a disk, it runs
`vm-undefine cluster-vm` first, which leaves every disk alone (a running one is left, and `vm-define` then refuses and says why). The cluster VM's
`--remove` is unchanged, so a host that goes back to a cluster VM has nothing taken from it.

The order holds for a start that is queued with others and for a start that is not. The drop-in `After=` orders jobs that are queued, so a unit that is
waiting to be tried again has no job and holds nothing back. `host-vm-ensure start` therefore waits, bounded (120 s, `HPS_HVM_ORDER_WAIT`), while a
unit of a lower order is `activating`, whether it is starting or waiting for its next try, and then goes on and says so. An add of a later VM, a manual
`host-vm-start` and `init` at a boot all pass through it; a lower order that is `active`, `failed` or `inactive` holds nothing back, so one stuck VM
delays the others by the bound at most.

`host-vm-list` (`host-vm-status`) prints, for each VM, `unit result:` (`ActiveState`, `SubState`, `Result`, `ExecMainStatus` of the unit) and the last 15
lines of the unit's journal (`journalctl -u hps-host-vm@NAME -n 15 --no-pager`, each line cut at 300 characters); `cluster-vm-status` and the
`cluster-vm` section of `disk-show` print the same for `hps-cluster-vm.service`. The layer's journal is read on the host through these verbs. The layer
forwards the journal of its own units to the boot server ("The layer's logs" under "The layer at run time"), so `hps-log host HOST` shows the output of
`host-vm-ensure`, `vm-define`, `vm-start` and the rest of what these units run.

`hps-bootstrap host-vm-console HOST NAME [--lines N] [--qemu]` reads what the VM itself printed: the tail of
`/var/log/libvirt/qemu/NAME-serial.log` on the host (`vm-console-log`, allowlisted, read only; `host-vm-ensure` defines every host VM through `vm-define`
with its default serial log, so each new definition has one). Use it when a host VM network-boots and does not come up: the log shows how far the
guest got. `--qemu` reads `NAME.log`, the QEMU process log, which holds the reason when a start fails. N is 1 to 2000 (default 200). Exit 4 when the host has no such
log (the VM was never started). The cluster launch appends the last 15 lines
of this console to the failure of a storage VM that has no audit.

`--remove` stops the instance if it runs, moves the record to `NAME.conf.prev`, writes the order of the others again, and removes `host_vms` for
that VM and `bootstrap_host` (a `bootstrap_host` that names another host is left). No disk is touched, the VM's record stays in the registry as a
host, and the definition of the VM stays in libvirt.

### Reading it

`hps-bootstrap host-vm-list HOST` runs `host-vm-status` (allowlisted, no argument, read only): for each record in the order the VMs start, the record,
whether each recorded disk is present, the unit, the VM (`virsh domstate`) and the `virtualisation:` line ("Reading it" of the cluster VM, for the
named VM). Each VM has one line `HOST-VM name=NAME order=N unit=active vm=running disks=2/2` and the last line is `HOST-VM-STATUS vms=5 active=5
running=5`. The verb adds a note for a VM that the registry names and the host has no record of, and the other way.

A VM that is not running says why (`virsh -c qemu:///system domstate --reason`, as one lower-case token): `VM tch-3: paused (ioerror)`, and `unknown` when
virsh does not say. The `HOST-VM name=NAME ...` line of a paused VM ends with `reason=ioerror` (the token); the line of every other VM is as it was, so a
reader of the fields up to `disks=` needs no change. A paused VM, and a VM that is crashed or shut off while its unit is active, also prints the last 15
lines of its QEMU log under `qemu log of NAME (last 15 lines):` (`/var/log/libvirt/qemu/NAME.log`, each line cut at 300 characters); a log that is
missing or cannot be read is one line, and the listing goes on.

### A paused host VM

libvirt pauses a VM when the I/O under it fails; nothing resumes it by itself. `hps-bootstrap host-vm-resume HOST NAME [--any-reason] [--apply]` is the
step that does, for a host VM, as `vm-resume` is for a workload guest. A dry run unless `--apply`: it reads the state, makes every check, and says what it
would do.

Refusal | Line (exit 3)
:--- | :---
no record of NAME on the host | `refused: there is no record of the host VM NAME on this host`
the VM is not paused | `REFUSED not-paused NAME is running, not paused`
paused for a reason other than an I/O error, without `--any-reason` | `REFUSED operator-paused NAME is paused (user), not by an I/O error: it is resumed only with --any-reason`
paused by an I/O error while a disk of the record is missing or is not a whole block device under `/dev/disk/by-id` | `REFUSED disk disk ID of NAME is not there (no /dev/disk/by-id/ID)`

The disks of a host VM are whole host disks, so the check for an I/O-error pause is that each recorded disk is present as a block device; `--any-reason`
skips the reason check only. State that virsh cannot read is exit 1 and never a resume. After `virsh resume` the VM must be running, and running still
after `HPS_VM_SETTLE` seconds (default 2); a VM that pauses again is exit 1, and the line points at `host-vm-stop` then `host-vm-start`. Output:
`HOST-VM resume name=NAME` and `HOST-VM done: NAME is running again`.

A paused host VM is also an issue on the boot server: `hps-monitor` reads `host-vm-status` of every layer host that has host VMs and opens `host-vm-paused`
(key `host-vm-paused:HOST:NAME`, fields `host`, `vm`, `reason` and `node`, the cluster host the VM is) for each `vm=paused`; it resolves when the layer host
reports the VM in any other state or no longer records it (`docs/ISSUES.md`, "A paused host VM"). The issue does not resume anything.

`hps-bootstrap disk-show HOST` reports the cluster VM section only; the host VMs are read with `host-vm-list`. A pool on the whole disks of a storage
host VM is taken over with `hps-storage adopt-pool` for a cluster VM only: `HPS::Storage::Adopt` reads `cluster_vm`, not `host_vms`.

## Moving a base host to the layer

A machine that network-boots the starter as TYPE `BASE` and runs its machines as workloads becomes a deployed bootstrap layer host (TYPE
`BSL,BASE`) that runs the same machines as host VMs of the layer ("Host VMs"). The machines keep their MACs, so their host records stay, and
nothing in the move writes to a disk the machines use. Each step is one verb, in order, with the way back from it. A step that is no verb says
"by hand". `HOST` is the machine, `W` each workload of its machines (a workload with a disk names it by `host_disk`; one with no disk boots into
RAM), `VM` the host VM that takes the place of `W`. Dry run first for every verb that takes `--apply` or `--dry-run`.

### What the move keeps and what it resets

`hps-onboard retype` is the one verb that changes the type of a known host. It keeps what is still true of the machine and resets what belonged to
the starter. The key by key list is in `docs/REGISTRY-KEYS.md`; in short:

Kept | Why
:--- | :---
`MAC`, `macs`, `HOSTNAME`, `IP`, `NETMASK`, `labels`, `zfs_hostid` | the machine is the same machine
`audit`, `audit_at` and the drive and hardware evidence | what the audit read is still what the machine is
`bmc_*` (address, driver, credential link) | the controller is the same controller
`boot_bridge`, `boot_console`, `nets`, `boot_mac_last` | how the host reaches the network
Reset (forward) | Why
:--- | :---
`HOST_PROFILE`, `PROFILE`, `os_id`, `system_pin`, `assigned_at`, `repinned_at`, `FORCE_INSTALL` | the starter's OS and profile; kept in `retype_prev`
`ctrl_exec_paired*`, `pair_*`, `last_boot_at`, `boot_watch` and the ctrl-exec agent registration | the pairing of the starter's boot; the layer pairs again
`init_*`, `storage_*` | results of the starter's initialisation and of its storage probes

`STATE` becomes `UNMANAGED`, as `hps-onboard add` leaves it, and `TYPE` becomes `BSL,BASE`. `retype_prev` holds `TYPE`, `STATE`, `HOST_PROFILE`,
`PROFILE`, `os_id`, `system_pin`, `assigned_at`, `repinned_at` as they were, with `at` and `by`. The reverse, `--type BASE`, writes them back and
removes `retype_prev`, so the host network-boots the starter as before; it clears the layer's keys (`RESCUE`, `bootstrap_version`, the pairing
keys, `state_generation`).

`hps-onboard retype` refuses (exit 3, nothing written): a change other than `BASE` to `BSL,BASE` and its reverse; going forward, a host with
workloads recorded on it as compute host (they are named) and a host not in `STATE` `NETWORK_BOOT`; going back, a host with `host_vms` or a
`cluster_vm` and a host without `retype_prev`; and a host not known to be powered off. The product cannot read the power of a machine: it accepts
`powered_off_at` (`hps-node power-off`, removed at the next network boot or pairing) and refuses a BMC power-on recorded after it. With no such
record the operator says `--powered-off`, which is a statement and a record, not a check.

### The runsheet

1. `hps-bootstrap sync`, then `hps-bootstrap build`: the bootstrap image is published. Back: nothing to undo.
2. By hand: decide the boot disks (both are named by stable id), the data disks the machines keep, and the key servers other than `HOST` (`hps-bootstrap disk-show` reads the disks after the RAM boot of step 8; `hps-bmc storage HOST` reads them earlier where the controller is supported). Back: nothing was changed.
3. `hps-workload stop W` for each workload of the machines, the compute machines first, then the storage machines. Check `hps-workload status W`. Back: `hps-workload start W` for each, storage machines first.
4. `hps-workload release W` for each (`--dry-run` first). The workload record and the libvirt definition on `HOST` go; the stored definition `workloads/W.json`, every disk, the host record of the machine and its DHCP reservation stay. A workload with a volume-backed disk is refused. Back: `hps-workload create W` from the stored definition, while `HOST` still runs the starter.
5. `hps-node power-off HOST`. A base host holds no pool: with no `storage_pool`, no `storage_exports` and no `storage_state` of `up` on its record the verb logs `no storage pool recorded and none imported ... storage down skipped` and goes on to `node-poweroff`; before this it ran `storage down`, which takes the active cluster's name for a pool name, ends with nothing to unexport, and writes `storage_state=down` for a pool the host never had, and ends `failed` where there is no active cluster to name. A host with a recorded pool is unchanged: a failed `storage down` ends `failed` and nothing is powered off. The record is the evidence: a pool imported by hand and never recorded is not seen. Back: `hps-bmc on HOST`.
6. `hps-onboard retype HOST --type BSL,BASE`, then with `--apply`. Back: `hps-onboard retype HOST --type BASE --apply` (no host VMs yet).
7. `hps-bmc` keys are kept by the retype. If the credential is not there, `hps-bmc credential HOST` (by the operator).
8. `hps-onboard deploy-boot HOST`, `hps-onboard pair-open HOST --seconds 600`, then `hps-bmc on HOST`. By hand: the firmware boots from the network first (`hps-bmc pxe-once`, `reset` and `device` are closed). Back: `hps-onboard deploy-boot HOST --off`.
9. After the RAM boot pairs: `hps-bootstrap disk-show HOST`, then `hps-bootstrap deploy --host HOST --boot-disk ID --boot-disk ID --data-disk ID ... --host-address A/P --boot-nic-mac MAC --key-server URL --first-deployment` (dry run, then `--apply`). Back: "Deployment".
10. `hps-onboard deploy-boot HOST --off`. By hand: restart the machine from its disk (console or the controller). Check `hps-bootstrap disk-show HOST`.
11. The state volume. The key server is never `HOST` itself: a host never lists itself, and `HOST` runs the boot server after the cutover, so a site whose only layer host is `HOST` takes its key server from another machine. Either a key server HPS did not set up and that already answers, such as the lab's on port 7500: it is named at step 9 by `--key-server http://ADDRESS:PORT` (or, once the volume exists, `hps-bootstrap state-key HOST servers http://ADDRESS:PORT [URL ...]`); nothing is run on that machine. Or a layer host `KEYHOST` other than `HOST`: `hps-bootstrap key-server KEYHOST setup`. Then `hps-bootstrap state-key HOST check` (it asks `GET http://ADDRESS:PORT/adv`), `hps-bootstrap state-key HOST init` where the volume is new, then `hps-bootstrap state-key HOST check` and `status`. With one key server `init` ends with `fallback: ... no fallback`: a second one is named with `state-key HOST servers`.
12. For each machine, `hps-bootstrap host-vm-add HOST VM --mac MAC --memory MIB --vcpus N --order N [--disk ID ...] [--bridge br-NAME ...]` with the MAC of the machine's record, the memory and vcpus of its definition, the disks of its `host_disk` fields and, to keep the identity it had, `--smbios-vendor`, `--smbios-product` and `--smbios-serial` read from the audit (`hps-onboard show HOST`). Dry run first. The verb refuses (exit 3) a MAC that a workload record still names and says `hps-workload release W`. Run it again with the same arguments once the machine's record is held, to write `bootstrap_host`. Back: `hps-bootstrap host-vm-remove HOST VM --apply`.
13. The machines network-boot from the boot server that answers, pair, and storage hosts come up before compute hosts. Check `hps-bootstrap host-vm-list HOST` (`HOST-VM-STATUS vms=N active=N running=N`), `hps-storage ... status` on each storage machine, `hps-workload list`, `hps-issues list`. The autostart of a layer host skips any guest whose MAC is a host VM; a workload record that was missed shows a one line `skipped` in the log naming `hps-workload release`.
14. The cutover of the boot server: "The single-host cutover", steps 1 to 12. It stops no VM.

### The way back to the starter

From any step before 12, go up the list: the steps above give the way back of each. After step 12 and before the cutover: `hps-bootstrap host-vm-remove HOST VM --apply` for each VM; power the host off (by hand: the console or the controller; state it with `--powered-off`); `hps-onboard retype HOST --type BASE --apply --powered-off`; by hand, the firmware boots from the network first (the deployment wrote GRUB with `--removable --no-nvram` on the boot disks, so a boot order with the disk first reaches the layer); power on; `hps-workload create W` for each, storage machines first. The pools and the machines' MACs are untouched in both directions, and the host ids derive from the MACs. After the cutover the way back is the one of the runsheet of the cutover first.

### The bridges at a cold start

After a power loss the layer's `hps-bridges.service` runs `net-bridge-ensure` before the boot server container is up, so no boot server answers. The
script then reads the layout the deployment kept on `hps-persist` (`network_layout`). The layer builds only the bridges its own records need: the
boot bridge (`BOOT_BRIDGE`, the networks with `uplink` `boot`), the bridge of the container (`IPS_BRIDGE`), the bridge of the cluster VM
(`CLUSTER_VM_BRIDGE`) and every bridge named by a host VM record (`HOST_VM_BRIDGES`), each when a network of the kept layout has that bridge. Any
other network of the layout is built when a boot server answers and the host's attached networks (`nets`) name it. The rule has a reason: a VLAN
network of the layout is a VLAN sub-interface on the boot NIC, and a sub-interface on a port of the boot bridge takes the tagged frames of that VLAN
away from the guests that use them through the boot bridge. A bridge a record names that no network of the kept layout has is said in the log and is
not made. A host with no records builds none.

## The layer's bundle

The layer's scripts, units and allowlist are not in the image. They are one bundle, built by the same deterministic builder as the node
bundle (`node_bundle_tar` in `lib/functions.d/node-bundle-functions.sh`: sorted names, mtime 0, owner 0, `gzip -n`; the id is the first 16
hex digits of its sha256) and served by the same two routes of `boot_manager.sh` (`cmd=node_bootstrap`, `cmd=node_bundle`). The variant is
chosen by the host's registry record: a host whose `TYPE` has the word `BSL`, or whose `os_id` is `*:debian:*`, is served the layer
bundle; every other host is served the node bundle, as before. The boot server logs `node bundle served: <id>, N bytes (layer)`.

It is the same machinery as the node bundle: `bootstrap.sh` (POSIX sh) fetches it, unpacks it to `/run/hps/b/<id>/`, links `/run/hps/bundle`
atomically and runs `init`; `adapter/debian.sh` is the OS adapter (units go to `/run/systemd/system`); the id rule, the log line, the
progress reports and the init-result report are the node bundle's (`lib/init-common`, one file for both). What differs: the layer's `init`
(`bootstrap/init`) and its adapter, and the marker `rollback-on-failure`.

What it holds is exactly this list (`t/523-bootstrap-node-scripts.t` builds the bundle and holds this list, the allowlist, the files of
the bundle and the units `init` starts equal):

```layer-bundle
init
bootstrap.sh
allowlist
monitor-allowlist
defaults
rollback-on-failure
adapter/debian.sh
lib/init-common
lib/hps-conf.sh
lib/hps-log-forward
lib/hps-log-send
lib/perl/HPS/ClusterConfig.pm
lib/perl/HPS/DhcpGuard.pm
lib/perl/HPS/Event.pm
lib/perl/HPS/Float.pm
lib/perl/HPS/Float/Archive.pm
lib/perl/HPS/Float/Ready.pm
lib/perl/HPS/Freeze.pm
lib/perl/HPS/Generation.pm
lib/perl/HPS/Issues.pm
lib/perl/HPS/Log.pm
lib/perl/HPS/Registry.pm
lib/perl/HPS/Registry/Keys.pm
lib/perl/HPS/State/Receive.pm
network/20-hps-boot.network
plugins/check_cpu
plugins/check_diskio
plugins/check_fs
plugins/check_guest_nics
plugins/check_net
plugins/check_sensors
plugins/check_swap_use
plugins/check_vms
units/hps-agent-pair.service
units/hps-bridges.service
units/hps-cluster-vm.service
units/hps-host-vm@.service
units/hps-ips-float.service
units/hps-ips.service
units/hps-layer-init.service
units/hps-log-forward.service
units/hps-network.service
units/hps-reserve-refresh.service
units/hps-reserve-refresh.timer
units/hps-state-unlock.service
units/hps-state.target
actions/agent-cert-adopt
actions/agent-restart
actions/agent-setup
actions/boot-disk-layout
actions/bootstrap-agent
actions/bootstrap-cluster-vm
actions/bootstrap-deploy
actions/bootstrap-host-vm
actions/bootstrap-ips-float
actions/bootstrap-ips-image
actions/bootstrap-ips-load
actions/bootstrap-ips-move
actions/bootstrap-ips-carry
actions/bootstrap-ips-net
actions/bootstrap-ips-prepare
actions/bootstrap-ips-resources
actions/bootstrap-ips-seed
actions/bootstrap-slot-write
actions/bootstrap-trial-confirm
actions/bootstrap-update
actions/bundle-refresh
actions/cluster-vm-ensure
actions/cluster-vm-status
actions/disk-show
actions/host-reserve-apply
actions/host-resources
actions/host-vm-ensure
actions/host-vm-status
actions/hps-dhcp-guard
actions/hps-ips-float
actions/hps-ips-launch
actions/hps-state
actions/ips-float
actions/ips-log
actions/ips-op
actions/ips-op-input
actions/ips-state-receive
actions/ips-state-status
actions/ips-status
actions/key-server-remote
actions/key-server-setup
actions/layer-init
actions/layer-monitor
actions/layer-network
actions/net-bridge-ensure
actions/net-capture
actions/net-guest-replug
actions/net-status
actions/nagios-check
actions/node-journal
actions/node-poweroff
actions/state-key
actions/state-key-remote
actions/storage-controller
actions/timesync-config
actions/vm-compat
actions/vm-confinement-report
actions/vm-console-log
actions/vm-define
actions/vm-disk-add
actions/vm-image-write
actions/vm-nic-set
actions/vm-resources-set
actions/vm-resume
actions/vm-seed-write
actions/vm-start
actions/vm-status
actions/vm-stop
actions/vm-undefine
```

Its source stays where it was (`bootstrap/scripts`, `bootstrap/units`, `bootstrap/allowlist`, `bootstrap/lib`, `bootstrap/node-scripts`,
`bootstrap/perl-modules`, `bootstrap/defaults`, `bootstrap/network`). The bundle is a few hundred kilobytes (about 240 KB gzip) and is not
in the image's inputs. There is nothing secret in it, in the kernel line or in the kept copy: no key, token or certificate (a test lists the
file names; `bootstrap.conf` and the certificate stay on `hps-persist` and are read by the scripts at run time).

`init` makes the layer's own paths from the bundle: `/usr/local/sbin/<name>` is a link to `/run/hps/bundle/actions/<name>`,
`/usr/local/lib/hps-bootstrap/hps-conf.sh` and `/usr/local/lib/perl` are links into the bundle. They are made in RAM at every start, so
the image holds no file of HPS, and every path that a script or a unit used before (`/usr/local/sbin/...`) is the same.

### The layer's init

`bootstrap/init` does what the image had baked in, in this order, and a step that fails is reported and does not stop the next:

1. the links above; `/etc/default/hps-bootstrap` from `defaults`;
2. the units to `/run/systemd/system` (only a unit whose content changed is written), then `systemctl daemon-reload` when one did;
   `tangd.socket` stopped and disabled when the host has no `10-hps.conf` drop-in of `key-server-setup` for it ("The state volume", step 2), and left alone when it has;
   `hps-log-forward.service` started without waiting when the host has a boot server address (`hps.ips=` or `bootstrap.conf`) and it is not running (a refresh over a bundle that had no forwarder installs the unit, runs `daemon-reload`, then starts it), and at a refresh restarted only when `lib/hps-log-forward`, `lib/hps-log-send` or the unit changed ("The layer's logs");
3. `timesync-config` (timesyncd points at the boot server, no public pool);
4. the network files of `network/` to `/run/systemd/network`, and `hps-network.service` (the bridge) started; `networkctl reload` only when
   the network files changed;
5. the monitoring checks (`layer-monitor`, "Monitoring" below), before the agent step;
6. the agent: `/etc/ctrl-exec-agent/scripts.conf` written from `allowlist` (and `monitor-allowlist` when step 5 set the checks up), each action at `/run/hps/bundle/actions/<name>`, the `script_path`
   and the `bootstrap` and `node` profiles ensured in `agent.conf` (the capabilities and the path are `agent-setup`'s; a test holds them
   equal), the agent reloaded;
7. the services, started with `systemctl start --no-block` in the order of "Cold start": `hps-state.target`, `hps-bridges.service`,
   `hps-ips.service`, `hps-reserve-refresh.timer`, `libvirtd.service` and `hps-agent-pair.service` (always), with
   `ctrl-exec-executor.service` and `systemd-logind.service` made sure of first. The layer's own services (all but the pairing), and
   `hps-network.service` of step 4, are started only on a host that holds a deployment (`bootstrap.conf`) AND started from its own disks
   (`hps.bundle=kept` on the kernel line). A deployed host that is RAM-booted from the boot server gets none of them: its state volume stays
   closed and no boot server container is started, so that it can be looked at or deployed again. `hps-ips.service` is started only when
   `bootstrap.conf` names a boot server image (`IPS_IMAGE`); on a host that names none, a unit that is retrying (`activating`) is stopped
   and a failed one is reset at every refresh (a host whose keys `hps-bootstrap ips-image --remove` took away stops looping at the next
   refresh at the latest), and a unit that runs is left running. `hps-layer-init.service` runs again only when the stamp of its script, unit and
   defaults changed.

It is idempotent. A second run (a refresh) writes nothing that is unchanged, starts a unit that is running without restarting it, and does
not touch a running guest, the bridge (`hps-network.service` is not restarted), an open state volume or the boot server container. A changed
unit is installed and `daemon-reload`ed and takes effect at its next start; a restart of a running service is a decision of the operator.
`t/` has a test that runs `init` under a fake root and counts the calls of the second run.

## The RAM boot

`ipxe_boot_debian` puts the hook of `debian_boot_hook` (`lib/functions.d/debian-boot-functions.sh`) on the kernel line after
`hps.domain=`, the shape of the NixOS starter's `nixos_starter_hook`: `systemd.run="/bin/sh -c '/usr/bin/curl ...?cmd=node_bootstrap |
/bin/sh'"` with `systemd.run_success_action=none systemd.run_failure_action=none systemd.wants=kernel-command-line.service`. The paths are
Debian's (`/usr/bin/curl`, `/bin/sh`), and the line passes the iPXE character rules `scripts/tests/test_p3_263_starter_boot.bats` checks (no
`&&`, `||`, `;`, `$`, backslash or backtick; one pipe). The script it fetches is `bootstrap.sh`, which fetches the bundle and so on as above. The network
for the fetch comes from `ip=dhcp` on the same line, via `systemd-network-generator` and `systemd-networkd` of the image.

Why a hook in the kernel line and not one small fetch hook in the image: the node bundle's model has no HPS file in the image, and the kernel
line is already per boot and per host (it carries `hps.ips=`, `hps.mac=`, `hps.domain=`), so a hook there costs nothing in the image's
version, and a change of the hook is a change of `ipxe_boot_debian`, which the boot server serves at once. The image needs no copy of it.

## The disk boot

At deployment (`bootstrap-deploy`, from the bundle on the RAM-booted host) and at every successful refresh, the bundle archive is kept on
`hps-persist` in `/hps-persist/hps/`: `bundle-<id>.tar.gz`, `bootstrap.sh` (the bundle's own), and the files `current` and `previous` (the ids).
`bootstrap.sh keep` is the one writer: the archive is written under a temporary name and renamed, `current` becomes `previous`, the id is
recorded last, and an archive that no record names any more is removed. The kept copy is replaced only after the bundle's `init` has
succeeded, and only by a refresh (or the deployment).

GRUB's kernel line (written by `bootstrap-slot-write`, above) starts `/hps-persist/hps/bootstrap.sh` through `systemd.run=` with
`hps.bundle=kept`. In that mode `bootstrap.sh` takes no network wait and makes no fetch: it unpacks the kept `current` (the previous when
`current` does not verify against its id) to `/run/hps/b/<id>/`, links `/run/hps/bundle` and runs `init`, which with no address of the boot server makes
no report. The boot server's address for a later refresh is `IPS_ADDRESS` of `bootstrap.conf`. With nothing kept the console says so on one
line (`no kept bundle: /hps-persist/hps is not there ...` or `no usable kept bundle in /hps-persist/hps (current, previous) ...`, each ending `RAM-boot it from its boot server and deploy it again`) and the host does not start the layer.

## How a script fix reaches a layer host

1. Edit the script (or unit, or allowlist) in the tree on the boot server. The bundle id changes with the content.
2. `hps-node bundle-refresh <host>` (host-type agnostic: it works for a `BSL` host). It runs the host's `bundle-refresh` action, which is
   in the layer allowlist and runs `bootstrap.sh refresh` as a transient unit.
3. The host fetches the bundle from the boot server address it already holds (`hps.ips=` on a RAM boot, `IPS_ADDRESS` of `bootstrap.conf` on a
   disk boot; never an address the dispatcher sends), checks that the archive unpacks and has `init`, links it, runs `init`, and on a deployed
   host replaces the kept copy (the old one becomes `previous`).

The refresh of a layer host takes a layer bundle or nothing. The layer's bundle holds the file `rollback-on-failure` and a node bundle does
not; a host is a layer host when it was disk-booted (`hps.bundle=kept`), keeps a copy, or runs a layer bundle. Before the link is switched the
refresh checks the fetched bundle for that file, and without it refuses with a line that names the boot server, what it gave (a node
bundle, which holds `role`, or a bundle of no known kind) and its id. Nothing is linked and the kept copy is not touched.

The boot server picks the bundle from the requester's host record (TYPE `BSL` or the Debian OS). The layer host that holds the boot server
asks from an address of its own machine (the service address or the layer's), which has no neighbour entry and no record, so a request from
an address of the boot server's own machine is served the layer bundle: the container runs only on a layer host.

No image is built and no host is rebooted. A refresh that fails (the fetch, a bad archive, a bundle of the wrong kind, a failed `init`, a
kept copy that cannot be written) leaves the running bundle and the kept copy as they were and says why: after the switch, the link is put
back to the bundle that was running, whatever kind the new one is, and the kept copy is not written. `hps-node bundle-refresh <host>` prints the
action's output, so the reason is on the operator's terminal. Guests, the bridge, the state volume and the container are not stopped by a refresh.
A script that is already running keeps running the old file until it ends. That includes the float daemon: a refresh starts `hps-ips-float.service` and does not restart it, so a daemon that runs keeps its old script until it is restarted or the host reboots ("New code on a floating pair").


## The layer at run time

| Unit | What it does |
| :--- | :--- |
| `hps-network.service` | `layer-network`: the boot NIC (found by `BOOT_NIC_MAC`) becomes a port of `BOOT_BRIDGE`, which keeps the NIC's MAC and carries `HOST_ADDRESS`, and the default route. It writes `/run/systemd/network` files that sort before the bundle's `20-hps-boot.network` (DHCP on any NIC, the RAM boot for a deployment) and sets the host name. Started by `init`, which then runs `networkctl reload`. |
| `hps-layer-init.service` | `layer-init`, before libvirt: `/run/hps`, the kernel modules (`vhost_net`, `8021q`, `bridge` and the KVM module of the CPU, with `nested=` from `KVM_NESTED`), the OVMF links at the paths `vm-define` uses, the guests' log directory, and `host-reserve-apply`. |
| `hps-bridges.service` | `net-bridge-ensure`: one bridge per network of the base. The layout comes from the boot server, and from the copy on `hps-persist` when the boot server does not answer (it is a container on this host and starts later). A failure is tried again every 20 s. |
| `hps-ips.service` | the boot server container, after `hps-state.target` (`Requires=`). `ExecStartPre=bootstrap-ips-prepare`, `ExecStart=hps-ips-launch start` (the launcher of the container host: `podman run` with the host network, privileged, `/srv` and `/srv/hps-system` from the state volume), `ExecStop=hps-ips-launch stop` (30 s for the container), `Restart=on-failure`. |
| `hps-ips-float.service` | `hps-ips-float run`: the float daemon, started by `init` with `--no-block` on a host that names `IPS_IMAGE`, beside `hps-ips.service` and not ordered against it. It sends a signed beacon on the container's bridge and listens; with `IPS_FLOAT=on` it owns the start of `hps-ips.service` and decides takeover, the lone-host rule and the meeting of two active instances, with `IPS_FLOAT` off it decides nothing ("The floating boot server"). `Restart=on-failure`. |
| `hps-cluster-vm.service` | `cluster-vm-ensure start` (`vm-define`, `vm-start`) and, at the stop, `cluster-vm-ensure stop` (`vm-stop`, 180 s then a power off), for the VM of the record in `bootstrap.conf`. Ordered after `hps-ips.service`, `hps-bridges.service` and `libvirtd.service`, requires none of them; started by `init` only when the record is there ("The cluster VM"). |
| `hps-host-vm@NAME.service` | `host-vm-ensure start NAME` (`vm-define`, `vm-start`) and, at the stop, `host-vm-ensure stop NAME` (`vm-stop`, 180 s then a power off), for the VM of the record `hps-persist/host-vms/NAME.conf`. One instance per host VM; ordered after `hps-ips.service`, `hps-bridges.service` and `libvirtd.service` and, by a drop-in written from `HOST_VM_ORDER`, after every instance of a lower order; requires none of them; started by `init` for each record when the host has no cluster VM ("Host VMs"). |
| `hps-log-forward.service` | `lib/hps-log-forward`: the journal of the layer's own units to the boot server's syslog ("The layer's logs"). Ordered before nothing and after nothing; started by `init` with `--no-block`; `KillMode=mixed`, `TimeoutStopSec=15`, `Restart=on-failure`. |
| `hps-reserve-refresh.timer` | `host-reserve-apply` again 3 minutes after boot and every 30 minutes, so that the cluster keys `host_reserve_cpus` and `host_reserve_mem_mib` apply once the boot server can say them. A run whose reads did not reach the boot server (a cold start of a host that runs the boot server itself: base-001, 16 December 2026) ends with status 75 (`HPS_RESERVE_RETRY_EXIT`, set by `hps-reserve-refresh.service`) and the service starts it again after 45 s, at most 12 starts in 20 minutes (`Restart=on-failure`, `StartLimitBurst=12`), then the 30-minute rhythm goes on. A run that cannot reach the boot server and finds a record made from the registry (`roles_from=registry`) keeps that record and its limits, and says `the boot server did not answer`; an unreachable boot server is no longer logged as `no TYPE assigned`. |

`bootstrap-ips-prepare` is what refuses the start: it runs `hps-dhcp-guard probe` out of the bridge, and another DHCP
server answering (another boot server) stops the unit, which tries again after 15 s. A probe that cannot run is said
and does not stop the start, so a cold start on a network that cannot be probed still brings its boot server up. The
archive is checked against `IPS_IMAGE_SHA256` before it is loaded. `ips.env` (`IMAGE`, `IFACE`, `ADDRESS`) is written
at every start from `bootstrap.conf`. The container store is on the state volume ("The container store" under "The boot server on a disk
host"); the unit sets `CONTAINERS_STORAGE_CONF=/run/hps/ips-containers-storage.conf` for every command it runs.

The layer's bridge and the container share the boot NIC like this. The NIC is a port of `BOOT_BRIDGE` and has no
address of its own. The bridge carries two addresses: the layer's (`HOST_ADDRESS`, from `layer-network`) and the boot
server's (`IPS_ADDRESS`, put on the bridge by `hps-ips-launch`). The container runs with `--network=host`, so the
boot server listens on the bridge, and the machines of the base join the same bridge with a tap each. This replaces
the macvlan that the lab runs today (`lab/ips`): a macvlan child cannot talk to its parent NIC, and a bridge with the
host's address on it can. `network_dhcp_iface` of the cluster must name the bridge (`br-prov`), because the DHCP
server and the guard use it.

### What the layer does for itself

The layer's `init` ("The layer's init") does these, from the bundle of a RAM boot or the kept bundle of a disk boot:

- `/run/hps`, the kernel modules and nested virtualisation, the OVMF links, the guests' log directory and the host
  reserve (`layer-init`);
- the bridges (`hps-bridges.service`);
- the agent: its certificate is the layer host's own, and `agent-cert-adopt` is in the bundle for the pairing.

It leaves out what needs a running boot server or a pool: pairing with the boot server (the host pairs like any other
registered host, and the autostart job below follows), the iSCSI initiator, and everything of the storage role. The layer forwards its own journal ("The layer's logs"). The monitor's Nagios checks are set up by `layer-monitor` once the image holds the packages ("Monitoring"). `bundle-refresh` is in the layer's allowlist: it is how a fix arrives. The base holds no pool.

### Monitoring

A disk host is monitored like any node: the boot server's monitor asks it `nagios-check --all` and grades the answer
(`docs/MONITORING.md`). The image holds the programs and the bundle holds everything else.

The image
:   `monitoring-plugins-basic` (Debian: `check_disk`, `check_load`, `check_procs` in `/usr/lib/nagios/plugins`) from the
    archive, and `ctrl-exec-agent-plugins` (a held `.deb` from the ctrl-exec plugins set, named in
    `bootstrap-image/local-packages`), which carries the ctrl-exec plugin at
    `/usr/share/ctrl-exec/plugins/ce-agent-plugins/nagios-check/nagios-check.pl` and `check_mem` beside it. The set the
    sync holds must have the `.deb` in `<resources>/packages/ctrl-exec` with its checksum; the build names it when it does not.

The bundle
:   `actions/layer-monitor` (run by `init` before the agent step, at every boot and at every refresh), the usage checks
    in `plugins/`, `monitor-allowlist` and `actions/nagios-check` (the node bundle's action: it runs
    `/run/hps/nagios-check` with the check names it is given, and nothing else). `layer-monitor` makes
    `/run/hps/nagios-plugins/` (one directory of real files, as `nagios-check` requires), links `/run/hps/nagios-check` to the
    plugin, writes `/etc/nagios-checks/checks.conf` and leaves the marker `/run/hps/monitor-enabled`; `init` then adds
    `nagios-check profile=node` (the node's own entry: same profile, no input) to the agent's `scripts.conf`. Each file is
    written only when it differs, so a refresh with nothing new changes nothing.

An image without the packages
:   Every disk host deployed before the rebuild that added them. `layer-monitor` finds the plugin or a standard check
    missing, writes nothing, removes the marker, logs one line naming what is missing and exits 0: there is no allowlist
    entry, the boot does not fail, and the monitor records the host as `NOT_MONITORED` ("A host without nagios-check",
    `docs/MONITORING.md`). A refresh after the image has the packages (a host redeployed from the new image) turns the
    monitoring on with no reboot of its own.

The checks
:   The set of a `BASE` node (`role_monitor`): `disk_root`, `load`, `mem`, `swap`, `procs`, `cpu`, `net`, `diskio`,
    `disk_other` (every persistent local filesystem, which here is `hps-persist` and the state volume), `vms` and
    `guest_nics`: the host runs the cluster's own machines. No `zpool` checks: it holds no pool. The monitor sends no profile
    name; it asks every host the same, and the host answers with the checks its `checks.conf` names. `profile=node` in the
    allowlist is the ctrl-exec profile the action runs under, not a set of checks.

### The machines of the cluster

The base's machines are started by the one mechanism that exists, the `workload-autostart` job (`HPS::Workload::Autostart`),
which asks the host's node scripts for `vm-define`, `vm-start` and the rest. The pairing hook queues it for a host that
pairs; a host registered by hand (`UNMANAGED`) is skipped unless its `TYPE` has `BASE`, which is why the layer host is
`BSL,BASE`. The job needs `/run/hps/host-reserve` (`vm-start` refuses without it), which `layer-init` writes, and the
bridges, which `hps-bridges.service` builds before the boot server is up. The job order is the definition's order key,
and a failed machine opens its issue and the next is tried.

### The node scripts of the base

The scripts the IPS asks of a `BASE` host, traced from the call sites of the workload layer, are
`bootstrap/node-scripts`:

- the machines: `vm-define`, `vm-start`, `vm-stop`, `vm-status`, `vm-undefine`, `vm-disk-add`, `vm-nic-set`,
  `vm-resources-set`, `vm-resume`, `vm-image-write`, `vm-seed-write`, `vm-confinement-report`, `vm-console-log`,
  `vm-compat`;
- the networks and the host: `net-bridge-ensure`, `net-status`, `net-guest-replug`, `net-capture`, `host-resources`,
  `host-reserve-apply`, `node-journal`, `node-poweroff`, `agent-cert-adopt`;
- the controller: `storage-controller` (`hps-storage <host> controller`, `docs/STORAGE-CONTROLLER.md`), which a layer
  host on an HPE machine is the one to need. It holds no pool; it fetches HPE's `ssacli` from the boot server, unpacks it
  with `tar` and `xz` (`xz-utils` is in the package list for it) and runs it on the C++ runtime of the image (`libstdc++6`
  and `libgcc-s1`, in the closure already).

Each is the file of `node-manager/nixos-26/scripts/` (the node image's own), carried in the layer bundle as `actions/<name>`
and allowlisted in `bootstrap/allowlist` with the options of the node bundle's allowlist (`profile=node`, and
`input=raw` for `vm-seed-write`). Not in the image: every `storage-*` but `storage-controller`, `mirror-*`, `iscsi-*`, `leg-*` and
`dataset-unlock` script and `image-fetch` (they need a pool, which a base never holds), `net-vlan-address` and
`net-vxlan-*` (the transit and workload networks of compute hosts) and the `cnh-*` scripts (the layer
starts its boot server by a unit). `t/523-bootstrap-node-scripts.t` holds the three lists equal and every file present.
The layer's own scripts that the boot server runs are `bootstrap-deploy`, `bootstrap-slot-write`, `bootstrap-update` and the four of "The boot server on a disk host" (`bootstrap-ips-net`, `bootstrap-ips-image`, `bootstrap-ips-seed`, `bootstrap-ips-resources`), with the
`bootstrap` profile (`bootstrap-trial-confirm` is the layer's own, run by `init`, and is not allowlisted), next to the two `ips-state-*` scripts.

### Cold start

After a power loss the order is: firmware, the GRUB of either disk, the saved slot, the kept bundle's start (`bootstrap.sh`, from `hps-persist`, no network wait; it runs `init`, which starts what follows), `hps-network` (the bridge and its
addresses), `hps-layer-init`, the md arrays and `hps-state-unlock` (the state volume opens from the Tang servers, or
with the recovery key on the console for a one-machine trial, because the Tang server of a one-machine layer is on the
machine that is not up: `state-key open --recovery`), `hps-state.target`, `hps-ips` (guard probe, image, container),
and in parallel `hps-bridges`. The boot server comes up; the layer host's agent pairs; the autostart job starts the
machines recorded as running, nodes and storage providers first. Nothing in this sequence needs the network beyond
the layer's own bridge. `hps-bridges` builds, from the layout kept on `hps-persist`, the bridges the layer's own records need and no others
("Moving a base host to the layer", "The bridges at a cold start").

### The layer's logs

`hps-log-forward.service` sends the journal of the layer's own units to the boot server's syslog, as the node bundle's `lib/hps-log-journal` does for
a node, so that `hps-log host HOST` shows what the layer does on the host: the output of `host-vm-ensure`, `vm-define` and `vm-start` of a failing host
VM, the container's launcher, `init`, the state volume's unlock and the agent. Before it, the output of those units stayed in the host's journal and
`hps-log host HOST` showed nothing while a VM unit failed every 30 seconds.

What it follows (`journalctl -b -u`, the journal of this boot from its start): `hps-host-vm@*`, `hps-cluster-vm`, `hps-ips`, `hps-ips-float`, `hps-bridges`,
`hps-network`, `hps-layer-init`, `hps-reserve-refresh`, `hps-state-unlock`, `hps-agent-pair`, `ctrl-exec-agent`, `ctrl-exec-executor`,
`kernel-command-line` (the `init` of a boot, started by `systemd.run=`), `hps-refresh` (the `init` of a refresh, `bundle-refresh`) and `hps-log-forward`
itself. The lines systemd writes about those units ("Failed with result", "Scheduled restart job") are in the stream. The node follows the whole
journal; the layer follows these units because the rest of its journal (the kernel, networkd, libvirt) is read on the host.

The transport is the node's: one RFC 3164 line per entry, TCP port 514, the journal's own facility and priority, so the boot server grades the severity
as it does a node's. The forwarder is `lib/hps-log-forward` (bash and `jq`, `journalctl`) and its sender `lib/hps-log-send` (Perl, a core module);
the image's package list holds both and nothing is added (no rsyslog). The line's host name is `HOST_NAME` of `bootstrap.conf` (the host name
`layer-network` sets), else the journal's. The boot server files the lines under the address they come from, which is `HOST_ADDRESS`: the sender binds it,
because a host that runs the boot server sends to an address it holds itself, and the source of such a line would be that address and not the host's
(`hps-log host HOST` reads the host's own file).

Where it sends, read again every 5 seconds and at each connection. A layer host that runs its own boot server (`bootstrap.conf` holds `IPS_IMAGE`) has two:
its container (`IPS_CONTAINER_ADDRESS` without its prefix, else `IPS_ADDRESS`) and the outer boot server (`IPS_ADDRESS`, else `hps.ips=` of the kernel line),
the one the host is registered at, when it is another address. The container's cluster does not list the host that runs it, so the outer boot server is where
`hps-log host HOST` finds the lines; the container keeps them under the host's address (`hps-log source ADDRESS` there, docs/LOGGING.md). The sender
sends each line to both, each target with its own connection of at most 3 seconds, both bound to `HOST_ADDRESS` (the address the outer registry knows the
host by). A host with no image has the one target, `IPS_ADDRESS` else `hps.ips=`. A target that does not answer does not hold back the one that does: the
line is counted as dropped for the first (it is retried every 15 seconds while the other answers, every 5 when none does) and sent to the second. A host that
runs the boot server boots before it: the connection to the container is refused until the container is up, and its lines before then are dropped for that
target (the outer boot server has them, and the journal holds them); when no target answers the sender holds the line as below.

A boot server files a line under the address it came from, `<log>/<address>/<date>.log`, whoever sends it: a line from an address no host has is kept
there and not dropped, and `hps-log sources` lists such an address as `UNKNOWN` and `hps-log source ADDRESS` reads it.

The sender rewrites `/run/hps/log-forward.status` at most every 10 seconds (by rename): `updated`, `pid`, `sent` (lines at least one target took),
`dropped` (lines a target did not take, and the rate limit's), `last_error` (the last connection error and its time) and one `target=` line for each target
with its role, state and counts. `hps-bootstrap ips-status HOST` prints it as the group `log-forward:`: `unit hps-log-forward.service active|inactive|failed|absent`,
`targets ADDRESS:514 container|outer up|down sent N dropped N; ...`, `lines sent N dropped N`, `last error ...` and `status written N s ago` (`status file
not written` when the sender has not written it). A forwarder that is `active` with both targets `down` and an error names the cause without a shell on the host.

When no boot server answers. The sender holds the line it has and tries again every 5 seconds, and reads nothing more, so the pipe fills and
`journalctl` waits: the journal of the boot is the buffer, and the pipe holds at most 64 KiB. Nothing blocks the boot: the unit orders nothing before it
and nothing waits for it. What is lost, and nothing else: a line that the journal rotates out (its own size limit; the journal is in memory on a host that
boots into RAM) before a boot server answers; a line written to a connection that had already failed without the sender knowing, which is what the
socket held; the lines a stop gives up when no boot server answers within 5 seconds of the unit's stop. The sender says once when the boot server stops
answering and once when it answers again, in the journal of the unit. A restart of the unit goes on after the cursor `journalctl` wrote at its clean
end (`/run/hps/log-forward.cursor`, one boot); a stop that is not clean writes none and the boot's lines are sent again, twice and not lost. On the
unit's stop the script reads on for a second, ends `journalctl` and sends what is left, as the node's forwarder does.

Rate limit: at most 2000 lines in each 10 seconds; the rest are dropped and counted, and one line says how many ("N line(s) were dropped by the rate
limit"). A VM unit failing every 30 seconds writes a few lines each time.

What is never sent. The units above print no key and no pairing code: `state-key open` writes a key to `/run/hps-state-key` only and never to a log, the
pairing is approved by the operator's window and no code is on a line (`bootstrap-agent`), `ips-op-input` takes its input on the standard input of a
script that is not followed, and `host-vm-ensure`, `vm-define` and `vm-start` print names, MACs and disk ids. As a second guard the sender sends a line
that holds a PEM marker, an operator token (`hpsop_`), 64 hexadecimal digits, a base64 run of 40 or more characters with digits and both cases, a
`NAME=` or `NAME:` with a name of secret, passw, token, credential, psk or private, or a `key=`, as its time, host and tag and the text `[redacted]`.
`hps-log host HOST` applies its own redaction again when it reads.

Tests: `scripts/tests/test_lrb_03_layer_logs.bats`.

## What is not established

- The layer's log forward on a real host (`hps-log-forward.service`; a refresh from a bundle with no forwarder, and a host that runs its own container, were
  tried on 9 December 2026 and are the fixes above; what they now show on a host is `hps-bootstrap ips-status HOST` with a `log-forward:` group whose targets
  are `up` and `hps-log host HOST` at the outer boot server with the lines): that `journalctl -u 'hps-host-vm@*'` selects the instances of a template unit on
  Debian 13's systemd, that `--cursor-file` is written when the unit stops, that the boot server's rsyslog files a line that leaves from
  `HOST_ADDRESS` under that address and accepts the host name `HOST_NAME` as the cluster's (`docs/LOGGING.md`, "Whose lines"), that the sender binds
  `HOST_ADDRESS` before `layer-network` has put it on the bridge (it tries again every 5 s, and then sends without binding), and that a host that runs the
  boot server delivers the early lines when its container is up. The tests show each step with a shim for `journalctl` and a listener of the test, not a
  boot. What a first run shows: `hps-log host HOST` on a host whose VM unit fails.
- `ips-op` through a transient unit on a real disk host (lab job 56 showed the refusal that this replaces). The cause of the refused `setns` is
  inferred, not read from a run: the code shows that the agent's executor drops the bounding set to the profile's `caps`, that `NODE_CAPS`
  (`bootstrap/scripts/agent-setup`) lacks `CAP_SYS_CHROOT`, and `docs/BUNDLE.md` records that `setns` needs it (the same refusal of `nsenter`); the
  capability set of the process in job 56 was not read. That the host's `systemd-run --wait --pipe` returns the command's exit status as its
  manual says, and that the unit finds `timeout` and `podman` through the caller's `PATH`, is shown by the shim in the tests and not by a run. A
  `systemd-run` that cannot start the unit ends with its own non-zero code (1), which `ips-op` cannot tell from a verb that ends with 1.
- `ips-op-input` on a real disk host: that the agent's run hands the input to an `input=raw` script of the layer byte for byte on its standard
  input (as `ips-state-receive` receives its chunks), that `systemd-run --pipe` with a regular file as its standard input gives the unit that file
  as its standard input, that `podman exec -i` carries it to the gate, and that a workload defined this way is stored by `hps-workload define` in
  the container's cluster. The tests show each step with shims and a stub runtime, not a run.
- A build with the real `debootstrap` and `mksquashfs`: the tests use shims that read the repository the build
  writes and the squashfs arguments the build gives. Whether debootstrap accepts the Packages and Release
  files as written (an unsigned index, `Packages` and `Packages.gz`), the names of the Debian 13 packages in the
  list, the closure the real resolver installs, and the bytes of two real builds are shown by the first build.
- That the initramfs made at package install holds live-boot's hooks and that `SOURCE_DATE_EPOCH` makes it
  reproducible.
- The whole of the layer-bundle model on real hardware (nothing of it has booted): that `systemd-network-generator` turns `ip=dhcp` of the
  RAM boot into a profile that brings the NIC up before the hook runs (the generator and its unit exist on this host's systemd 257.13;
  how the live-boot initramfs leaves the address `ip=dhcp` configured was not verified); that `kernel-command-line.service` of `systemd.run=`
  runs after `hps-persist` is mounted on a disk boot (it depends on `local-fs.target` being before `basic.target`, not verified; with the
  partition missing the hook says so on the console); that the agent reloads `scripts.conf` on SIGHUP (the unit has
  `ExecReload=/bin/kill -HUP $MAINPID`; the effect was not observed); that `systemd-run --wait --pipe` works under the Debian agent's
  executor as `bundle-refresh` uses it (the node bundle's own use of it is on NixOS); the image's real size without the HPS files; and a
  build of the generic image with the real tools. The lab steps are: RAM boot `bsltest-1` and see `node bundle served ... (layer)` and the
  layer's units; deploy it again; boot it from its disk and read the console line of the kept bundle; change a script and run
  `hps-node bundle-refresh bsltest-1`, and see the change live with no rebuild.
- Whether the dispatcher accepts a new pairing for a name that already has a registration (the RAM-boot case of "The agent at the RAM boot"
  relies on the pairing window and the cleared record; the dispatcher's own record of the serial was not read).
- That the NIC name patterns of `20-hps-boot.network` match the hardware, and how `net-bridge-ensure` and
  networkd share the NIC; the first boot shows it.
- The names of the OVMF files of the Debian package (`OVMF_CODE_4M.fd`, `OVMF_VARS_4M.fd`); the build refuses an
  image without them.
- That the mdadm arrays assemble on the image with the host name ignored, as described above, and that a pair
  assembled from one member comes up degraded with the persist and state paths the scripts use.
- Why the OVMF guest `bsltest-1` did not start from its disks after a completed deployment (job 40, 7 December 2026: iPXE
  `exit` under OVMF, then the firmware setup menu; the boot entries were `UEFI PXEv4` and `UiApp`, none for a disk). What the code
  and the evidence settle: `grub-install --removable` ran on both disks without error against a mounted ESP of type `ef00`
  (FAT32 made by `mkfs.vfat -F 32` on that partition; the two ESPs are not in an array; the image carries `grub-efi-amd64-bin`),
  and the firmware never tried a disk (no `BdsDxe: loading` line for one), so nothing on the disk was read and neither the loader
  nor its `grub.cfg` can have failed. What the guest's definition lacks: `vm-define --boot network` without `--boot-nic` writes the OS-level
  `<boot dev='network'/><boot dev='hd'/>` and no per-device boot order on any disk; whether OVMF then builds an entry for a disk
  with a fallback loader is not verified here. `disk-show` from a RAM boot of the guest settles it (see "Reading the boot disks"):
  `efibootmgr -v` lists the entries OVMF built, and the `esp` sections show the loader. A real server (DL360 Gen9) is not the
  same case: its UEFI boot order is its own; the same reads are what to take from it.
- The firmware behaviour of real hardware (the order of the boot entries, the time the network try takes, BIOS
  machines), which is step 19.
- The size of `hps-boot` (8 GiB) against two real images, and of the state part against the replicated resources.
  Both are options of the layout script.
- Everything of stage 2 on real hardware: the live-boot parameters of `bootstrap-slot-write` (`live-media=` and
  `live-media-path=` by label), `fetch=` from the boot server in the RAM boot, the order of `hps-network` and
  `systemd-networkd` with the bridge, the agent's pairing from the layer host, and `libvirtd.service` in the image.
- Whether the IPS image archive fits on `hps-persist` (1 GiB by default; `boot-disk-layout --persist-size` makes it
  larger): `hps-bootstrap ips-image` refuses without the room and names the free space, and a host that has the room has not been
  tried with the real archive (about 218 MB).
- The DHCP guard cannot see a second boot server that answers from the same address as this one (a twin after a copy);
  it sees another address.
- The first boot of the real image in a VM, and then on the DL360, are the checks of stage 3.
- The update ("Updating the image") is tested on fixtures only (directories for partitions, files for the state device, a model of the
  selection block of `grub.cfg`), never on a booted host. Not shown: that the remount of live-boot's read-only medium to read-write (and
  back) is what the kernel needs and permits while the running slot is mounted from it; that real GRUB keeps `trial` and `previous` in
  `grubenv` across `save_env next_entry` (it saves the one variable it names) and starts the one-shot entry; that a host whose new image
  does not reach a kernel falls back at the next power cycle on real firmware; that `init local` on a real disk boot reaches the
  confirm, and how long a real `init` takes; and the time and RAM of fetching a real image (the host holds it in RAM, twice its size is
  asked for) over the layer's bridge.
- What the mark of a good boot is not: no health check of the boot server, the state volume or the machines of the cluster is part of it
  ("init finished without a failed step"), so an image that boots and runs `init` but breaks a service after it is confirmed; the
  rollback is then the operator's.
- A pair with one disk gone: the update writes the boot partitions it finds (`hps-boot`, `hps-boot-b`), so the returning disk holds the
  old slot until the next update writes both; the mirror of `hps-persist` and `hps-state` is not consulted.
- The rule that an update refuses to name the holder of the boot server reads the cluster key `ips_active_host`, which the boot server writes at its
  start: a boot server that has not started since the key was added has none, and the rule then refuses nothing. `--force-holder` overrides it.
- The overlay fault of the container store is established and fixed in code, and unproven on a host. Established: lab job 49 (a real disk
  host of the layer, 8 December 2026) failed `podman load` in `bootstrap-ips-prepare` with `'overlay' is not supported over overlayfs, a
  mount_program is required`, because the live-boot root is an overlayfs and podman's default storage is on it; the unit then looped every
  15 seconds. The fix puts the graph root on the state volume ("The container store"); it is tested with shims that record the arguments
  and the variable of every podman call, never with a real podman on a booted host. Not shown: that the `overlay` driver runs on the ext4
  of the unlocked state volume (a rootful store needs a kernel with overlayfs, which live-boot itself uses, on a filesystem with `d_type`, which
  ext4 has; `fuse-overlayfs` and a `mount_program` are for a kernel or filesystem that cannot do it. The Debian podman package's `Depends`
  line (`conmon`, `crun | runc`, `golang-github-containers-common`, `netavark`) is read from the archive index on the development host, and
  its `containers-storage.conf(5)` page is not installed there, so the requirement is not read from the documentation; the layer's package
  list holds `podman`, `crun` and `netavark`, no `fuse-overlayfs`, and `containers-storage` is only a recommendation that the layer's own
  `storage.conf` makes unnecessary); that podman honours a
  `storage.conf` named only by `CONTAINERS_STORAGE_CONF` for `run`, `stop` and `inspect` as for `load`; that the 218 MB image stays in the
  store across a reboot; and that `images.json` names the image as `disk-show` looks for it (a name that ends with `IPS_IMAGE`). `ips-status` is
  tested on fixture `ss`, podman and cgroup output: the real `ss -H -lntup` columns, the place of the container's `libpod-<id>.scope` cgroup
  (found by name under `/sys/fs/cgroup`) and `podman inspect --format` of the layer's podman are not shown, and a socket whose process the
  agent's profile cannot see has no process name and is printed with `-` and the scope `host`.
- The boot server on a disk host ("The boot server on a disk host") is tested on fixtures only (a fixture replica, a file:// published
  directory, shims for `systemctl`, `df`, `podman` and the guard), never on a booted host and never with the real container. Not shown:
  that the portless bridge `layer-network` makes comes up with `ConfigureWithoutCarrier` and takes the address `hps-ips-launch` puts on
  it; that the DHCP probe works out of a bridge with no port and no carrier (a probe that cannot run does not stop the start, so a failure
  here would show as the line "could not run", not as a refusal); that `podman image exists` finds an image by the name the archive's
  `RepoTags` gives when podman prints it with `localhost/`; that the container, started on the seeded `srv` and `hps-system`, reaches
  a configured cluster, binds dnsmasq and lighttpd to the registry's address and interface and passes `pre-start-checks.sh` with an
  empty `hps-resources`; that a copy of the replica made as root keeps the owners and modes the container's user needs (the verb copies
  with `cp -a`; `hps-state verify` is the check of the replica, not of the copy); and the time of the unpack and of the copy.
- The container's address is not the address its services bind to: the registry decides that (see "The bridge and the address of the
  container"). A test host that is to serve on a bridge of its own needs `IPS_BRIDGE` named as the cluster's `network_dhcp_iface`, and its
  boot bridge another name; no verb changes the registry of the seeded copy.
- The cutover order has the old boot server stopped after the host is prepared, because the verbs go through it. The freeze
  (`hps-state freeze`, `docs/STATE.md` "The freeze") refuses the changes between the last seed and the stop, and the unit started at
  step 9 of the runsheet starts the container by itself once the old boot server has stopped answering DHCP ("The armed start"); both are
  written from the code and first tested on fixtures and shims. The cutover has since run on real hosts: end to end on the nested cluster
  `flt` on 10 December 2026, where the new boot server answered the operator API at the same address with the same credential and certificate,
  and on the lab's DL360 `base-001` on 11 December 2026, where a first stand-down at 19:45 UTC failed at the image load and was taken back, and a
  second at 22:05 UTC left the boot server running there (`plans/PLAN.md`, "Record, 10 December 2026"). The way back through `ips-image --remove`
  called from the new boot server itself ran on `flt` on 11 December 2026: the call ends in a connection error after 11 seconds (exit 70) and
  stops the unit. Not established: that the probe sees an old boot server whose DHCP server is down (the probe hears a foreign DHCP server, never another
  HPS boot server, and the armed start's holder check asks for the address by ARP instead); that every script a node runs at boot tolerates the
  refusal of a report while frozen; what happens to a push from the new boot server to the host it runs on; and whether the old machine can
  hold a replica (it can if it is a disk host of the layer, and nothing here makes it one).
- `ips-resources` is written from the code and tested on fixtures (a fixture resource tree and a file:// root), never against a real
  `hps-resources` or a host. Not shown: the real size of each set (the estimates are from the folder sizes of the lab boot server, not from a manifest); that
  curl continues a part file over HTTP from the web server as it does from a file (`-C -` needs the server's byte ranges, which `server.range-requests`
  enables); that one call of a gigabyte set stays inside the 900 seconds the dispatcher waits for a reply (`--max-seconds` stops it between
  files and the call is repeated, but a single file that takes longer than the wait is not covered); that the layer's ctrl-exec passes the long argument list
  of `--all` (a manifest URL and seven options); and that `nice -n 19` hashing on a host with a slow disk leaves its other work alone.
- The cause of the exit 255 of `lighttpd` in lab jobs 50 and 51 is not established. Both ran the code of 4 December, not the boot server's own
  ("The code of the container"; fixed). From the generator (`lib/functions.d/create-config-lighttpd.sh`) lighttpd needs, to start: its `lighttpd.conf` (made by
  the container's start, which does not check that the generator succeeded); `lighttpd-upload` beside it (made by the generator); `<hps-system>/http` (made by the
  seed); the user `www-data` and the modules `mod_alias`, `mod_access`, `mod_cgi`, `mod_dirlisting` and `mod_accesslog` (the image's; no HPS code makes them);
  and port 80 on `network_dhcp_ip` free. The alias trees are not looked at until a request (`core` makes them). The container is on the host's network, so
  port 80 is the host's: a host with `tangd.socket` on its default port 80 holds `[::]:80` (the package enables it, so every host of an image built before `bootstrap-image/disables` did; `init` now stops it where `key-server-setup` has not run, `key-server-setup` refuses port 80 where `IPS_IMAGE` is set, and `bootstrap-ips-prepare` refuses to start the container while anything listens on port 80 on a wildcard address or on the container's address), and a bind to one address on that port
  is refused with `Address already in use`, which lighttpd answers with exit 255. That is the best-supported reading and is not shown: `hps-bootstrap ips-log HOST
  --program lighttpd` and `ips-status` (a `WILDCARD tcp ... 80 ... host` line) decide it. `hps-ips-check` fails at its first check, `boot_manager POST log_message`
  (`no HTTP answer` or an HTTP status that is not 200 from `http://<network_dhcp_ip>/cgi-bin/boot_manager.sh`), whenever lighttpd does not answer.
- `ips-log` is tested on a fixture tree and a shim for podman: that the tree on a real state volume has the files and names the fixture has (`supervisord.log`,
  `ips/<program>/<date>.log` written by the container's rsyslog under the real `HPS_LOG`), that supervisord's syslog output reaches rsyslog on a host, and that
  the container's `podman logs` shows what supervisord prints on its own stdout, are read from `configure-supervisor.sh` and `create-config-rsyslog.sh` and not
  seen on a host. The code comparison of `disk-show` and `ips-status` is by id; it does not say how far behind the host is. `ips-seed` writes the tarball of the
  boot server's tree to `packages/cnh` at each `--apply`; nothing prunes it but `hps-cnh-publish --prune`.
- `ips-op` is tested on shims: podman, and a fixture of the state volume and of `bootstrap.conf`. Not shown on a host: that `podman exec` of `/srv/hps-system/ips-admin/ips-admin-exec` in the running container finds `/srv/hps.conf`, the registry of the new cluster and the tools in the form the gate expects (the container is the boot server's own image and the gate is its code, which makes it the best-supported reading and not a proof); that `ENVEXEC_CALLER_NAME=layer-host` reaches the gate's audit line through `podman exec --env`; that the verbs an onboarding needs (`hps-onboard list`, `show`, `assign`) take no argument outside the token rule; and that the 300 second limit and the output bounds are enough for `hps-node` and `hps-storage` calls of a real cluster. The host does not check which boot server made a cluster: it holds one pairing and reads the `new_cluster` line. A seed from a replica written before this record exists has no such line and needs `--allow-op`. The verbs that need a `/` in a storage dataset or a key server URL and those that need a confidential input other than the three are not open in this form; an IPv4 CIDR is.
- The `virtualisation:` line reads `virsh dumpxml` and `/sys/module/kvm_*/parameters/nested` and is tested on shims and fixtures. Not shown: the text of the domain type on a real libvirt of the layer, the value form (`Y`, `N`, `1` or `0` are all read), and what libvirt does at `vm-define` or at the start of a `kvm` domain with no `/dev/kvm` (whether libvirt refuses the definition or only the start is not established; `vm-define` has no check).
- The held debs of the layer image (`bootstrap/debs`, `bootstrap/sets`) are not delivered, because the web server does not serve them. A host
  with no debs cannot run `hps-bootstrap build`. `vendor` and `distros` are not in a set.
- A starter or a pin that a host names but this boot server does not hold is a note of the manifest call, not a refusal; the set is then without it.
  A host of the layer that is pinned to an older `bootstrap_version` than the newest is not served that image by `bootstrap`.
- The name of the image in the archive is read from `manifest.json` of a docker-format archive (`podman save --format docker-archive`). An
  OCI archive names no `RepoTags`, and `--image NAME` is then required.
- `hps-state promote` and `live/` are not used: the seed copies `replica/current`, not `live/`, and nothing maps `live/` to `srv/`.
  The holder test that would make `live/` the state of a running boot server is not built (docs/STATE.md).
- A first deployment after an update (the `--first-deployment` wipe) is unchanged and loses the state volume as before; the update is the
  way that does not.
- A new cluster ("A new cluster") is tested on fixtures only: the real `scripts/cluster-bootstrap.sh`, registry and pre-start checks run against a
  tarball of this tree on the development host, never on the layer's own userland and never with the real container. Not shown: that
  `scripts/cluster-bootstrap.sh` runs on the layer's image (it sources `lib/functions.sh` and runs `bin/hps-cluster-config`, which need `jq` and
  `perl` with the modules of `lib/perl`; the node script names a missing `jq` or `perl` and exit 4, and nothing else is checked before the
  run); that the files made by root on the host with no group `hps` are brought to the group the container uses by its start
  (`supervisor_fix_state_permissions`); that the container started on that `srv` makes its dispatcher CA, key and agent. With an empty `hps-resources` it did not (lab job 50:
  `ctrl-exec-agent` and `ctrl-exec-api` exited 127, `lighttpd` 255, `hps-ips-check` 1): `ce_dispatcher_bring_up` installs the dispatcher from the tarball under
  `hps-resources/packages/ctrl-exec` and that directory was empty. With `core` delivered ("Resources") the dispatcher, the agent, the API, `lighttpd`
  and `hps-ips-check` are expected to come up; that is not yet shown on a host, and lighttpd is the exception named above. Also not shown: that `pre-start-checks.sh` passes on it, and which sockets the
  container's services open beyond `network_dhcp_ip` (the container is on the host's network; `ips-status` reads them).
- A new cluster's secrets exist only on the state volume of the host that made them. Nothing copies them off until `hps-state` pushes a boot
  server that holds them, and the layer has none to push from: the volume is a single copy.
- The refusal of an address inside a network of the calling boot server's cluster covers the provisioning network (`network_cidr`) and
  `network_layout`. Other networks of that cluster (the storage subnets) and networks the real site reaches by routing are not known to the
  verb. With a bridge of its own the refusal is lifted, and the address is then only as safe as that bridge is empty.
- The addresses of the container are decided on the host (`bootstrap.conf`); the verb cannot read the host's file, so the name of the bridge and the
  container's address are checked by the node script, and the verb's subnets by the verb on this boot server's registry at the time of the call.

- The cluster VM ("The cluster VM") is tested with shims for `virsh`, `systemctl`, `lsblk` and the node scripts, and on no booted host. Not shown: that
  `vm-define` and `vm-start` run on the Debian image as they do on NixOS (paths other than the firmware, `virsh` of the Debian libvirt, `bridge` on the script
  path for VLAN ports), that OVMF boots the stock starter from the container of the same host, and that `--host-disk` accepts the data disks of a real
  disk host (its checks read `/sys/class/block`, `/proc/mdstat` and the mounts of the layer).
- `bootstrap_reserve_mem_mib`: 8192 MiB is a working default, the figure `host-reserve-apply` keeps for a base host, and nothing measured it. The VM's memory
  then equals the `MemoryMax` of `machine.slice`, and QEMU's own memory (`vm-define` allows 256 MiB and 1/16 of the guest) counts against the same limit.
  Whether a VM at that size survives its first hours is not shown; the reserve is measured in s1 and again at step 22. The layer's two reserves are one
  budget: `bootstrap_reserve_mem_mib` sizes the VM and `host_reserve_mem_mib` (8192 on a base unless the key says otherwise) sets what `vm-start` accepts;
  a `host_reserve_mem_mib` above the bootstrap reserve makes the record refused (or `vm-start` refuse it later, when the key changed after the record).
- The CPUs. `host-reserve-apply` sets `AllowedCPUs` of `machine.slice` to the online CPUs less the 2 it keeps for a base host, so the VM, defined with every CPU
  of the host, runs its vCPUs on the others.
- A boot server that comes after the VM. The unit is ordered after `hps-ips.service` and waits for no answer. The VM's firmware tries the network for a bounded
  time and then its (empty) disks; the design's `cluster-vm-ensure` waits until a boot server answers the boot services before it starts the VM, and that wait is
  not built. A VM that gave up before its boot server answered is started again by `systemctl restart hps-cluster-vm.service` on the host.
- Whole disks that already carry a pool. The VM sees each disk as a virtio disk with the serial `cluster-vm-d<N>` (the order of the record) and derives its ZFS host
  id from its MAC; a pool made in an earlier life of the disks under other serials or another MAC is found by the VM by its labels, and whether it imports
  with the host id of the new MAC is not shown (a pool last imported by another host id is refused by a plain `zpool import`). The record keeps the order and the MAC
  fixed (a change is refused) for this reason; `hps-bootstrap cluster-vm` itself reads and checks no pool. The pool is taken over by `hps-storage <vm> adopt-pool`
  ("Taking over the host's pool"), which has been run against shims only (below).
- `hps-storage adopt-pool`:
  - On a real ZFS: that a pool left active by a stopped bare machine (clean `hps-storage down`, which does not export the pool, and after a power loss) lists as
    ONLINE under the VM's virtio disks and imports with `-f` there; that `zpool import` or its refusal names the last host and its id in the words the script reads
    (`Last accessed by NAME (hostid=ID)`; where none shows, the report says `unknown`); that `by-id` names of the virtio disks (`cluster-vm-d<N>` serials) find a
    pool labelled with the paths of the bare machine's disks. Only shims of `zpool` were run.
  - That the registry can say two records are one machine: no tool writes the link today. `hps-onboard add` refuses a MAC that a host holds, and the NIC list `macs`
    of a BSL host is not written by the deployment, so a bootstrap host and the earlier record of the same machine are tied only when something puts one's key in the
    other's NIC list. Until that is written the verb refuses with `not-same-machine` for the realistic flow, and tests build the link by hand in fixtures.
  - The markers cannot be cleared: after the way back both records carry both markers and a further adopt is refused. A VM that is removed and made again for the
    same disks needs a decision on how the markers are cleared.
  - The time `up` takes on the VM after the import (unlock, exports) and the healer's pass (`storage_back`) after it were not measured.
  - Workload legs, IQNs and remote portals are listed stale and left; the next piece of work rewrites them.
- More than eight data disks (`vm-define` takes eight), a data disk whose `/dev/disk/by-id` name changes with the controller or the firmware, and the network
  port or the disk controller handed to the VM itself (PCI passthrough: needs the IOMMU on, the device's group bound to `vfio-pci` before the unit, the
  layer's own boot disk and boot NIC kept out of it, and a record of the device by PCI address beside the disks; not built).
- That a MAC held by a record of no link and no TYPE of a bootstrap host is the VM: the verb accepts it (a host is its MAC) and says which record it is in the
  dry run, but a thin host with the same MAC on the wire would be made the VM's record.
- The time of `hps-bootstrap cluster-vm --remove --apply`: it waits for the unit's stop, up to the 180 seconds of the shutdown and the power off after it, and the
  ctrl-exec call's own time limit for a script was not read.
- The host VMs ("Host VMs") are tested with shims for `virsh`, `systemctl`, `lsblk` and the node scripts, and on no booted host. Not shown: that the drop-ins order the instances at a real start and reverse at a real stop (the files and the `After=` lines are tested, not systemd's use of them), that a compute host that boots into RAM reaches the boot server of its own host, that several VMs of the layer run with hardware virtualisation nested in the physical machine and run guests of their own, that the sum checks match what `vm-start` accepts at the budget of a booted host, and that a VM of a higher order is ready to start once the `vm-start` of the lower order has returned (the unit waits for `vm-start`, not for the guest's network boot). The 8192 MiB reserve is the same working default as the cluster VM's. `hps-storage adopt-pool` reads `cluster_vm` only.

## What the next part takes from this one

- `bootstrap-deploy`, `bootstrap-slot-write` and the units of "The layer at run time": the update (`hps-bootstrap update`,
  "Updating the image") writes a new slot with `bootstrap-slot-write --oneshot` and `init` sets the default through
  `bootstrap-trial-confirm` after the new image has run. The part of the design's update rule that is not built is the holder: the
  update refuses to name the holder once the holder and standby state exists.
- `bootstrap/<version>/` (the six files) and its `manifest.json`: `bootstrap-slot-write` verifies the sha256 of
  each file, and the version is the one in `/etc/hps-bootstrap-release` of a running layer.
- The `LAYOUT` lines of `boot-disk-layout`, and the labels and names above.
- `hps-bootstrap build --dry-run` as the check that the held set is complete before a build.
