# Stock starter and package repository

The IPS holds, per OS and release, two sets of plain files that it serves over
its own web server: the **starter** (the distribution's own kernel and
initramfs, unmodified, with no HPS logic in it) and a **package repository**
(the applications that go on top). One verb, `hps-starter`, fills both from
upstream while upstream is reachable. After that the IPS needs no upstream to
boot a node or to give it packages. This is step 1 of `plans/PLAN.md`; the
node bundle that uses them is step 2. The site repository of
`docs/REPOSITORY.md` (built images, held on the builder) is a separate thing
and stays until the image profiles are retired.

## Layout

| what | where on the IPS | URL |
| --- | --- | --- |
| starter | `<resources>/starter/<os>/<version>/` | `http://<ips>/starter/<os>/<version>/` |
| package repository | `<resources>/packages/<os>/<version>/` | `http://<ips>/packages/<os>/<version>/` |

`<resources>` is `/srv/hps-resources` on the IPS. `<os>` is `nixos` or `alpine`
(`Alpine`, below) and `<version>` is the OS release (`26.05`, `3.24`), the
same word that ends the host's `os_id` (`x86_64:nixos:26.05`). The `starter/`
tree is aliased by the generated lighttpd configuration, so an IPS must be
restarted (or its web server configuration regenerated) once after this
change; `packages/` was served already.

NixOS starter, `starter/nixos/26.05/`:

| file | what |
| --- | --- |
| `bzImage`, `initrd` | Hydra's stock netboot build of the release job `nixos/release-26.05/nixos.netboot.x86_64-linux`, byte for byte |
| `netboot.ipxe` | Hydra's own boot script, kept as the record of the stock arguments |
| `manifest.json` | see below |

NixOS package repository, `packages/nixos/26.05/`: a plain HTTP Nix binary
cache. `nix-cache-info`, one `<hash>.narinfo` per store path and the
`nar/<hash>.nar.xz` files they name, exactly as `cache.nixos.org` publishes
them, so the upstream signatures stay valid (a node trusts the stock key). It
holds the closure of the packages in `lib/starter/nixos.packages` (libvirt,
QEMU, open-iscsi, mdadm, targetcli-fb, jq, smartmontools, tcpdump, xxd, and perl, the Perl modules and openssl the agent needs); ZFS is already in the starter. Which node gets which package is
`lib/starter/nixos.roles` (`docs/BUNDLE.md`). A node reads the repository with
`--option substituters http://<ips>/packages/nixos/26.05`.

## Manifests

Each directory ends with `manifest.json`, written last, so a directory with a
manifest is complete. It records the upstream release identity
(`26.05.14234.f1e5c356f35d`), when it was synced and, for every file, its size
and sha256. The starter manifest also gives each file's upstream URL, the
Hydra build number, the stock kernel arguments (`cmdline`) and the `init` path.
The repository manifest gives the upstream cache, the store path list it was
resolved from, the package list's sha256 and the store path each package name
resolved to (`roots`); a file's URL is the upstream cache plus its path.

## The verb

```
hps-starter sync <os> [--release V] [--only starter|repository] [--proxy http://HOST:PORT]
                      [--packages FILE] [--store-paths FILE] [--hydra URL] [--releases URL] [--cache URL]
hps-starter list [--json]
hps-starter verify [<os> [--release V]]
```

`list` and `verify` are open to the operator API: `hps-op --cred FILE hps-starter list`
and `hps-op --cred FILE hps-starter verify` (read-only). `sync` and `add-local` are not
open to it, because they fetch or write (`ips-admin/ips-admin-exec`), and no operator
API route to `sync` exists. `sync` is an IPS tool that writes the resources tree, so it
runs as root inside the boot server's container, as
`/srv/hps-system/bin/hps-starter sync nixos`. Where the boot server runs under docker,
that is `docker exec NAME /srv/hps-system/bin/hps-starter sync nixos`, with NAME the
container's name. On a layer host, where the boot server runs under `hps-ips.service`,
no operator route reaches it.

