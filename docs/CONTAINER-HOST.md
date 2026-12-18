# Container host (CNH)

A container host is an HPS node whose job is to run containers: podman and
the HPS node base, nothing of the storage or compute roles. One
NixOS profile serves metal and guests alike (CS-3.11,
`plans/cs311-container-host.md`). Its first use is to run a cluster's own IPS:
the `hps-container` image on a CNH guest, which is how each cluster of the
scale test gets its IPS (`plans/scale-test.md`, "s<n>-ips (CNH VM)").

Nix is not installed on the development host, so the profile is not evaluated
there, and the node scripts' tests run against shimmed `blkid`, `mkfs.ext4`,
`mount`, `findmnt`, `podman`, `systemctl`, `systemd-run`, `ip`, `iptables`,
`curl` and `sha256sum`. The real runs are the lab's: the CNH guests of the
scale test clusters, which run their IPS this way.

## Role, profile and image

| What | Value |
| --- | --- |
| registry role (`TYPE`) | `CNH` (`hps-onboard assign --type CNH`) |
| host profile (`HOST_PROFILE`) | `CONTAINER_HOST` |
| image profile (pin directory) | `node-cnh` (`nixos_image_profile CONTAINER_HOST`) |
| NixOS module | `nix/modules/profiles/container-host.nix` (`hps.roles = "CNH"`) |
| built by | `nix/build.sh` (default profile list) and the flake package `node-cnh` |

The image carries:

- the HPS node base: the ctrl-exec agent and pairing, `hps-node-init`, the
  resource monitor, `hps-net` (DHCP on the boot NIC only), log forwarding to
  the IPS, time from the IPS, the power-off unit;
- podman as root (rootless is a later step), network backend netavark, overlay
  storage in `/var/lib/containers`, no docker socket or alias;
- the units `hps-cnh-mount` and `hps-ips` (below) and the CNH node scripts.

It leaves out libvirt and QEMU, the LIO target and the pool tools, and no ZFS
pool is created or imported. ZFS userland and the module still come with the
common base of every image.

The CNH node scripts are allowlisted in `container-host.nix` itself
(`services.ctrl-exec-agent.scripts` merges with `hps-ctrl-exec.nix`), so they
exist only on the CNH image, under profile `node` like every node script.

## The CNH disk

The root is RAM. Container images and the IPS state persist only on the CNH
disk:

| Mount point | What |
| --- | --- |
| `/var/lib/containers` | the disk itself (ext4, label `hps-cnh`): podman storage, the image archives (`hps-cnh-images/`) |
| `/var/lib/hps-ips` | bind mount of `<disk>/hps-ips` (mode 0700): the IPS state |

`cnh-disk-prepare <device>` makes the filesystem once: only on a device with no
signature at all (`blkid -p`: no filesystem, RAID member, ZFS label or
partition table). A device already carrying ext4 labelled `hps-cnh` is only
mounted. Any other signature is refused. The mounts are always made by
`hps-cnh-mount.service`: at boot it finds the disk by its label and mounts it,
and `cnh-disk-prepare` restarts it (synchronously; the unit is a oneshot) after
the format, then checks that the unit is active and both mounts are in the
host's mount table. It never formats, and two disks with the label mount
nothing. A prepared and mounted disk leaves the unit alone (a restart would
also restart `hps-ips.service`, which requires it).

Why the script does not mount (IPS-34 item 11, s2 and s3 on 2026-11-12): the
ctrl-exec executor runs every node script in a mount namespace of its own
(`unshare(CLONE_NEWNS)` then `mount(/, MS_REC | MS_PRIVATE)` in ctrl-exec's
`src/ctrl-exec-executor.c`): a private copy of the host's mount table, taken
when the script starts. A mount the script makes lives in that copy and ends
with the script, so `cnh-disk-prepare` reported both mounts and
`cnh-ips-bootstrap`, one second later, refused "`/var/lib/hps-ips` is not
mounted", until a reboot let the unit mount the disk. `systemctl` asks PID 1,
which mounts in the host's namespace, where every later script's copy starts
from. The same copy never gains a mount the unit makes while the script runs,
so every CNH script that needs the disk reads PID 1's table (`findmnt -N 1`),
never `findmnt`'s default view of its own.

## Node scripts

Every script logs each command as `+ <command>` on stderr and prints one result
line last. Exit codes: 0 ok, 2 usage, 3 refused (nothing changed), 1 a command
failed.

