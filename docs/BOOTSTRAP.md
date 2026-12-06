# The bootstrap image and the boot disk

A disk host (a storage host or the DRH) has two layers: a small Debian system on its boot disk or disks, and the
cluster VM above it (`plans/steps-12-14-design.md`, step 13). This document covers the first part of step 13: the
image of that small system, and the layout of the disk it lives on. The tools are `bin/hps-bootstrap build`,
`bootstrap/scripts/boot-disk-layout`, and the inputs in `bootstrap-image/`. Writing the image to a disk, the
slots, the unit that starts the boot server container, the cluster VM and the update are later parts of the step
and are not here.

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
    perl; podman with crun and netavark; qemu, OVMF, libvirt; the ctrl-exec agent and its common package; and the
    tools of the disk layout (`gdisk`, `dosfstools`, `mdadm`). It holds no sshd and no ZFS: a package of either
    in the set the image would need refuses the build.

What HPS puts into it
:   The scripts of `bootstrap/scripts` (`state-key`, `key-server-setup`, `ips-state-receive`, `ips-state-status`,
    `timesync-config`) and `hps-state` in `/usr/local/sbin`, with `HPS/State/Receive.pm` in
    `/usr/local/lib/perl`, where `hps-state` looks; the node scripts of `bootstrap-image/node-scripts`
    (`vm-define`, `vm-start`, `vm-stop`, `vm-status`, `net-bridge-ensure`, `cnh-ips-bootstrap`,
    `cnh-ips-status`) in `/usr/local/sbin`; the units `hps-state-unlock.service` and `hps-state.target` and the
    unit `hps-timesync.service` in `/etc/systemd/system`. `agent-setup` is not in it: it is for a host HPS does not boot, and no document is in it, so that a change of text does not change the version.

How it is wired
:   The units named in `bootstrap-image/units` are enabled (a link in the `.wants` directory of each `WantedBy=`
    of the unit's own `[Install]`; a unit that no package or file of the image provides refuses the build). The
    units of `bootstrap-image/masks` (apt's four timer and service units) are masked, and
    `etc/apt/apt.conf.d/99hps-no-periodic` turns apt's periodic jobs off: the layer makes no outside contact. The
    agent's `scripts.conf` is written from `bootstrap/allowlist` (the same format and the same entries as
    `agent-setup` writes), and `agent.conf` gets the `bootstrap` profile with the capabilities and the script path
    `agent-setup` uses (a test holds the two lists equal). The package of the agent must leave an
    `/etc/ctrl-exec-agent/agent.conf`; without it the build is refused. `ctrl-exec-agent.service` is not enabled:
    it has no certificate before the host is paired. `systemd-networkd` takes the boot NIC by DHCP; `/etc/fstab`
    mounts the label `hps-persist` on `/hps-persist` with `nofail`, and a drop-in makes the unlock wait for it;
    `hps-timesync.service` points timesyncd at the boot server (`IPS_ADDRESS` in `bootstrap.conf`, else
    `hps.ips=` on the kernel line) and sets an empty `FallbackNTP=`, so no public time server is asked;
    `/etc/default/hps-bootstrap` holds the Debian paths of the OVMF firmware for `vm-define`, and the build
    refuses an image in which they are not there.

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
debootstrap, so that every missing package is named at once; debootstrap's own resolver decides what it installs,
and it fetches nothing but the `file://` repository the build gives it.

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
    component `main`, architecture `amd64`. The defaults are `trixie`, `http://deb.debian.org/debian` and
    `http://security.debian.org/debian-security`; the cluster keys `bootstrap_debian_release`,
    `bootstrap_debian_mirror` and `bootstrap_debian_security_mirror` name others, and the options override the keys.
    The only way out is the proxy: `--proxy`, else the cluster key `egress_proxy`. With none, and an address that is
    not `file://`, the sync is refused (exit 3). A proxy that refuses is reported with its address and the host it
    was asked for, exit 1. The hosts the proxy is asked for are the two mirrors.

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
:   `ctrl-exec-agent` and `ctrl-exec-common` (named in `bootstrap-image/local-packages`, `NAME DIRECTORY`) and the
    optional extras of the cluster key `bootstrap_extra_packages` (`NAME=DIRECTORY` entries, for example
    `ssacli=packages/hpe`; not in the default list) come from sets the boot server holds under
    `<resources>/DIRECTORY` (the directory itself or a version directory below it), the newest
    `NAME_<version>_<arch>.deb` that the set's `SHA256SUMS`, or `<file>.sha256`, vouches for. A file with no checksum,
    or one that does not match, refuses the sync. The network is never used for them. An extra is added to the roots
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

Admission and audit
:   Like `hps-starter sync`, `sync` is run by an operator on the boot server and is not open to the operator API
    (`ips-admin` allows `hps-starter list` and `verify` only, because a sync fetches). Its record is `SYNC.json` and
    the output, which names the suites and their dates.

What the boot server image gains
:   `debootstrap` and `squashfs-tools` (the build), and `debian-archive-keyring` (the keyring the sync verifies
    against). The rest it has already: `curl` and `gpg` (which brings `gpgv`) and `xz-utils` and `dpkg`
    (`hps-container/Dockerfile`).

### The version and the bytes

The version is the first 12 hex digits of the sha256 of the inputs: the name, version, architecture and sha256 of
every package the image holds; the path, content and mode of every file HPS puts in; the lists of
`bootstrap-image/`; the `bootstrap/allowlist`; and the build format (`$HPS::Bootstrap::Image::BUILD_FORMAT`,
raised when a change of the build steps changes what an image holds). The same inputs give the same version, in
any directory, and a changed package, script, unit or overlay file gives another version. Nothing that depends on
the clock is an input. The version is written into the image as `/etc/hps-bootstrap-release`.

The bytes are made the same by these steps: every file time in the image is `1767225600` (`SOURCE_DATE_EPOCH`
for debootstrap and the initramfs, `-all-time` and `-mkfs-time` for `mksquashfs`, `-reproducible`); the build
runs with `umask 022`, `LC_ALL=C` and `TZ=UTC`; the files a package install leaves with a time or a random value
are removed from the tree (the ldconfig cache, the systemd random seed, logs, the apt lists and caches, the
`*-old` files of dpkg and debconf, `/tmp`, `/run`), and `/etc/machine-id` is empty. What the build cannot
control is the packages' own maintainer scripts and the initramfs: a script that writes a time or a random value
in a place not listed gives other bytes for the same version. The build does not hide this:

- `hps-bootstrap build` of a version that is published and verifies prints `built already` and builds nothing;
- `hps-bootstrap build --rebuild-check` builds again and compares the bytes with the published image; other bytes
  are refused (exit 3) with `the build is not reproducible here`, and nothing is published or replaced;
- a build whose version is published with other bytes is refused, not published over it.

The first real build on the boot server is the proof that the steps above are enough; it has not been run.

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
writes nothing; it needs neither `debootstrap` nor root. A real build needs `debootstrap` and `squashfs-tools`
(Debian packages) and runs as root, because debootstrap makes device nodes and mounts `/proc`. The work directory
is `<out>/.work-<pid>`; it is removed at the end, whether the build succeeded or not, and is left in place with a
message when a mount is still under it (never removed through a mount). The published files take the owner of the
`--out` directory, so nothing root-owned is left outside `<out>/<version>/` and what is there is owned by the
caller's account. Exit: 0 done, 1 failed, 2 usage, 3 refused, 4 something named is not there (the held directory,
a tool).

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