`sync`
: Fills the starter and the repository. The proxy is `--proxy`, else the
  cluster key `egress_proxy`, else none. A file that is present with the
  recorded size and sha256 is kept. Anything else goes to a temporary name,
  is checked (the starter against Hydra's record, a nar against its narinfo
  `FileSize` and `FileHash`) and is renamed into place. A second run with an
  unchanged release and package list fetches no nar and no narinfo. When the
  package list changes, what the repository no longer holds is removed. When
  upstream refuses or cannot be reached, `sync` stops with exit 1 and a line
  that names the host, the proxy used and the URL, for example
  `upstream refused or unreachable via proxy http://10.100.1.2:3128: host
  hydra.nixos.org: curl: (56) CONNECT tunnel failed, response 403`.
  `sync alpine` is its own section below (`--alpine URL` names its upstream root).
  `--only starter` or `--only repository` fills one part (the repository
  follows the release of the synced starter). `--hydra`, `--releases` and
  `--cache` replace the three upstream roots with a mirror, or with a
  `file:///dir` laid out the same way (the tests and the first lab trial use
  that: no network).

`list`
: One row per synced starter and repository: OS, release, release identity,
  file count, size, time of the sync.

`verify`
: Reads every file back against its manifest (size and sha256). Last line
  `VERIFY ok sets=2 bad=0`; exit 1 when a file is missing or differs, 4 when
  nothing is synced.

`sync` also keeps the OS registry entry `x86_64:<os>:<release>` that `hps-onboard assign --os`
needs ("OS ... is not in the OS registry" otherwise). It writes name, version, arch, status
`prod`, `hps_types` and `boot` (`manifest` for NixOS, as `os_seed_nixos` makes it, `starter` for
Alpine) every time, over whatever is there, so a hand-made entry becomes the one the sync writes and a
second sync changes nothing. On a host with no IPS configuration (`/srv/hps-config`) it writes none.

### What `sync nixos` needs from the host

- `curl`, and for the repository `xz` (the package `xz-utils`) to read the
  release's `store-paths.xz`. Without `xz`, `--store-paths FILE` names the list
  already decompressed (`xz -dc store-paths.xz > store-paths.txt`).