| Script | Does | Last line |
| --- | --- | --- |
| `cnh-disk-prepare <device>` | `/dev/vd<x>`, `/dev/sd<x>`, `/dev/md/<name>` or `/dev/disk/by-id/<id>`; ext4 `hps-cnh` on a blank device, then both mounts through `hps-cnh-mount.service` (restarted, checked); idempotent | `CNH-DISK <device> formatted=<yes\|no> containers=<dir> ips=<dir>` |
| `cnh-image-load <url> <sha256>` | fetch an OCI or docker archive over plain http from this node's IPS only (the URL host must be `hps.ips` of the kernel command line, no redirect), verify, keep it as `hps-cnh-images/<sha256>.tar`, `podman load` | `IMAGE <name> <sha256>` |
| `cnh-ips-bootstrap <base> <manifest-sha256>` | fill `/var/lib/hps-ips` from the IPS by manifest (below); every file verified, resumable; refused (3, nothing fetched) when the disk has less free space than the files still to fetch plus a margin (10% of the disk or 1 GiB, whichever is larger) | `BOOTSTRAP <sha256> files=<n> fetched=<n> present=<n> replaced=<n>` |
| `cnh-ips-cleanup [--dry-run]` | remove every `*.part` under `/var/lib/hps-ips` and every incomplete pin under `srv/hps-resources/nixos/` (no `SHA256SUMS`, or a profile directory without `boot.json`), except the pin `nixos/latest` names; nothing else. One line per item removed | `CLEANUP freed=<bytes> pins=<n> parts=<n> free=<bytes> dry_run=<yes\|no>` |
| `cnh-disk-grow` | `resize2fs` (online) of the disk labelled `hps-cnh`, which must be the one mounted at `/var/lib/containers`; the last step of growing the disk (below) | `CNH-DISK-GROW <device> size_before=<bytes> size_after=<bytes>` |
| `cnh-ips-cluster-bootstrap <image> <options...>` | run `scripts/cluster-bootstrap.sh` once in the image (entrypoint replaced, the IPS mounts): the inner cluster's registry, keys and CA are made on the CNH | `CLUSTER-BOOTSTRAP done image=<image>` |
| `cnh-ips-run <image> <interface> [<address>/<prefix>]` | write `/var/lib/hps-ips/ips.env` and restart `hps-ips.service`; record the three values in `ips-run.args` | `IPS running image=<image> iface=<interface> address=<cidr>` |
| `cnh-ips-restart` | stop and start the IPS with the arguments `cnh-ips-run` recorded (no arguments; refused (3) when none are recorded or the record is not valid), then ask the new container which hps-system tree it sees and compare it with the disk's (below) | `IPS restarted image=<image> iface=<interface> address=<cidr> tree=<sha256>` |
| `cnh-ips-show` | read-only: the recorded run arguments (shape only), the tree on the disk and the manifest last applied | `IPS-STATE run=<recorded\|absent\|invalid> image=<ref\|-> iface=<name\|-> address=<cidr\|-> tree=<sha256\|-> applied=<sha256\|->` |
| `cnh-ips-stop` | stop `hps-ips.service`; rename `ips.env` to `ips.env.stopped` so it stays off after a reboot | `IPS stopped` |
| `cnh-ips-status` | read-only: would the IPS answer a booting node? `hps-ips.service` active, UDP 67 and 69 bound on the address of `ips.env`, and the HTTP boot path answering 200 with a body there. The outer IPS asks it before it starts a network-boot VM whose `boot_server` is this host (`docs/WORKLOADS.md` "Guests after a host restart"); exit 0 ready, 1 not ready | `IPS ready address=<ip>` or `IPS not ready: <what>` |
| `cnh-ips-operator-init <address>:7445 <label>` | in the running `hps-ips` container: set `operator_api_listen` to `<address>` (one of the CNH's own, the container shares its network), bring the operator API up on it (`ce_api_bring_up`, then `supervisorctl restart ctrl-exec-api`) and issue the first operator credential `<label>` (`hps-operator issue`), printed on stdout. Allowlisted `output=confidential`: run it synchronously; ctrl-exec never stores its output. A label that already holds a credential is refused; revoke it first (`hps-operator revoke <label>`) | `OPERATOR-INIT done label=<label> url=https://<address>:7445` |

Every podman call from a node script goes through `systemd-run --wait --pipe`,
as a transient unit of the system manager: podman then has root's full
capabilities instead of the executor profile's list (image layers carry device
nodes and file capabilities, and a container run needs more than the profile
grants).

## A cluster IPS on a CNH

`hps-ips.service` is static in the image and starts only when
`/var/lib/hps-ips/ips.env` exists (`ConditionPathExists`), after
`hps-cnh-mount`. A unit generated at run time would vanish with the RAM root
on the next boot; the settings on the disk do not. `Restart=always`. Its
launcher, `/etc/hps/hps-ips-launch`, reads `ips.env` (`IMAGE`, `IFACE`,
`ADDRESS`; parsed, never sourced, each value checked again) and:

1. brings the interface up and puts the IPS address on it (`ip addr replace`;
   `hps-net` leaves every non-boot link unmanaged, so networkd keeps off it);
2. inserts `-i <interface> -j nixos-fw-accept` at the top of the NixOS firewall
   chain `nixos-fw`: the IPS owns that network (DHCP, TFTP and its data ports,
   DNS, HTTP, syslog, chrony, ctrl-exec pairing). The boot NIC keeps the CNH's
   own firewall, so the IPS services are reachable on the provisioning
   interface only. They are also bound to the IPS's own address (the cluster's
   `network_dhcp_ip`), loopback or a unix socket; see `docs/BOOTSTRAP.md`, "What
   the container listens on". `ExecStopPost`
   removes the rule;
3. runs, in the foreground, the shape of the lab IPS (`lab/ips/compose.yml`)
   with host networking:

```
podman run --name hps-ips --replace --rm \
  --privileged --cgroupns=host --network=host --hostname=ips \
  --log-driver=journald --log-opt=tag=hps-ips --stop-timeout=30 \
  --volume /var/lib/hps-ips/srv:/srv \
  --volume /var/lib/hps-ips/hps-system:/srv/hps-system \
  --volume /sys/fs/cgroup:/sys/fs/cgroup:rw \
  <image>
```