What it never does
:   Touch a disk that is not named by `--boot-disk`: every device in the plan is a boot disk, one of its
    partitions or one of the two array names (a test reads the plan and fails on any other path).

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

## What is not established

- A build with the real `debootstrap` and `mksquashfs`: the tests use shims that read the repository the build
  writes and the squashfs arguments the build gives. Whether debootstrap accepts the Packages and Release
  files as written (an unsigned index, `Packages` and `Packages.gz`), the names of the Debian 13 packages in the
  list, the closure the real resolver installs, and the bytes of two real builds are shown by the first build.
- That the initramfs made at package install holds live-boot's hooks and that `SOURCE_DATE_EPOCH` makes it
  reproducible.
- That the NIC name patterns of `20-hps-boot.network` match the hardware, and how `net-bridge-ensure` and
  networkd share the NIC; the first boot shows it.
- The names of the OVMF files of the Debian package (`OVMF_CODE_4M.fd`, `OVMF_VARS_4M.fd`); the build refuses an
  image without them.
- That the mdadm arrays assemble on the image with the host name ignored, as described above, and that a pair
  assembled from one member comes up degraded with the persist and state paths the scripts use.
- The firmware behaviour of real hardware (the order of the boot entries, the time the network try takes, BIOS
  machines), which is step 19.
- The size of `hps-boot` (8 GiB) against two real images, and of the state part against the replicated resources.
  Both are options of the layout script.

## What the next part takes from this one

- `bootstrap/<version>/` (the six files) and its `manifest.json`: `bootstrap-slot-write` verifies the sha256 of
  each file, and the version is the one in `/etc/hps-bootstrap-release` of a running layer.
- The `LAYOUT` lines of `boot-disk-layout`, and the labels and names above.
- `hps-bootstrap build --dry-run` as the check that the held set is complete before a build.