- Upstream hosts, all HTTPS on port 443: `hydra.nixos.org` (the starter),
  `releases.nixos.org` (the release's store path list) and `cache.nixos.org`
  (the repository). A proxy that allowlists hosts must allow these three.

### How a package name becomes a store path

The IPS has no Nix. The release publishes `store-paths.xz`, every store path of
the release for every system. A line of `lib/starter/nixos.packages` such as
`libvirt` matches `libvirt-<version>` in it; the release's x86_64 copy is the
candidate whose closure holds the starter's own glibc. The closure is walked
over HTTP through the `References:` lines of the narinfo files. Two x86_64
candidates for one name (openssl, which the release holds in several versions)
are refused, not guessed; a pure-Perl module cannot be told from its other
systems this way. For those a line of the list can be `NAME /nix/store/<hash>-<name>`:
the store path is the root as it stands, with no search (the list names the
`JSON` module that the starter already holds, and the bin output of the
starter's own openssl; `docs/BUNDLE.md`).

## Alpine

`hps-starter sync alpine` (release `3.24`, Alpine 3.24.4) makes two sets from ONE
snapshot of Alpine's repository, plain files like the NixOS ones:

| what | where on the IPS | holds |
| --- | --- | --- |
| starter | `starter/alpine/3.24/` | `vmlinuz-lts`, `initramfs-lts`, `manifest.json` |
| repository | `packages/alpine/3.24/{main,community}/x86_64/` | Alpine's own `APKINDEX.tar.gz` and the `.apk` files of the closure, byte for byte |
| local repository | `packages/alpine/3.24/local/x86_64/` | the local packages and an unsigned index, only when there are some |

The index is read once, `lib/starter/alpine.packages` is resolved in it (depends, provides,
`install_if`: the `-openrc` subpackages), and every package is proved against its index line
(size and the control-stream checksum `C:`). A package that pins another exactly (`zfs-lts`
needs `linux-lts=6.18.63-r0`) must find that version in the set, else the sync refuses:
the repository is not one snapshot, and a ZFS module loads only into the kernel it was built
for. Alpine's signatures are kept as they are; `apk` on the node checks them with the stock
keys. HPS signs nothing.

**The matched starter.** The netboot kernel of a point release lags the repository (3.24.4 shipped
6.18.60, the repository has 6.18.63 and `zfs-lts` only for that). When they are the same, the stock
`vmlinuz-lts` and `initramfs-lts` are used byte for byte. When they differ, the starter is
`boot/vmlinuz-lts` of the repository's `linux-lts` package (the file the netboot tree is made of) and
the stock initramfs with its module directory replaced by the repository kernel's: the same module
names, their dependencies from `modules.dep`, and the kernel's own module index files, so the
initramfs loads its drivers. Everything else in it, `init` included, is the stock file; a test
compares them. The manifest says `assembled`, the two kernel releases, and the sha256 of both stock
files. Nothing is compiled and nothing is built from source: the assembly is a gzip and a cpio.

**No modloop.** The stock netboot loads a 290 MiB squashfs of modules and firmware into RAM; that
file cannot be rebuilt without breaking its signature. The starter runs with `modloop=none` and the
node installs `linux-lts` from the repository (signed) into RAM with `apk`, without scripts,
`linux-firmware-none` satisfying the kernel's firmware dependency (the 108 firmware packages, 930 MiB
of the repository the feasibility check measured, are not held or sent).

**Local packages.** A line `NAME local` in the list names a package that Alpine does not have
(`ctrl-exec-agent`, `nagios-check`, `hps-nagios-plugins`). `hps-starter add-local alpine --from DIR
FILE.apk...` copies built `.apk` files to `local/alpine/3.24/`; `sync` puts them in the repository's
`local/` directory with an index it writes itself (`HPS::Apk`, plain Perl). They carry no Alpine
signature and a node installs them knowing so (`--allow-untrusted`, from the local repository only).
Until a package is added, `sync` ends with `missing_local=...` and says so; a role that names it is
refused by the package list (`node_role_packages`), never silently left out. The four are built
on the builder and packed on the IPS side (`docs/BUILDER.md` "Local packages"): the static executor
and the static `om`, then `HPS::Apk::pack_apk`; `add-local alpine` then `sync alpine` and `verify`
are the same two steps for any further local package.

**A local set that replaces stock packages.** `libvirt-apparmor local` is one line for a set: the
AppArmor build of libvirt is the meta package `libvirt-apparmor` and the rebuilt subpackages it
depends on, which keep Alpine's names (`libvirt-daemon`, `libvirt-qemu`, `libvirt-libs`, ...) at release
`-r100` (`docs/BUILDER.md` "Local packages: the Alpine chroot"). `add-local alpine` takes all of the
apks; `sync` treats every apk in `local/alpine/<release>/` as a candidate that stands in the place of the
snapshot's package of the same name for the resolution. The names the list marks `local` are the roots;
the others are served only when something in the closure depends on them. So the local repository
holds the whole rebuilt set, the stock `libvirt-*` packages are not fetched or held (a node cannot
install the stock daemon from this repository), and `manifest.json` lists each served local package under
`local` (the roots under `roots`, as `local/<name>`). A name in the list without `local` that a local apk
also has resolves to the local one; that is the rule, not a conflict. The local index carries `install_if`,
the provider priority and the origin of an abuild-made apk.

`verify` and `list` cover Alpine as they do NixOS. `--only starter` is refused (the starter is made
from the repository); `--only repository` is the same as no `--only`.

## What a starter node needs

A node runs from RAM, so its memory holds the starter, the bundle and the packages
of its role as well as the work it does. Measured on nested nodes, the base plus the
applications of a role took about 2,200 MiB on NixOS and about 840 MiB on Alpine. Nested Alpine nodes with their
roles, ZFS and the probe guest running used 1,167 to 1,262 MiB (a paired storage node at rest, 924 MiB).
The footprint of the IPS container itself has not been measured.

## Booting a host from the starter

Assign the host the profile `STARTER` and no pin, from a held host:

```
hps-onboard assign <mac> --type TCH --profile STARTER --os x86_64:nixos:26.05
```

Its iPXE script then loads `starter/nixos/26.05/bzImage` and `initrd` with the
stock kernel arguments from the manifest (which name no console), the console
words of "Seeing a starter boot", and (plan step 2) the arguments the node bundle needs: a hook that makes the unmodified
starter fetch one script from the IPS, and `hps.ips`, `hps.mac`, `hps.os`,
`hps.profile` and `hps.domain` (`docs/BUNDLE.md`). There is no pin and nothing
of HPS in the image: the node boots to the distribution's login, and from the
IPS it gets the sysadmin user, its packages, the ctrl-exec agent and its
pairing. The pairing window starts when the IPS has served the starter its kernel and
initrd, as for a pinned boot, and lasts `CTRL_EXEC_PAIR_WINDOW` seconds. Every other
profile maps to a built image and a pin exactly as before. `hps-onboard repin`
refuses a starter host. The starter must have been synced first; without it
the host gets the iPXE error screen and the IPS log says to run `hps-starter
sync nixos`.

## Seeing a starter boot

The first minutes of a starter boot (the hook, the bundle, the NIC and bridge steps, the sysadmin, the packages)
run before the node's log is forwarded to the IPS, and a boot that stalls reports no result. Two things make
them visible: the serial console of the node, and progress reports that the node sends to the IPS as it goes.

The console
: With the key `boot_console` unset the kernel line carries `console=ttyS0,115200n8 console=ttyS1,115200n8`,
  and `ttyS1` is the DL360's iLO serial port; the kernel binds its serial console to the first of them,
  `ttyS0`, and the last `console=` is `/dev/console`, where init writes. A VM that has one serial port, `ttyS0` (the one whose log
  `hps-workload console` and `hps-workload report` read), has no `ttyS1`, so init's own lines go nowhere it
  can be read. The host key `boot_console` names the port that carries the console:

  ```
  hps-op --cred FILE hps-onboard set-key $MAC --host-key boot_console=ttyS0
  ```

  Allowed values are `ttyS0`, `ttyS1`, `ttyS2` and `ttyS3`, nothing else (the value goes into a kernel
  command line, so it is checked when it is set and again when the line is made; a value that is not one of
  the four is left off and the IPS log says `host key boot_console '...' is not ttyS0 to ttyS3: ignored`).
  The baud rate is the line's own, `115200n8`. The kernel has ONE serial console and it follows the FIRST
  `console=ttyS` word of the line (a later one does not move it), so a named port is the only one on the
  line: with `ttyS0` the starter line carries `console=tty0 console=ttyS0,115200n8`, with `ttyS1`
  `console=tty0 console=ttyS1,115200n8`. With the key unset the line is what it always was
  (`console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8`), so a host with no key is not affected. The key is read when the IPS issues the boot script: reboot the node. A pinned image's line gets
  the same key: the image's own `console=ttyS` words are taken out of its command line and the named port
  is added last, so it is the only serial console there too. A key set to `ttyS0` on a starter once gave
  `console=ttyS1 ... console=ttyS0` and left the console on the missing `ttyS1` (the serial getty looped on
  it); that order is gone. Shown on a starter boot: `ttyS0` on a VM of `s1` (27 November 2026, the whole boot on
  the serial log) and `ttyS1` on the DL360 (28 November 2026).

The progress reports
: Whatever the console, each step of the bundle's init tells the IPS when it starts and when it ends, and
  the node's network once at the start (`docs/BUNDLE.md` "Boot progress"). Read them on the IPS:

  ```
  hps-log ips --grep $MAC
  ```

  Lines look like `boot network: enp1s0 $MAC UP 192.0.2.150/24` (one per NIC: name, MAC, state, IPv4
  addresses, or `no-ipv4`), `boot progress: sysadmin start (bundle 0123456789abcdef)`, `boot progress:
  sysadmin ok (3s)` and, for a step that failed, `boot progress: packages FAILED rc=1 (12s): <last lines>`.
  A start with no end after it is the step the boot is stuck in. Two NICs with an address each on the same
  segment, the second one the registered address, is the signature of both taking DHCP.

Two NICs on one segment
: A node with two NICs on the provisioning segment (every nested node of `s1`) used to fail here: the stock
  starter asked DHCP on both at once, the boot server offered the host's address to both MACs, address
  conflict detection made the boot NIC decline it, dnsmasq disabled the reservation for ten minutes
  (`disabling DHCP static address ... for 10m`), the boot NIC took a pool address, and the bundle's first
  step disconnected the other NIC, the only one that worked, so init lost the IPS and never paired. Now
  the boot server reserves the address for the one MAC the host last booted from (`docs/SECURITY.md`), the
  other NIC gets a pool address, and `other NICs` waits for the boot NIC's address first (`docs/BUNDLE.md`).
  The `boot network:` lines of a healthy boot show the boot NIC with the registered address and the other
  with a pool address (or none); `boot note: other NICs: ...` says what the step waited for.

Both parts are served by the IPS at boot (the kernel line, the bootstrap script and the bundle are made on
request), so they reach a starter node at its next boot once the IPS runs this tree, with no image rebuild.
A pinned image's own scripts are in the image: nothing about progress reports changes there.

## What works on the starter, and what does not yet

Works (shown on the nested cluster `s1`, 2026-11-27)
: Boot, pairing (84 s after power-on), the boot bridge, the other-NICs step, packages, the agent, log
  forwarding, the monitor, and the autostart job, which leaves a guest recorded stopped alone.

Also works (shown on `s1`, 27 November 2026)
: `net-up` on a node with storage or transit networks: the VLAN addresses come from NetworkManager profiles
  (`docs/BUNDLE.md` "The storage and transit addresses"), and the VXLAN networks are built on them. It
  failed before this change (`networkctl reload exited 1`), so no guest could start on a starter node.
  A guest on a starter node is confined: `hps-node confinement <host>` read one guest of `s1` as confined,
  in enforce mode.

Also works on Alpine (shown on the nested lab, 17 November 2026)
: A storage pair and a compute node boot the kernel-matched Alpine starter from the IPS, pair (51 s after the iPXE
  boot request) and answer `node-facts` through the agent, which runs as an unprivileged user. The pair carries the
  probe guest on a mirror over two iSCSI legs. A lost mirror half is reported to the IPS and healed; a double loss
  pauses the guest and `vm-reassemble` brings it back. The guest runs confined under AppArmor in enforce mode (the
  built `libvirt-apparmor` set, installed by `apk`). Time is kept by `ntpd`, the lease is renewed at half its length,
  the host reserve is applied, `node-journal` answers, and a cold start of all three nodes ends with a running
  probe and no line of the egress proxy log naming a node. Shown on nested nodes, not on a physical machine.

Not shown, or different
: `libvirt-guests.service` logged nothing on a starter node (`hps-op --cred FILE hps-node journal <host>
  libvirt-guests.service` reads `-- No entries --`; the starter's own libvirtd unit is written by the node
  bundle). The
  monitor of a node that is only a compute node (TCH) has no `zpool` checks on the starter: `role_monitor`
  adds them for the storage role (SCH) only, as the pinned converged image added them for every node, so a
  host that is both has them. The lab's DL360 is no such host since 11 December 2026: it runs
  its storage hosts and compute hosts as separate host virtual machines on its bootstrap layer.

## Moving an assigned host to the starter, and back

`hps-onboard forget` refuses a host with a pool, exports or workloads, and `assign`
takes only a held host, so a host that carries storage cannot move by forgetting it.
`hps-onboard boot-mode` switches an assigned host between its pinned image and the
starter in place:

```
hps-onboard boot-mode <mac> --starter [--os arch:name:version] [--dry-run] [--json]
hps-onboard boot-mode <mac> --pinned [--pin PIN] [--dry-run] [--json]
```

What it changes
: Only what decides the next boot: `HOST_PROFILE`, `PROFILE`, `os_id` (only with
  `--os`) and `system_pin`. Identity, address, hostname, roles, keys, the pool
  record, the exports and the workload records are not written. It does not
  reboot the host or stop a guest; it takes effect at the host's next boot and
  prints the commands to run (`hps-workload drain`, `hps-node power-off`,
  `hps-bmc on`, `hps-workload undrain`), which it does not run.

The way back
: `--starter` keeps the replaced values in the host key `boot_mode_previous`
  (strings only). `--pinned` with no `--pin` restores exactly those and removes the
  record, so starter then pinned leaves every key as it was (`UPDATED`, the stamp of
  the last write, apart). `--pinned --pin PIN` names another pin and keeps the
  recorded profile; a host with no record needs `--pin` and boots `CONVERGED`.
  `hps-pins delete` refuses the recorded pin while the record exists. A host with
  no record needs `--pin`; the refusal says there is no record to return to.
  The pin must hold the image the profile boots (`CONVERGED` node-converged,
  `CONTAINER_HOST` node-cnh, `BUILDER` node-builder, `DEFAULT` node-base). The tree
  no longer builds node-converged and node-base, so a pin built after that holds
  only node-cnh, node-builder and audit; the move to it is refused, naming the
  missing image, and writes nothing. `hps-onboard repin` refuses the same.

`--dry-run`
: Prints each key with its old and new value and writes nothing. `--json` gives the
  same as data.

It refuses, with exit 3 and nothing written, when
: the host is unknown (exit 4), HELD, or not in `NETWORK_BOOT`;
  it is already in the requested mode;
  the starter and repository for the OS release are not synced or do not verify
  (`hps-starter verify`);
  a word of its `TYPE` has no line in `lib/starter/<os>.roles` (a `DRH`, `CNH` or
  `BLD` host gets the agent only, so it is not moved; a `BASE` host, the machine that runs the cluster's own machines, has its own `BASE` line, the compute list);
  it has a recorded pool and the IPS keysafe holds no pool key for it (the key
  never leaves the IPS, so without it the pool could not be unlocked after the
  starter boot);
  it has `boot_bridge` and the starter of its OS cannot carry a boot bridge;
  the pin to return to no longer exists or does not verify, or there is no record
  and no `--pin`.

Accepting the move
: The records of the way back, `boot_mode_previous` and `system_pin_previous`, keep
  the pins they name from `hps-pins delete` for as long as they exist, and no other
  verb removes them. When the host has been seen to work in its new mode, release them:

  ```
  hps-onboard accept-move <mac> [--dry-run] [--json]
  ```

  It removes both records from the host, logs one `HPS-EVENT` line (kind `node`, subject
  the host name) naming the host, the operator and what was released, and prints for each
  pin the records named whether it still has a reference or has none left. It deletes
  no pin: `hps-pins delete` does that, as a separate step. `--dry-run` runs every check,
  prints the same and writes nothing. After it, `boot-mode --pinned` has no record to
  return to and needs `--pin`.

  It refuses, with exit 3 and nothing written, when the host has neither record; when
  the host boots a pinned image and carries `boot_mode_previous` (the record is the way
  back of a move that is not in effect, so there is no move to accept); when
  `boot_mode_previous` has no readable `at`, or only `system_pin_previous` exists and
  `repinned_at` is missing; and when the host has not booted and paired successfully
  since the switch. The switch time is the `at` of `boot_mode_previous`, or `repinned_at`
  when only `system_pin_previous` exists (the later of the two when both exist). The host
  must show `last_boot_at` after it, `ctrl_exec_paired_at` after it and not before
  `last_boot_at`, and `init_ok` true with the time of `init_result` after it. The refusal
  names each field that failed. Releasing the way back before the new mode has been seen
  to work removes the only route to the image the host last booted.

Capabilities
: What the starter boot of an OS carries is listed in `lib/starter/<os>.caps`, one
  word per line. The one word today is `boot_bridge`: the kernel line has
  `hps.bridge=` and the bundle puts the boot NIC under that bridge. NixOS has it (`docs/BUNDLE.md` "The boot bridge"); Alpine does not. The refusal
  above reads this file, so an OS whose starter lacks the word is refused for a
  host with `boot_bridge` until the OS gains it.

Guests: after the host pairs again the IPS starts the guests the workload records say
are running on it (`docs/WORKLOADS.md` "Guests after a host restart"), unless the host
still carries the host key `drain` or `workload_autostart` is `off`. The `drain`,
`power-off`, `undrain` runsheet above is therefore not raced: the mark is there until
`undrain`, and the guests it stopped are recorded `stopped` or `suspended`.

The host may also be powered off with its guests left running: the node's
shutdown unit stops them in order, and they come back by autostart after the
host has paired and its storage is up, because they stay recorded `running`.
This was run on the physical DL360 on 28 November 2026 in both directions of
image: power-off on the pinned image with eleven guests took 137 s, power-off on
the starter with eleven guests took 103 s, and autostart started 11 of 11 both
times. The `drain` runsheet stays the conservative procedure.

What the pool sees: nothing in the boot of the starter creates, wipes or imports a
pool. `hps-storage up` after pairing imports it (never with `-f`, never creating)
and unlocks it with the key from the IPS, as it does after a pinned boot. The ZFS
hostid is the same in both modes (derived from the host key MAC).

## A nested IPS with no upstream

An inner IPS (a boot server in a container on a container host, `docs/CONTAINER-HOST.md`)
is seeded from its parent by the bootstrap manifest. That manifest carries the pins, the
hps-system tree, the ctrl-exec packages and any catalogue images. It does not carry the
starter by default, and an inner IPS with no internet upstream cannot `hps-starter sync`
one. On such an IPS `hps-onboard boot-mode $MAC --starter` stops with "No starter and
repository for nixos 26.05 on this IPS: nothing synced". The parent can hand it over.

The unit is the one `hps-starter verify` checks: the starter directory
`starter/<os>/<version>/` and the repository directory `packages/<os>/<version>/`. Each
is described by its own `manifest.json` (schema `hps-starter/1` and `hps-repo/1`), which
records every file's size and sha256 and is written last by a sync. `hps-starter` keeps no
other state for the two sets: no current pointer, no separate record that they are present
(the OS registry entry of `sync` is not part of what `verify` reads; for NixOS every IPS
seeds it at start). Carrying the recorded files and the `manifest.json` of each directory is
therefore the same as a sync leaving them, and nothing is faked on the inner IPS.

On the parent, with the starter synced and the OS and release as `nixos` and `26.05`:

```
hps-starter verify nixos --release 26.05
hps-cnh-publish --pin $PIN --starter nixos/26.05
```

`--starter` is repeatable (`--starter nixos/26.05 --starter alpine/3.24`). For each one the
parent first runs the same check as `hps-starter verify`; it refuses (exit 3) when the
starter or the repository is not synced, when a recorded file is missing or differs, and
when a file is a symlink or has an unusable name. The manifest then lists, per directory,
the files its `manifest.json` records and `manifest.json` itself, last. Files in the
directory that the manifest does not record (a leftover from an interrupted sync) are not
carried. Without `--starter` the manifest is exactly what it was.

On the CNH the same `cnh-ips-bootstrap http://$IPS <manifest sha256>` fetches them. A path
under `srv/hps-resources/starter/<os>/<version>/` holds a file name only (no deeper
directory); the repository's files go under `srv/hps-resources/packages/<os>/<version>/`.
Each file is checked by sha256, one already present and equal is not fetched, and the
`manifest.json` of a set is fetched only when every file before it arrived: after a failed
run the set has no manifest (or keeps its old one), so it is never reported complete while
files are missing, and the next run finishes it. The set is large (the NixOS starter is
about 550 MiB and its repository a few hundred more); the bootstrap's free-space check
counts it.

Then, on the inner IPS, through the operator API (`docs/OPERATOR.md`):

```
hps-op --cred $CRED hps-starter list
hps-op --cred $CRED hps-starter verify nixos --release 26.05
```

`hps-starter` is an ips-admin tool open for `list` and `verify` only, so an operator can see
and check what the inner IPS holds without a shell. `sync` and `add-local`, which fetch or
write, are not open. A later bootstrap with a newer manifest replaces changed files; it does
not remove files a newer set no longer names, so the repository may keep an unreferenced
narinfo or nar until the inner IPS prunes it with its own sync.