The container's own output goes to the CNH journal and so, with the node's
log, to the IPS that provisions the CNH. The inner IPS's services log to its
own rsyslog under `srv/hps-log`, as on any IPS.

`cnh-ips-run` refuses the CNH's boot NIC (the interface carrying `hps.mac=`):
that network belongs to the IPS that provisions the CNH. A VLAN sub-interface
of the boot NIC is allowed. Without an address it keeps the interface's
current IPv4 address. The interface name is also the inner cluster's
`network_dhcp_iface` (`cnh-ips-cluster-bootstrap --dhcp-iface`).

### Layout of /var/lib/hps-ips

```
ips.env                      written by cnh-ips-run (ips.env.stopped after cnh-ips-stop)
ips-run.args                 the arguments cnh-ips-run was last started with (IMAGE=, IFACE=, ADDRESS=)
hps-system.tar.gz            from the manifest
hps-system/                  unpacked from it (.hps-cnh-tarball-sha256 marks which)
hps-system.prev/             the tree before the last unpack
srv/                         mounted at /srv in the container
  hps-config/ hps-log/ ctrl-exec/{conf,state}/
  hps-resources/{nixos,packages/ctrl-exec,nix-cache,distros,images}/
bootstrap/manifest-<sha256>.json, bootstrap/applied
```

## The bootstrap manifest

`bin/hps-cnh-publish` (an IPS tool, Perl, `HPS::CnhPublish`) runs on the IPS
that provisions the CNH and writes into `<resources>/packages/cnh/`, which
lighttpd already serves as `/packages/cnh/`:

| File | What |
| --- | --- |
| `hps-system-<sha16>.tar.gz` | the hps-system tree (default `/srv/hps-system`), reproducible: sorted, mtime 0, owner 0, `gzip -n`; `.git`, `tmp/` and `log/` left out |
| `manifest-<sha256>.json` | the manifest, named by its own sha256 |
| `latest` | the sha256 of the newest manifest |

```
hps-cnh-publish --pin PIN [--pin PIN ...] [--package packages/REL ...]
                [--image NAME ...] [--starter OS/VERSION ...]
                [--resources DIR] [--system DIR]
hps-cnh-publish --code-only [--with-ctrl-exec] [--package NAME:VERSION ...] [--image NAME ...]
                [--resources DIR] [--system DIR]
hps-cnh-publish --prune [--keep N] [--days D] [--dry-run] [--resources DIR]
```

Each pin is verified with `HPS::Pins` first (a pin that does not verify, or one
holding a symlink, is refused) and every regular file under `nixos/<pin>/` is
listed. `--package` defaults to `packages/ctrl-exec/ctrl-exec-latest.tar.gz`,
the tarball the IPS installs its dispatcher from. `--starter OS/VERSION` (repeatable)
adds the parent's synced starter and its package repository, for an inner IPS with no
upstream of its own: the files `hps-starter verify` checks, refused unless that verify is
clean on the parent (`docs/STARTER.md`, "A nested IPS with no upstream"). Last line:
`MANIFEST <sha256> <url path> files=<n>`.

Schema `hps-cnh-manifest/1` (canonical JSON):

```json
{
  "schema": "hps-cnh-manifest/1",
  "created_at": "2026-11-11T12:00:00Z",
  "source": {"hps_system_commit": "<40 hex or unknown>", "pins": ["<pin>"]},
  "files": [
    {"path": "hps-system.tar.gz", "url": "packages/cnh/hps-system-<sha16>.tar.gz",
     "sha256": "<64 hex>", "size": 1234},
    {"path": "srv/hps-resources/nixos/<pin>/node-cnh/bzImage",
     "url": "nixos/<pin>/node-cnh/bzImage", "sha256": "<64 hex>", "size": 1234},
    {"path": "srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz",
     "url": "packages/ctrl-exec/ctrl-exec-latest.tar.gz", "sha256": "<64 hex>", "size": 1234}
  ]
}
```

With `--starter nixos/26.05` the manifest also lists `srv/hps-resources/starter/nixos/26.05/<file>`
(url `starter/nixos/26.05/<file>`) and `srv/hps-resources/packages/nixos/26.05/<file>` for every
file of the two sets, each set's `manifest.json` last, and `source` gains
`"starters": ["nixos/26.05"]`. Without the option neither appears.

`path`
:   where the file goes under `/var/lib/hps-ips`: `hps-system.tar.gz` or a path
    under `srv/hps-resources/nixos/`, `srv/hps-resources/packages/`,
    `srv/hps-resources/images/` or `srv/hps-resources/starter/<os>/<version>/<file>`, no `.`,
    `..` or empty component. Nothing else (no `hps-config`, no keys).

`url`
:   its path under the IPS base URL; a plain relative path.

### Pruning old trees and manifests

Every publish adds a `hps-system-<sha16>.tar.gz` and a `manifest-<sha256>.json` to `packages/cnh/`, and
every carry-in does too. Every publish, full or code-only, ends with a prune of that one directory, so
nothing needs scheduling; `hps-cnh-publish --prune [--keep N] [--days D] [--dry-run]` runs it by hand, and
`--no-prune` skips the one after a publish. A publish prints one line before `MANIFEST`:
`prune: removed <n> manifests and <n> trees, <bytes> bytes freed (kept ...)` or `prune: nothing due (...)`.
`--dry-run` removes nothing and prints the same counts, and names each file it would remove. An event line
(`HPS-EVENT pri=info kind=log subject=cnh-publish state=done`, counts and bytes) is logged when something was
removed. A prune that fails (an unreadable `latest`, a file it cannot unlink) is logged at warning and printed
as `prune: not done: ...`; it never fails the publish.

Kept, always:

- the manifest `latest` names, and every tree it lists, however old (a `latest` that is not a regular file
  holding a manifest sha256 stops the prune: it would be a guess which manifest is in use);
- the newest N manifests by modification time (default 5, `--keep`), and every tree they list;
- every manifest and every tree younger than D days (default 7, `--days`: the period the run records are kept);
- every tree a kept manifest lists;
- a manifest that cannot be read as an `hps-cnh-manifest/1` document is left alone, with a note, and is
  never used to keep or to delete any other file (a tree only it lists is not kept by it);
- the image archives `hps-container-*.tar` and their `.sha256`, and `latest` itself: never pruned here;
- any other name, any symlink and any directory: counted as "not ours" and left alone.

Removed: a manifest that is none of the above, then a tree that is none of the above.

How it cannot touch anything else. A manifest lists pins, starter sets, images and packages elsewhere in
`hps-resources`; the prune only reads those entries as text. What it deletes is chosen by name inside one
directory: it opens `<resources>/packages/cnh` (refused if that is a symlink), lists the names directly
in it (no recursion), and unlinks only a name that is exactly `manifest-<64 hex>.json` or
`hps-system-<16 hex>.tar.gz` and that, when it is unlinked, is still a regular file by `lstat` (a symlink
is neither followed nor removed). No path from a manifest is ever passed to `unlink`.

What it cannot know. There is no record on the boot server of a container host fetching a manifest, so the
prune cannot tell that a fetch is in progress. The age rule is the guard: nothing younger than D days goes,
and a carry-in or a bootstrap fetches within minutes of its publish. A container host that starts to
fetch an old manifest (one older than D days that is neither newest nor latest) after it was pruned gets
a 404 for it and refuses; publishing again is the remedy.

`cnh-ips-bootstrap http://<ips> <sha256>` fetches
`<base>/packages/cnh/manifest-<sha256>.json`, checks it against the given hash
and checks every entry before the first download (a bad path, url, hash, size,
a duplicate or a missing `hps-system.tar.gz` refuses the whole manifest). Then
per file: present with the right hash, skipped; present with another hash,
replaced and the replacement logged with both hashes; fetched to `<path>.part`
(resumed with a range request), renamed only once its sha256 matches. A
mismatch removes the `.part`; a transfer error keeps it for the next run. Any
failure exits 1 after the rest were tried, and nothing is unpacked until every
file verifies. The tarball is unpacked when its hash differs from the one last
unpacked; the previous tree stays as `hps-system.prev` (a running IPS uses its
old tree until it is restarted). Last, the `srv/` skeleton of
`lab/ips/setup.sh` is created.

## Bringing up a cluster IPS on a CNH

With `$CNH` the CNH's MAC or host name on the outer IPS, `$IPS` the outer IPS
address, `$PIN` a pin built with `node-cnh`:

1. On the outer IPS: the IPS image archive in `hps-resources/packages/cnh/`
   (`podman save` / `docker save` of the hps-container image) and its sha256;
   `hps-cnh-publish --pin $PIN` prints the manifest sha256.
2. The CNH boots from the outer IPS, is held, and is assigned:
   `hps-onboard assign $CNH --type CNH --profile CONTAINER_HOST --os x86_64:nixos:26.05 --pin $PIN`.
   It reboots into `node-cnh` and pairs.
3. `cnh-disk-prepare /dev/disk/by-id/<id>` (or `/dev/vd<x>`).
4. `cnh-ips-bootstrap http://$IPS <manifest sha256>`.
5. `cnh-image-load http://$IPS/packages/cnh/<archive> <sha256>`.
6. `cnh-ips-cluster-bootstrap <image> --name <cluster> --dhcp-iface <interface> --network <cidr> --ips-ip <address> --dhcp-range <a>-<b> --dns-domain <domain> [--network-add ...]`.
7. `cnh-ips-run <image> <interface> <address>/<prefix>`.
8. `cnh-ips-operator-init <address>:7445 <operator>` (synchronously): the
   operator's credential file is the run's output; save it mode 0600 for
   `hps-op --cred` (`docs/OPERATOR.md`). Every later step goes through that
   cluster's own operator API.
9. `hps-op --cred <file> hps-pins latest <pin>`: the inner IPS has no builder,
   so no pin is latest until the operator names one of the pins the manifest
   delivered. Until then no host can be audited or booted. Then restart the
   IPS (`cnh-ips-stop`, `cnh-ips-run`) so it serves that pin's iPXE binaries.

From then on the inner IPS is its own cluster's; the outer HPS keeps only its
CNH node (power, the node scripts above).

## Carrying new code to an inner boot server

This is the code-only form of the carry-in, for a CNH that the outer boot server (the IPS that
provisions it) can reach: the outer IPS carries its current hps-system tree into the inner boot
server on the CNH, restarts that inner boot server on it and says what it checked. It is one verb
on the outer IPS, open through the ips-admin gate:

```
hps-node carry-in <cnh-host> [--dry-run] [--no-restart] [--no-ctrl-exec] [--wait SECONDS]
                  [--image REF --iface NAME [--address A.B.C.D/N]]
```

(The verb is a verb of `hps-node` because that tool already reaches a host's node scripts through
the dispatcher, reads their result lines and refuses with the same exit codes; `hps-cnh-publish`
only writes files and `hps-workload` is about guests.) The export to media and the import on an
isolated host (the verb pair of plan step 18, with the container image and the bootstrap OS image in
the manifest) is NOT built here. This verb moves nothing but the hps-system tree and the ctrl-exec release (below), and only to a CNH
the outer IPS can call.

### What a code-only manifest holds

`hps-cnh-publish --code-only` writes the tarball (`hps-system-<sha16>.tar.gz`, as for any publish)
and `manifest-<sha256>.json` whose `files` list holds exactly one entry, `hps-system.tar.gz`, and
whose `source` is `{"hps_system_commit": "<40 hex or unknown>", "pins": [], "code_only": true}`.
No pin, package, image or starter is named or needed (a publish with `--pin` still requires one).
With `--with-ctrl-exec` (which `hps-node carry-in` always passes unless it is given `--no-ctrl-exec`)
the list holds a second entry, `srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz`, and
`source` gains `"ctrl_exec_version": "X.Y.Z"`; the tool prints `CTRL-EXEC <version> <url> sha256=<hex>
bytes=<n>` before `MANIFEST`, which stays the last line, with `files=2`. Nothing else is added.

How a full publish ships the ctrl-exec tarball, and what the code-only form does the same way: a
manifest lists files, and on the outer IPS `ctrl-exec-latest.tar.gz` is a symlink to the versioned
file. `package_entry` (the same function a full publish uses for its default `--package`) hashes the
file the link names and lists it under the link's own name: `path` is
`srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz`, `url` is
`packages/ctrl-exec/ctrl-exec-latest.tar.gz`. On the CNH it is therefore a regular file with the
release's content under the `latest` name, which is the name bring-up reads
(`CTRL_EXEC_DISPATCHER_TARBALL`); no link is created on the far side and none is needed. A link to
anything but a plain file beside it is refused, as for a full publish. The version is read from the
tarball as `_ce_tarball_version` reads it (top directory `ctrl-exec-X.Y.Z/`, confirmed by the
tarball's `VERSION` file) and never guessed from a file name; a tarball whose version cannot be read
is refused (3), because bring-up would not upgrade from it either, and a missing one is not found (4).
The api-plugins `.deb` is a default package of a full publish but is not carried here: bring-up
installs it only when `ctrl-exec-cli` is absent (`ce_api_bring_up`), so a copy would change nothing
on an inner boot server that already has the client.
The schema is `hps-cnh-manifest/1`, so `cnh-ips-bootstrap` takes it as it is, with no change. The
`latest` file is not moved: it names the newest full manifest.

How bootstrap treats the files a manifest does not list: it leaves them. It never removes, renames
or rewrites a file that is not an entry of the manifest it was given (the only deletions in the
script are its own `.part` files, `hps-system.new`, and the old `hps-system.prev` when it makes a
new one), so a code-only bootstrap keeps the pins, packages, images, starter sets, registry and keys
on the CNH's disk exactly as they were. The one tree it replaces is `hps-system/` (the old one stays
as `hps-system.prev`); with the ctrl-exec entry the one other file it replaces is that one tarball
(logged with both hashes, as any replacement), and a tarball the CNH already holds with the same
sha256 is not fetched (the `present=` count of the `BOOTSTRAP` line shows it). The api-plugins
`.deb`, every pin and every other file stay byte for byte. `bootstrap/applied` then names the code-only manifest; a later full bootstrap
finds every file of its manifest present except the tree. `scripts/tests/test_p3_349_cnh_code_only.bats`
checks this byte for byte.

### The run arguments are remembered

`cnh-ips-run` writes `/var/lib/hps-ips/ips-run.args` (a plain `IMAGE=`, `IFACE=`, `ADDRESS=` file,
beside `ips.env`) once its checks have passed, and `cnh-ips-stop` leaves it. The address is the
resolved one when none was given. `cnh-ips-restart`, and `cnh-ips-show` for its report, read the file
as data and never source it: each line is a comment, blank or one of the three keys once; a repeated
key, a missing key or any other line refuses the run, each value must pass the rule `cnh-ips-run`
applies to the same argument (a plain image reference; an interface name; an IPv4 address/prefix),
and `cnh-ips-restart` repeats the rest of `cnh-ips-run`'s checks (the interface exists and is not the
boot NIC, the address is not the node's own IPS, the disk is mounted and bootstrapped, the image is
loaded). `ips.env` holds the same three values, but `cnh-ips-stop` renames it, and it is the
launcher's file; the record is the restart's.

A CNH whose inner boot server was started before this change has no record. `hps-node carry-in`
then needs `--image`, `--iface` and (for the address) `--address` once; it runs `cnh-ips-run` with
them, which restarts the unit and records them, and the next carry-in needs no options. With none
given the verb refuses before it publishes anything.

### What the verb does, in order

1. The host is in the registry with TYPE `CNH`, the cluster has `network_dhcp_ip`, and the CNH's
   agent answers a ping (not paired, not running: refused (3), nothing changed).
2. `cnh-ips-show`: the disk is mounted (else refused, passed on); the recorded arguments and the
   tree on the disk. No record and no options: refused (3) here.
3. `--dry-run` stops here: the tarball is built in a scratch directory that is removed, and the verb
   prints the file count (1, or 2 with ctrl-exec), the tarball's hash and size, the ctrl-exec
   version, hash and size it would carry (`would carry ctrl-exec: ...`; the bytes for it are "at most
   its size", because the verb cannot read the CNH's copy), the commit, and the bytes to fetch (0 when
   the CNH's tree already is this tarball, the tarball's size when it differs, "cannot tell" when the
   CNH cannot report its tree). The free space is never known to the verb: `cnh-ips-bootstrap` checks
   it itself and refuses (3) before it fetches. Nothing is published, fetched or restarted, and no
   event line is written. Last line `CARRY-IN dry-run <cnh> files=<n> tarball=<sha256> bytes=<n> [ctrl_exec=<X.Y.Z>] restart=yes|no`
   (`bytes` is the most that would be fetched).
4. Publish (`hps-cnh-publish --code-only --with-ctrl-exec`; the event `started`, below). With no
   ctrl-exec tarball on this IPS, or one whose version cannot be read, the verb refuses here (4 or 3)
   before anything changed on the CNH; `--no-ctrl-exec` carries the tree alone.
5. `cnh-ips-bootstrap http://<this IPS> <manifest sha256>` on the CNH. A refusal of the CNH (3: the
   disk lacks room, bad manifest) is passed on with its words; nothing was fetched and the old
   container keeps running the old code. A failed fetch (1) leaves the partial transfers; the old
   container keeps running the old code; a retry resumes.
6. Unless `--no-restart`: `cnh-ips-restart`, or `cnh-ips-run` with the options given.
7. `cnh-ips-status` every 5 seconds until `IPS ready` or `--wait` seconds (default 300, 0 to 1800).
8. With ctrl-exec carried: `cnh-ips-show` again, now that the inner boot server answers, for the
   dispatcher version the running container reports (below).

Time bounds: each node call is bounded by the dispatcher's run limit (`CE_RUN_TIMEOUT`, 900 s); the
restart waits at most 30 s (`HPS_IPS_WAIT`) for the unit and again for the container; the wait for the
answer is `--wait`. An `hps-op` call needs a `--timeout` above all of these.

The last line is `CARRY-IN ok <cnh> manifest=<sha256> files=<n> fetched=<n> restarted=yes|no`, or
`CARRY-IN failed|refused <cnh> step=<step> <what happened, the state of the CNH and what a retry does>`
(exit 1 failed, 3 refused, 2 usage, 4 host not found). A failure after the fetch and before the
restart leaves the new tree on the CNH's disk and the old container running on the old code (the
restart refused) or stopped (the restart failed after the stop); the line says which, and a retry
finds every file present, fetches nothing and tries the restart again.

### What the confirmation proves

Three separate results, in the `CARRY-IN check` line before the last one, and nothing more:

`files=verified(bootstrap, sha256)`
:   `cnh-ips-bootstrap` printed its `BOOTSTRAP` line for this manifest: every file of the manifest
    matched its sha256 and the tree was unpacked on the CNH's disk. It does not say a container uses
    it. With `--no-restart` this is all the verb claims, and it says the running container still uses
    the old code.

`container_tree=match`
:   `cnh-ips-restart` started the container and then asked it, through `podman exec`, for
    `/srv/hps-system/.hps-cnh-tarball-sha256` (written by bootstrap when it unpacked: the sha256 of the
    tarball), and the answer equals the file on the disk and the tarball hash of the manifest. That is
    the proof that the running container sees the carried tree (the container's `/srv/hps-system` is a
    bind mount of the disk's `hps-system/`, which is why a restart is needed). Through `cnh-ips-run` (a
    CNH with no record yet) the container is not asked: `container_tree=unchecked`. It proves the files,
    not that every service inside works.

`status=ready`
:   `cnh-ips-status`: `hps-ips.service` is active, UDP 67 and 69 are bound on the inner address and the
    HTTP boot path answers 200 with a body. `status=unchecked` when the image has no `cnh-ips-status`.

### Carrying ctrl-exec

The default is to carry it. The inner boot server runs the same bring-up as any boot server
(`ce_dispatcher_bring_up`, before supervisord starts the programs), which installs a served
`ctrl-exec-latest.tar.gz` that is newer than what it holds and never downgrades
(`docs/OPERATOR.md` "Upgrading ctrl-exec"). Without the tarball on the CNH's disk a carried tree keeps
the old ctrl-exec; with it, the restart the carry-in already does is the upgrade, with no second
restart. The reason against a default would be a ctrl-exec release this IPS serves that the inner one
should not take; `--no-ctrl-exec` is for that, and with no tarball served the verb refuses, so
there is no case where a missing release is silently skipped.

Lines about it, before the `CARRY-IN check` line:

`CARRY-IN ctrl-exec <cnh>: carried=<X.Y.Z> file=... sha256=<64 hex> bytes=<n>`
:   After the publish: the version carried, read from the tarball.

`CARRY-IN ctrl-exec <cnh>: carried=<X.Y.Z> before=<X.Y.Z|unchecked> after=<X.Y.Z|unchecked|unreadable> upgraded=yes|no|unknown`
:   After the restart and the answer. `before` is what the old container reported to the first
    `cnh-ips-show`, `after` what the container reports to a second one (`podman exec hps-ips
    ctrl-exec-dispatcher --version`, the path `cnh-ips-restart` uses for the tree hash; the reply
    must be exactly `ctrl-exec-dispatcher X.Y.Z` or it reads as `-`, and no text of it is passed
    on). `upgraded=yes` is said only when both were read and `after` is newer than `before`; `no`
    when they are equal (including a container already at or above the carried release);
    otherwise `unknown`. The check line carries `ctrl_exec=<version running>`, `unchecked` (the CNH's
    `cnh-ips-show` predates the question, or the CNH has no `cnh-ips-show`: the agent's reply there
    is `script not permitted: not in scripts.conf`), `unreadable` (the container did not give a
    version), `pending(--no-restart)` or `not-carried`. Only a version read after the restart is
    ever reported as running.

If the container answers and reports a version older than the one carried, the verb fails
(`step=ctrl-exec`, exit 1): the new tree is in place and running, but bring-up did not upgrade
ctrl-exec; its log lines `ctrl-exec dispatcher upgrade` and `install ... failed` say why, and a retry
fetches nothing and restarts again.

What the version proves: that the dispatcher the running container has, after the restart and after
`cnh-ips-status` answered, reports that version. It does not prove the API or the agent in the
container run it (bring-up installs the dispatcher and the API together, but the ask reads the
dispatcher), nor that a `unchecked` or `unreadable` container did or did not upgrade. The upgrade
is bring-up's, in the container, and is not seen by the verb; the verb only asks afterwards.

### Events

Two lines in the house form (`docs/LOGGING.md`), in `events.log`: `HPS-EVENT pri=info kind=node
subject=<cnh> state=started hps-node carry-in <cnh>: by <who>: manifest=<16 hex> tarball=<16 hex> files=<n> [ctrl_exec=<X.Y.Z>]`,
then `state=done ... restarted=yes|no [ctrl_exec=<state>]`; `<who>` is the caller's name when ctrl-exec
0.14.9 or later gave one (`ENVEXEC_CALLER_NAME`, for the record only, never authorisation), else
`SUDO_USER`, `USER`, `operator`; a failure is `HPS-ALERT pri=warning ... state=failed`, a
refusal `HPS-EVENT pri=notice ... state=refused`. The hashes are cut to 16 hex digits there: a run of
64 hex digits makes `hps-log` withhold the line as a possible key. The `CARRY-IN` lines on stdout
carry all 64.

### Carrying a package set

A package set is a directory `<resources>/packages/<name>/<version>/` of `.deb` files with a `manifest.json`
(schema `hps-pkgset/1`: `files` maps each name to its `size` and `sha256`, the shape the starter package
repositories use, so `HPS::Starter`'s `check_files` verifies it). `hps-cnh-publish --index NAME:VERSION` (or `packages/NAME/VERSION`)
writes the manifest for a plain directory: it renames an encoded epoch (`%3a`, as `apt-get --download-only` names it;
apt cannot install a local file named so) and a tilde (`3.83-2~deb13u1`; apt reads the version from inside the package) to `_`, prints each
rename, then records names, sizes and hashes and nothing else. Two files that would get one name refuse the whole index, and any other character
outside `a-z A-Z 0-9 _ . + -` is refused with the reason: `cnh-ips-bootstrap` takes only those in a path, and the
container hosts that receive a set run an older image whose copy of it cannot change (a test,
`test_p3_403_cnh_package_set_bootstrap.bats`, runs the script in the repository unchanged against a set).

`hps-cnh-publish --code-only --package NAME:VERSION` (repeatable) lists the tarball, the ctrl-exec tarball
when asked, and the set's files, each verified against its `manifest.json` first, then `manifest.json` last, as for a
starter set. `hps-node carry-in <cnh> --package NAME:VERSION` passes it through: `--dry-run` lists each set's
files and bytes (`would carry package set ...`) and the `CARRY-IN dry-run` line ends with `package_sets=<n> package_files=<n>
package_bytes=<n>`; a real run prints a `CARRY-IN package` line per set and ends `CARRY-IN ok ... package_sets=<n> package_files=<n>`.
The files land under `srv/hps-resources/packages/NAME/VERSION/` on the CNH and nothing else is done with them. The prune
(`--prune`, and the one at the end of a publish) removes only manifests and trees in `packages/cnh/`: a package set is never
a candidate, whatever manifests are kept or removed.

`hps-cnh-publish --code-only --image NAME` (repeatable, beside `--package`) adds one guest image of the catalogue (what `hps-workload images`
lists) to a code-only manifest: `srv/hps-resources/images/NAME.qcow2` and `srv/hps-resources/images/NAME.sha256`, the url the path under the
resources, and an `IMAGE NAME files=2 bytes=<n>` line before `MANIFEST`. NAME is held to the rule of the workload catalogue,
`^[a-z0-9][a-z0-9._-]{0,63}$` with no `..`; a usage error (2) otherwise, or when a name is given twice. Both files must be in `<resources>/images/`
(not found, 4, when one is missing), neither may be a symlink (3), and the real sha256 of the `.qcow2` must equal the first word of
`NAME.sha256` (3, naming the file). A code-only publish of the same files, images included, reuses the newest code-only manifest as before.
`--image` without `--code-only` is the full publish's option as it was and needs `--pin`. `hps-bootstrap ips-carry` takes the two files
(see `docs/BOOTSTRAP.md`, "New code and package sets for a boot server on a layer host"): both must be listed, each is verified against the manifest,
a fetched `NAME.sha256` must record the sha256 the manifest gives for the `.qcow2`, and an image carried with the code the host already runs does not restart the boot server.

The layer image and the boot server container archive of an inner boot server travel the same way, as the sets `bsl-image:<VERSION>` and `ips-image:<ID>`:
`hps-bootstrap image-export` makes them on the boot server that holds the image and the archive, and `hps-bootstrap image-import` puts them in place on the inner boot server.
The sequence is in `docs/BOOTSTRAP.md`, "A boot server that receives everything by carry-in".

A package set is named `NAME:VERSION` (for example `debian-bsl:13.7`) wherever an option takes one: the operator API's argument filter
allows a `/` in an argument only in an IPv4 CIDR (and in `hps-node carry-in --image`), so `lab-op hps-node carry-in cnh-001 --package
debian-bsl:13.7 --dry-run` is the form to use through it, and `--package packages/debian-bsl/13.7` is refused there. The path form works
when the tool is run directly. Both are held to the same pattern: NAME is `a-z`, digits and `-`, VERSION is `0-9 A-Z a-z . _ + -`; anything
else, a `:` that is not `NAME:VERSION`, or the name `cnh`, is a usage error (exit 2). `test_p3_406` sends the arguments of every option batch 3b
added through the real filter.

The boot server of a layer host (TYPE BSL), which has no outer boot server and so no `carry-in`, receives new code and package sets by the same manifest and the same checks:
`hps-node carry-publish` publishes them without naming a container host, and `hps-bootstrap ips-carry HOST --from http://<boot server> --manifest <sha256>` brings them to the active boot server's own host. See
`docs/BOOTSTRAP.md`, "New code and package sets for a boot server on a layer host".

### An existing CNH

`cnh-ips-restart` and `cnh-ips-show` are node scripts of the `node-cnh` image: the CNH's allowlist is
written into the image (`nix/modules/profiles/container-host.nix`), and the root is RAM. A CNH built
before this change does not have them (so it also cannot report its ctrl-exec version: the carry-in then
reports `ctrl_exec=unchecked`, and the ctrl-exec release is still carried and installed by bring-up),
and neither a code-only publish nor a bundle refresh brings
them (the bundle belongs to starter nodes; a CNH is a pinned node). It needs a `node-cnh` image built
from this tree, a pin of it (`hps-pins`) named in the CNH's registry entry
(`hps-onboard ... --pin <pin>`) and a reboot into it; the inner boot server comes back after the reboot
from `ips.env`, and the first `cnh-ips-run` after it records the arguments. Until then the verb still
works on such a CNH with `--image`, `--iface` and `--address`: it finds no `cnh-ips-show` (it says so),
carries the tree with the existing `cnh-ips-bootstrap` and restarts the unit with the existing
`cnh-ips-run`, with `container_tree=unchecked`, and with `--dry-run` it cannot read the CNH's tree.

## When the state disk fills

One disk holds podman's storage and the whole IPS state, the pins the inner
IPS serves included. A bootstrap of a new pin that does not fit stops with
`curl: (23) Failure writing output` and leaves `.part` files and a pin without
its `SHA256SUMS` (lab 2026-11-12, cnh-001 on a 20G disk). With the disk full the
inner IPS's own tools cannot run either (`mkdir: cannot create directory
'/tmp/ips-admin.<pid>': No space left on device`), so `hps-pins prune` through
its operator API is impossible. `cnh-ips-bootstrap` now checks the space before
it fetches anything; a disk that is already full is recovered from outside:

1. `cnh-ips-cleanup --dry-run`, then `cnh-ips-cleanup` (from the outer IPS, on
   the CNH): the partial transfers and the incomplete pins go. Complete pins,
   the latest pin, the hps-system tree, the registry and podman's storage are
   left alone. The last line gives the bytes freed and the space free.
2. Through the cluster's operator API: `hps-op --cred <file> hps-pins prune`
   (for instance `--keep-previous 0`) removes the old complete pins the inner
   IPS no longer needs.
3. If the next pin still does not fit, grow the disk (it is a zvol of a VM on
   a compute host), in three steps, without stopping the CNH:
   - on the outer IPS: `hps-storage <compute host> zvol-grow <pool>/enc/vm/<zvol> <new size>`
     (`storage-zvol-grow`: only grows, never shrinks);
   - `vm-disk-resize <vm> <target or /dev/zvol path>` on the compute host
     (`virsh blockresize` to the zvol's new size, so the running guest sees
     it). The two together are `hps-workload grow-disk <workload> <vm> <disk> <new size>`
     for a disk of a workload (`docs/WORKLOADS.md`);
   - `cnh-disk-grow` on the CNH: `resize2fs` grows the mounted ext4 to fill
     the disk.
4. `cnh-ips-bootstrap` again. Its refusal names the bytes it needs (the files
   still to fetch plus the margin) and the bytes free.

## Hazards

- Host networking: the IPS container and the CNH share ports. The CNH has the
  ctrl-exec agent (7443); the IPS has the dispatcher
  pairing port (7444, on the IPS's address only) and the API (7445, on
  `operator_api_listen` when that is set).
- The firewall step expects the iptables backend of the NixOS firewall (the
  `nixos-fw` chain). With `networking.nftables` on, it finds no chain, logs it
  and adds no rule, and the IPS services stay closed on the provisioning
  interface.
