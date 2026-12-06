---
title: "HPS Changelog"
subtitle: "High-level change history, keyed by commit reference"
brand: plain
---

# Changelog

High-level history of HPS, extracted from the git log. The repository carries
no version tags, so entries are keyed against commit references (short SHA) and
grouped into thematic spans rather than version headings. Full detail always
lives in the git log; follow a commit ref into the log for the specifics. New
capabilities and removals are called out explicitly.

## 2026-12-06

- **Added** `hps-bmc storage <host> [--json]`: a read-only look, through the `hpe-ilo` driver, at the array controllers of an iLO (model, firmware, mode, cache and backup power), their logical drives (number, RAID level, size, status, members) and their physical drives (location, interface, model, size, health, and whether each is a member, a spare, unassigned or failed). GET only, open to the operator API beside `sensors`, audited; other drivers answer that it is not supported. No serial number, WWID, SMART attribute, wear, temperature, drive firmware or encryption capability is read (`docs/BMC.md` "Storage").
- **Added** `hps-bootstrap sync` fills the held package set of the bootstrap image from the Debian archive (step 13): through the cluster's proxy only (`egress_proxy`; none refuses), the suites `<release>`, `<release>-updates` and `<release>-security` of `main`, the signed `InRelease` verified with `gpgv` against the archive keyring, each `Packages.xz` against that Release and each `.deb` against its index, the newest version of the closure of an empty system (the same `closure` function the build uses). `ctrl-exec-agent`, `ctrl-exec-common` and the optional extras (`bootstrap_extra_packages`, for example `ssacli`) come from sets the boot server holds, with their checksums, never from the network. The set is written to `bootstrap/sets/<stamp>/` (with `SHA256SUMS` and `SYNC.json`) and `bootstrap/debs` is switched to it by one rename; a failed verification, a changed index or a missing package leaves the held set as it was; files a published image's manifest names are kept. `--dry-run` prints what would be fetched and its size. New cluster keys `bootstrap_debian_mirror`, `bootstrap_debian_security_mirror`, `bootstrap_debian_release`, `bootstrap_extra_packages`. `docs/BOOTSTRAP.md`; `t/521-bootstrap-sync.t` (a fake signed archive served from files).
- **Added** the bootstrap image of a disk host builds from a held set of Debian 13 packages with no network (step 13, S13-1): `bin/hps-bootstrap build` verifies every held `.deb` against its checksums, works out the closure of `bootstrap-image/packages` from the files' control data and names every package the held set lacks (exit 3), refuses an sshd or ZFS package, runs `debootstrap --variant=minbase` from a `file://` view of the held files, puts in the bootstrap scripts, `hps-state`, the node scripts the cluster VM is defined with, the units (enabled by their own `WantedBy`), the masks of apt's timers and the agent's allowlist and `bootstrap` profile, and writes `squashfs` with fixed times. The version is 12 hex digits of the sha256 of the inputs, so the same inputs give the same version and a changed package or file another; `--rebuild-check` compares the bytes of a rebuild with the published version. It publishes `bootstrap/<version>/` (`vmlinuz`, `initrd`, `rootfs.squashfs`, `packages.list`, `manifest.json`, `SHA256SUMS`) by one rename; `--dry-run` writes nothing and needs neither debootstrap nor root. `docs/BOOTSTRAP.md`; `t/520-bootstrap-image.t` (148, shims for debootstrap and mksquashfs).
- **Added** `bootstrap/scripts/boot-disk-layout`, the layout of the boot disk of a disk host, for one boot disk and for the mirrored pair: GPT with a BIOS boot area, an EFI system partition, `hps-boot`, `hps-persist` and `hps-state`; a pair is RAID1 for the last two with a complete boot path (ESP, boot filesystem, GRUB) on each disk, so either disk alone starts the host. It takes the disks by stable id, refuses a disk that is not named, is also a data disk, is mounted, is too small, holds a pool label (always) or any table or signature it did not write (unless `--first-deployment`), and `--dry-run` prints every command and changes nothing. `scripts/tests/test_bsl1_02_boot_disk_layout.bats` (26).
- **Added** `bootstrap/scripts/timesync-config` and `hps-timesync.service`: timesyncd is pointed at the boot server with an empty `FallbackNTP=`, so the bootstrap layer asks no public time server.

## 2026-12-05

- **Fixed** `router-image/inside-build.sh` built as root in the work directory bound from the host, so every build left a root-owned tree there (247 MB after the last) that the user could not remove. It builds in the container's own temporary space and copies out only the outputs (`new.p2`, logs, audit files), each owned by the caller's uid and gid (`HOST_UID`, `HOST_GID`, passed in by `build-router.sh`, numeric, validated); a failed build still leaves its logs; nothing on the host is removed (`docs/ROUTER-IMAGE.md`).
- **Fixed** `create --resume` of a create cut during the image write, or after it and before it was recorded (the session died with a mirrored disk): it was refused with `has data in its first sector` and only destroy and create again went on. The resume now writes the image again with `vm-image-write --resume-own`, when the record says the write was being attempted and the root volume was made by this create, and only for a disk that script's own earlier write marked (`/run/hps/image-write/<vm>`); a disk that held data before the create is refused as before (IPS-50 lab fault; `t/533-create-resume-cut-points.t`).

## 2026-12-04

- **Fixed** `status --json` `resources.balloon_state` was absent once the balloon had settled: it always has a value now, `settled`, `settling` or `partial` (IPS-50, lab proof; `docs/WORKLOADS.md` says what each is).
- **Fixed** a tenant's define that its allocation cannot hold, with the host-room text first (`no room for the machine now`): the allocation is held to first and the refusal states the tenant's own figures (limit, in use, requested) for memory, vCPUs and disk, and nothing of a host (IPS-50, lab proof); a define the allocation holds and no host can take keeps the host-room text.
- **Fixed** the operator API's `hps-workload define` (stdin `/dev/null`) answered `no definition: the JSON definition is the input` and the usage text named it as the way in: both now name `hps-workload-define`, the tool that takes the definition as its input (IPS-50, lab proof); `docs/OPERATOR.md` says so on the `hps-workload` row.
- **Removed** the `setmem` that `vm-start` made after the start of a guest defined below its maximum (IPS-50, lab proof): it changed nothing (the balloon began to fall 25 s after the start, when the guest's driver loaded, and reached the figure at 70 s with the call and 75 s without it) and left no line in the host's log; the target is set when libvirt starts the guest, and the docs say what the minute is.
- **Fixed** the memory budget of `vm-start` counted "Max memory" of every running guest and of the guest to start, so a ballooned machine the allocation allowed could be refused (IPS-50, the owner's ruling): it now counts each running guest at the memory it has now (`virsh dominfo` Used memory) and the guest to start at its start figure, and the refusal says what is counted and that a guest just started still holds its maximum until its balloon driver loads. `host-resources` uses the same helper text. The ceiling `host_memory_max_ratio` stays the only check on maximums; a table of cases (`t/data/start-budget-cases.json`) is decided the same way by the node (bats) and the boot server (t/531).
- **Documented** what the lab showed of live CPUs (IPS-50): a Debian 13 cloud image does not bring a hot-added processor online by itself (`present=0-2`, `online=0`); the guest writes 1 to `/sys/devices/system/cpu/cpuN/online` or carries a udev rule the tenant seeds (HPS puts nothing in a guest); `VM-RES-NOTE` and `status` say "of which the guest has online: not known to HPS"; the timings seen (raise 11 s, lower 30 s, vCPUs 7 s, warm migrate pause 30 s).
- **Changed** a definition with `memory_mib` above its own `memory_max_mib` (or `vcpus` above `vcpus_max`) is refused naming both figures and which to raise, for the operator and the tenant, instead of the range text (IPS-50, lab proof).
- **Changed** `hps-cluster-config get KEY` of a key that is not set but has a default prints the default and that it is the default, `host_memory_max_ratio is not set (default 2.0)`, exit 0, for every key the catalogue gives a default (a key with none is still "not set", exit 4) (IPS-50, lab proof).
- **Changed** the `GUESTS` line of `hps-node resources` (`host-resources`) says which figure is which (IPS-50): `memory_mib` is the memory the running guests have now (`Used memory`; it was the maximum), and the new `memory_max_mib` the sum of the maximums, so a ballooned guest is no longer counted at its maximum beside `COMMITTED`. The key `memory_mib` keeps its place in the line, so a parser that reads it now reads the figure now.
- **Changed** one count of what a machine holds (IPS-50, the owner's ruling): while a `NEXT START` edit of memory or vCPUs is stored, `hps-workload capacity`, `hps-tenant-admin show`, the allocation check, placement, a host's room and the destination of `move`/`migrate`/`drain` all count the figure the machine has now (`HPS::Capacity::as_running`), the same figure `hps-node resources` `COMMITTED` counts; the edit is checked against the allocation for its stored figure when it is stored.
- **Fixed** `status` of a machine whose balloon has not settled since the start: a balloon above the figure the machine was defined or last changed to is said as `balloon at 3347 MiB (settling to 1024 MiB since start)` (`balloon_state` in `--json`), is never a `waits for next start` line and no longer says the guest has been asked to give memory back; `vm-start` asks once for the starting figure after the start (IPS-50, lab proof).
- **Added** the router image builder expresses a router that is not simply under a cluster resolver on a static outside leg, by stated parameters (each validated, each refusal naming the entry): `WAN_PROTO` (`static` or `dhcp`) is separate from the DNS upstream, `DNS_UPSTREAM=gateway` joins `dhcp` (the outside gateway answers; a static leg only, while `dhcp` needs a `dhcp` leg, and `DNS_UPSTREAM=dhcp` alone still takes a lease), `DNS_ALLOW_FROM` admits further sources for DNS on the outside zone (one rule each, named from the value, never everyone), `DHCP_RESERVE` keeps addresses by MAC or host name (a reservation, not a name record: `HOSTS` and `EXTRA_NAMES` stay refused), `PLUGIN_REQUIRE_SCRIPTS` names allowlist entries the image must hold, checked by the new `router-image/check-allowlist.sh` after the plugin's own installer (plugin 0.3.25 allowlists `openwrt-dns-alias-change`). A parameter the generator does not read is refused instead of ignored. `docs/ROUTER-IMAGE.md`; `t/515-router-image-params.t` (85), `scripts/tests/test_dnsup_05_allowlist.bats` (9).
- **Tested** `migrate`/`drain` define the destination with the live-changed figures and the maximums, and `rename`, `grow-disk` and snapshots keep them (IPS-50).
- **Added** `status` shows what a machine has and can have (IPS-50): `memory 1024 MiB of 4096 MiB, balloon at 1024 MiB, vcpus 1 of 4` (and `resources` in `--json`), for the operator and the tenant, read from the new `RES` line of `vm-status`; a lower the guest answered in part shows the balloon above the figure asked, and an edit part way is said. A live-changed figure is not drift.
- **Added** the live change of memory and CPUs (IPS-50): `define --replace` of a running machine that changes `memory_mib` or `vcpus` within the maximums it was defined with is `LIVE`, applied by the new node script `vm-resources-set` (`virsh setmem --live`, the balloon, read back from `dommemstat`; `virsh setvcpus --live`, read back from `vcpucount`), for the operator and the tenant (the node lines in both answers, no host in the tenant's). A lower is a request the guest answers in part; a CPU decrease and anything beyond the maximum stay `NEXT START`, naming the maximum. The allocation and the host's room are checked for the difference first; a failure leaves `resources_pending`, finished by the same edit.
- **Added** the counting of memory maximums (IPS-50, the owner's ruling of 4 December 2026): the tenant's allocation and a host's room count the figure a machine has now, never its maximum, so the sum of maximums on a host may exceed its memory. The cluster key `host_memory_max_ratio` (default `2.0`, a default the owner may change; `0` no ceiling) bounds that sum at define, move, drain and tenant placement, with the figures in the refusal. Processors have no ceiling beyond today's ratio in the capacity report.
- **Added** the optional maximums of a machine, `memory_max_mib` and `vcpus_max` (IPS-50), for the operator and the tenant: `vm-define --memory-max` and `--vcpus-max` write `<memory>` as the maximum with `<currentMemory>` as the start figure and `<vcpu current=...>`, the memory balloon device every guest already has. Absent means the start figure, and a definition without them is defined as before. Refused for a storage host and for a machine with a disk held in memory. Adding one to a machine that exists is NEXT START. Nothing counts the maximums yet and nothing changes memory or CPUs live yet (next commits of the branch).
- **Changed** the dry run of an edit of `memory_mib` or `vcpus` of a running machine says why it waits for the next start: the guest is defined with a maximum equal to what it has, so libvirt has no headroom for a live change. No live change is built; what `vm-define` would need for one is in `docs/WORKLOADS.md` (owner's decision).
- **Changed** `status` shows drift by field: where the stored definition and the machine differ, one line `waits for next start: <field> <running> -> <defined>` (memory, vcpus, the limits, each card's segment, each disk and its size), for the operator and, with no host, the tenant, and in `--json`. The running memory, vcpus and cards are the node's (`vm-status`); what the node does not report is the record's and says so. It said `waits for next start: memory` before.
- **Fixed** `status` of a stopped machine exited 1 (`node shut off (a node call failed)`, mirrors `unknown`): a stopped machine's mirrors are stopped on its host, so `mirror-status` answers exit 3 `is not a mirror on this node`, which was counted as a failed call. It is now shown as `mirror <name>: not assembled (the machine is stopped)` and the exit is 0; the same answer for a machine recorded running, and any other failed call, still fail it. It was not a race: the next call in the lab proof came after the machine was started.
- **Fixed** the tenant's dry run of a live card edit showed no probe lines (`node_lines: []`); it now shows `VM-NIC-CARD`, `VM-NIC-XPATH` and `VM-NIC-PROBE` as `node: <line>` with no host, as the operator's does with the host.
- **Added** a router that is not under a cluster resolver can be built, by saying so: `DNS_UPSTREAM=dhcp` in its parameters (a test or bench router, or a cluster with no `network_dns_listen`). Its outside leg is a DHCP client whose DNS comes from the lease, it has no `dns_from_cluster_resolver` rule, the build prints one line saying so, and the image records the mode (`HPS_DNS_MODE` in `/etc/hps-router/params`, a line in `/etc/banner`). It is never the default: with neither a usable `DNS_RESOLVER_KEY_FILE` nor the parameter the build is refused and the refusal names both, and both together are refused. `router-image/ce-seed-add.sh [--dry-run] plugin|agent VERSION SOURCEDIR SEED` copies one ctrl-exec version from a release directory into the seed layout, each file verified against its `.sha256` (a mismatch or a missing checksum refuses the whole add), no network. `docs/ROUTER-IMAGE.md`; `t/514-router-image-dns-mode.t` (34), `scripts/tests/test_dnsup_04_seed_add.bats` (11).
- **Added** `hps-workload volumes [--tenant <t>] [--no-probe] [--json]` and `hps-tenant <tenant> volumes [--no-probe] [--json]`: the volumes of the cluster with their owner (workload, machine and disk; a kept disk with no machine; or unowned), size, copies, the host of each copy and the state of each copy. An unowned volume is shown and never touched; the tenant sees its own volumes only, with no host. `t/514-volumes-list.t` (34), `t/515-volumes-cli.t` (24).
- **Added** snapshots of a stopped machine's disk: `hps-workload snapshot`, `snapshots`, `snapshot-delete` and `put-back`, and the same under `hps-tenant <tenant>` for its own workloads (`--dry-run` on every changing verb, `--json`). Both copies of a mirrored disk are one operation: a failing later copy rolls the earlier ones back, or marks the snapshot partial and unusable, and says which. A machine that runs is refused with the reason (no guest quiesce exists). `put-back` is refused for a running machine, a partial snapshot, a disk grown since, and, naming them, later snapshots unless `--destroy-later`; a put-back that stops part way marks the record (`putback_pending`) and the machine does not start until the same put-back is run again. A snapshot counts against the tenant's disk allocation as the space it holds (ZFS `used` summed over the copies, rounded up to a MiB, as last read); `status` names the snapshots. New node scripts `storage-zvol-snapshot` and `storage-zvol-rollback`, new registry key `workloadsnap_<name>`. Not built: snapshots of a running machine, clones, replication, scheduled snapshots. Not observed in the lab: rollback of an exported zvol, `volsize` after a rollback and `used` as the held figure (`docs/WORKLOADS.md` "Not verified here" has the lab step). `t/516-snapshot.t` (101), `t/517-snapshot-cli.t` (18), `t/519-tenant-snapshot.t` (61), `scripts/tests/test_p3_514_zvol_snapshot.bats` (16).
- **Changed** what the other verbs do with snapshots, none destroying one silently: `grow-disk` keeps them (put-back to a snapshot of the smaller size is refused), `rename` carries them to the new name, `move` and `migrate` leave them, `destroy` and `drop-disk` of a disk that goes are refused naming them unless `--with-snapshots` (a tenant deletes them first), `destroy` of a kept disk leaves them with the disk, `destroy --forget` and `forget` are refused while any exist. `t/518-snapshot-verbs.t` (61).
- **Added** the cluster is the DNS upstream of the routers under it (IPS-64). Cluster keys `network_dns_mode` (`root` or `forward`), `network_dns_upstream`, `network_dns_permit` and `network_dns_listen`, checked by `hps-cluster-config` (every refusal names its key; an empty permitted list is the cluster's own networks and routers only; `0.0.0.0/0` and anything shorter than `/8` is refused). `bin/hps-dns-upstream` writes `services/dns_servers` (one forward per segment domain to the address of the machine that declares `provides_network` on it, then the upstreams) and `services/dns_permit.nft` (the permitted sources, since dnsmasq has none), run by `dns_regenerate`; `show` and `generate --dry-run` print what would be written and why, and reach an operator through `hps-op`. A segment with no router, or a router with no leased or reserved address outside the segments, gets no forward and is named. `dnsmasq.conf` includes the servers file and lists `network_dns_listen` addresses besides the provisioning address only while `dns_permit.nft` is loaded (it fails closed: the rules are generated and loaded first, also when the boot services start; if the generator, `nft` or the load fails the file is written without them and the error names the cause; `show` says `not serving on <address>: the permit rules are not loaded`; `dns_regenerate` rewrites the file and restarts dnsmasq when that changes); the rules are in their own nft table and also drop DHCP and TFTP (UDP 67, 69) on those addresses. The boot server image needs `nftables` (the `hps-container` Dockerfile does not list it). Not built: a resolver machine on the external network, a regeneration at a bare lease change. `docs/NETWORKING-DNS.md`; `t/510-dns-upstream-keys.t` (44), `t/511-dns-upstream-plan.t` (44), `t/512-hps-dns-upstream-cli.t` (21), `scripts/tests/test_dnsup_01_regenerate.bats` (19), `scripts/tests/test_dnsup_03_wrapper.bats` (5).
- **Changed** the router image builder is in the repository (`router-image/`), with tests, and builds no image by itself. The router's only DNS upstream is the cluster's resolver (the address of `network_dns_listen` on its outside network, read at build), the firewall rule `dns_from_cluster_resolver` admits DNS from that address, names of the machines behind a router come from the DHCP leases (`domain` and `local`, no per-machine records: `HOSTS` and `EXTRA_NAMES` refuse the build), and the agent and plugin versions are the parameters `AGENT_VERSION` and `PLUGIN_VERSION`, taken from what the package repository holds and checked against its checksum (plugins 0.3.23 included). `docs/ROUTER-IMAGE.md`; `t/513-router-image-config.t` (23), `scripts/tests/test_dnsup_02_router_packages.bats` (9).
- **Changed** `migrate`: only what needs the guest off is inside the pause. A 768 MiB guest was paused 100 to 112 s of a 127 s run in the lab proof, because five exports to the destination (41 s) and five revokes from the source (24 s) ran while it was off; each is a node call that starts `targetcli` several times, not data moved. Before the save, with the guests running: the scratch volume is exported to the source and the destination, every disk leg also admits the destination's initiator (an access-list entry is permission to log in; the destination logs in only in its `mirror-assemble`, after the source's `mirror-stop` and confirmation) and the destination's VXLAN links are made. In the pause: save, stop and confirmation on the source, assembly, define and restore on the destination, about 32 s by the measured figures. After the restore: the source's initiator is revoked from every leg, the source's definition removed, the scratch volume unexported and destroyed (its own revoke is no longer needed). The answer and the event print `paused N s` apart from the total, the plan and the steps mark what is inside the pause (`[paused]`), and the pause kept in the record is the pause alone. The back-out restores on the source first (its access was never removed) and takes the destination's access away afterwards; a mark left by an older run is read as before. The simulated nodes refuse an assemble while the source holds the array and a login to a leg the host has no access to; `t/390` fails each step of the plan once and resumes an interrupted run at each phase.
- **Changed** the guest's clock after a restore is a documented limit, not a feature: libvirt documents nothing for guest time after a restore, `virsh domtime --sync` needs a guest agent and the product puts none in a guest; the shorter pause is the mitigation, the lab step is in `docs/WORKLOADS.md` "The guest's clock".
- **Changed** the answer of a live card move shows the method that moved it (`VM-NIC-METHOD`) and the probe's card facts; a tenant's answer of a live edit shows the node's `VM-DISK`, `VM-NIC` and `VM-NIC-METHOD` lines with no host; the dry run of a live card edit runs the read-only `vm-nic-set --probe` and prints `VM-NIC-CARD` and `VM-NIC-XPATH`.
- **Fixed** `define --replace` of a machine that exists asked the allocation and the compute host for the whole new machine and printed it as the request (`requested 500 GiB` for a 100G disk added to a 150G root on two copies). It now asks for the difference between the new definition and the stored one for disk, memory, vCPUs and workloads, in a use that holds the machine once (`in use 706 GiB, requested 200 GiB`); an unchanged definition asks nothing and an edit that gives back always fits. The host's memory room is checked the same way.
- **Changed** a tenant's `segment remove` refusal names the tenant's own workloads that hold the segment (a stored definition with no machine too) and says only how many belong to another owner.
- **Added** a disk is added to a machine that exists by `define --replace` (operator and tenant): appended after the disks it has, which keep their place, name, serial and device. The volumes are made by the same steps as `create`; a running guest gets the disk live with the new node script `vm-disk-add` (probe for a free slot, attach, READ-BACK of the guest's disks, `VM-DISK-FAILED` when it is not there), a stopped one at its next start. A guest with no free slot is refused before anything is made (stop, define --replace, start), a node without the script names `hps-node bundle-refresh <host>`. A failure leaves the record marked `disks_pending`; the same edit finishes it, the edit without the disk backs it out. Kept volumes of that name are attached as `create` attaches them. Allocation and capacity are asked for the new disk alone.
- **Added** `hps-workload rename <old> <new>` and `hps-tenant <tenant> rename <old> <new>` (`--dry-run`, `--json`): a stopped workload is given another name and keeps its data. Nothing on a node is renamed, copied or moved: the volumes keep the names they were made with and `workloadstorage_<new>` says which, read by every place that derives a volume name (create after a destroy, status, destroy, drop-disk, grow-disk, move, migrate, a disk added later); a new workload may not take names a renamed one keeps. The machines are named after the workload, the record, the kept disks, the reservations (MACs and address kept, DNS names new) and the definition follow, the old shut-off domain is undefined. An interrupted rename is marked in the record and finished by running it again or put back with the names the other way round; the guest's own host name is not touched. Refused: a machine that runs, a taken name, a several-machine workload whose machines do not carry its name, another tenant's workload. `t/500-workload-rename.t` (90), `t/501-tenant-rename.t` (37), `scripts/tests/test_p3_501_rename_wrapper.bats` (6).
- **Added** `hps-tenant <tenant> list` shows the tenant's stored definitions that have no machine, state `defined`; `hps-workload list --defined` does the same for the operator (the plain `list` is as before).

Eight faults found by a proof on the lab; each has a test that fails without its fix. Two more found by the re-proof follow them.

- **Fixed** a node without a script (the dispatcher's `script not permitted: not in scripts.conf`) is read the same way by `migrate`, `grow-disk`, the live edit and the carry-in, and each now names `hps-node bundle-refresh`.
- **Fixed** `grow-disk` of a mirrored disk recorded a size the array lacked: `mirror-grow` decided from the member's recorded size, which does not follow a device that grew, and answered `grown=no`. It now tells md the members grew, reads the array size back, and fails (`MIRROR-GROW-FAILED`) when the array is not at the size; HPS records a size only after the array (and the guest's disk) report it.
- **Fixed** `vm-state-save` and `vm-state-restore` mounted the scratch volume where libvirtd could not see it, so a warm migration failed with the guest left shut off. They mount in the host's mount namespace, and a failure after the save brings the guest back.
- **Fixed** a failed migration showed the node script's cleanup trace as its reason; the script's own marked failure line is shown. After a `--cold` back-out the message names the host the workload went back to.
- **Fixed** `vm-nic-set move` on a running guest reports a move only when the guest's card is on the bridge; `define --replace` requires that and otherwise leaves `nets_pending` set.
- **Fixed** a warm `migrate` could not finish: on the destination `vm-define` ran before `mirror-assemble`, and `vm-define` refuses a `--disk /dev/md/<mirror>` that is not assembled there. The mirrors are assembled first, in the run and in the dry run's plan; the simulated nodes now refuse such a define, as the script does.
- **Fixed** a live card move (`vm-nic-set move`) is judged by the kernel (the tap is a port of the new bridge), sends libvirt the card's live element with only the bridge changed, falls back to `ip link set <tap> master <bridge>` when `update-device` leaves the tap where it was, and its `VM-NIC-FAILED` line carries libvirt's error and the bridge the tap is on.
- **Fixed** the node's own result lines of a refresh could not be read: init logged the nix command with its cache key, option values and every store path on a line the redaction rule withholds. No log line carries them now, and `hps-node bundle-refresh` answers `BUNDLE-REFRESH ok <host>: kept <n>, installed <n> (names)` (`summary` in `--json`) from two marked lines of init. The redaction rule is unchanged.
- **Fixed** a warm `migrate` failed at `vm-state-restore` on the destination: the guest defined there had a new uuid and libvirt refuses to restore an image onto a domain of that name with another uuid. The restore redefines it with the image's uuid first (its own disks and bridges kept), and the failure line carries libvirt's error. Every step of a migration is timed in the answer and in a failure's text.
- **Fixed** `vm-nic-set move` found no card on the lab nodes: `virsh dumpxml --xpath` writes double-quoted attributes and the script read single quotes. It finds the card by `virsh domiflist` and the full dump, takes either quote, and `--probe` prints what the node sees for every card; a failure line carries the domiflist row, the tap's bridge and the errors.
- **Changed** an allocation refusal says what remains (`... requested 5 GiB; 3 GiB remain`) for every figure and for segments.
- **Changed** `bundle-refresh` writes its counts in the event line `hps-log` shows; the node's own lines stay in its journal and in the answer (docs/BUNDLE.md).
- **Changed** `destroy` of a name with a stored definition and no machine says the definition remains and names `hps-workload forget <name>`; the node's `VM-DISK` and `VM-NIC` lines of a live edit are in the notes of the operator's output.
- **Added** `vms[N].provides_network` (true or false only) in a tenant's `define` and `define --replace`.
- **Changed** `drain` migrates only with `--migrate`; `--no-migrate` is still accepted and is what a drain does without the flag.
- **Fixed** `hps-node bundle-refresh` failed on every running compute node after the repository moved to a new release: the refresh handed `nix profile install` the new libvirt, qemu and the rest beside the old ones. A refresh now keeps a package the node already holds by name (one log line each, taken at the next boot) and installs only the names it lacks (the new `e2fsprogs`); a failed install ends with `HPS-INIT-FAILED packages <reason>`, which `bundle-refresh` shows.
- **Fixed** `hps-tenant show-definition` left out `provides_network`, so an edit that started from it unset the router flag. It shows every field a tenant may set, and a test sends a definition with every allowed field back and checks that nothing changes.

## A running workload migrates to another host with a pause (2026-12-03)

- **Added** `hps-workload migrate <name> [--to <host>] [--cold] [--dry-run] [--json]`, an operator's verb: a warm migration of a RUNNING
  workload whose disks are all on storage hosts. The guests' memory is saved (libvirt's saved state) onto a scratch volume on a storage
  host exported to the source, each mirror is stopped on the source and confirmed absent, every export is handed to the destination (its
  initiator admitted, then the source's removed), the mirrors are assembled there and the memory restored. A disk is open on one host at
  every moment; no export is ever open to every host; no compute host needs a pool. The CPU, QEMU and machine type of the destination are
  checked first; any refusal is before a change. A failure before the restore backs out by itself; a back-out that fails leaves
  `migrate_pending` (other verbs refuse the workload) and `migrate <name> --to <old host>` runs it again (`--cold` starts the guests from
  their disks as a last resort). The pause is measured. Events and audit as `move` writes them. `docs/WORKLOADS.md` "Migrate a running workload".
- **Added** node scripts `vm-state-save`, `vm-state-restore`, `vm-compat` and `iscsi-revoke` (and the `revoke` op of `hps-storage`); a node
  with an older image is refused before any change and told to run `hps-node bundle-refresh`.
- **Changed** `drain` migrates a running guest of class 1 to 3 when another host can take it, and otherwise does what it did; `--no-migrate`
  keeps the old behaviour. The "live migration is not built" notes are gone (a migration with a pause exists; one without does not).
  Not run on the lab.

## The definition of a machine that exists can be edited (2026-12-03)

- **Changed** `define --replace` (an operator's, and a tenant's through `hps-tenant <tenant> define`) no longer refuses a workload that exists.
  The stand taken: a machine changes over its life, and the stored definition follows it; it is the current description, not the record of the birth.
  Every changed field is `LIVE`, `NEXT START`, `STORED` or `REFUSED` (one refused field refuses all, nothing changes; the field, the reason and what to do
  instead are named); no disk step is ever part of an edit; the image of an existing machine is never written again; the tenant's allocation is checked for the
  new definition with the replaced one counted out; `--dry-run` shows each field's class and each step with its host. Slice one: the networks of a machine.
  A card whose network changes keeps its MAC: on a running guest the new node script `vm-nic-set` (virsh `domif-setlink`, `update-device`, `--live --config`)
  sets the link down, moves the card to the new bridge and sets it up; a card added is hot-added (a running guest with no free PCIe slot answers "stop it and run it again":
  nothing changed), a card removed is hot-detached; a stopped machine is changed directly (its record rewritten, its guest defined again at the next start). The reservation
  of a card that changed network or was removed is released, the DNS names follow, the new bridge or VXLAN network is ensured, an interrupted edit is marked
  `nets_pending` and finished by running it again. Memory, vcpus, the limits and the hardware are `NEXT START` (start defines a shut-off guest again with the recorded MACs); declarations
  and labels are `STORED`. Needs the new node script `vm-nic-set` on a node for a running machine's card, asked first with `--probe`: a node without it is refused with `hps-node bundle-refresh <host>` named and nothing changed (a stopped machine's edit needs no new node script). A migration restores a guest as it runs: an edited memory or vcpus applies at its next stop and start; `status` says so. Not run on the lab.
  `docs/WORKLOADS.md` "Editing the definition of a machine that exists".
- **Fixed** `hps-workload destroy --forget` of a workload that has no machine and a kept disk answered "has not been created" (4) and did not name `drop-disk` (IPS-63 G3): it is refused (3) naming
  the kept disks and `drop-disk`, as the other forget paths do.
## grow-disk grows a mirrored disk (2026-12-03)

- **Added** `hps-workload grow-disk` of a mirrored disk (two remote legs, or one local and one remote), machine running or stopped, never
  smaller. Per leg the volume grows on its host, each remote LUN is checked (`iscsi-lun-size`) and rescanned by the initiator (`leg-rescan`),
  `mirror-grow` runs `mdadm --grow --size=max` once BOTH legs read the new size, then `vm-disk-resize` of the md device (running); a stopped
  machine's mirror is assembled and stopped around it. One leg grown and the other not is a legal resting state (md keeps the smaller
  size); run the verb again to finish. The machine's record, the kept record (`grown_to`; `growing_to` while a grow is part way, which
  `create` accepts as the volumes' size too) and the tenant's count change only after the array has the size. Capacity counts a grown disk
  at its grown size on every leg, and the verb checks the tenant's allocation (every leg counted) and each pool before anything changes.
  A degraded or resyncing mirror is refused with the reason; a node whose image lacks a script is named (`bundle-refresh`) before anything
  changes. The resync of the new region opens no issue. New node scripts `mirror-grow`, `leg-rescan`, `iscsi-lun-size`; `vm-disk-resize`
  takes `/dev/md/<mirror>`. Not run on the lab: the nodes need `bundle-refresh`. `docs/WORKLOADS.md` "grow-disk".

## A disk can outlive its machine (2026-12-03)

- **Added** `"keep": true` on a disk of a definition (an operator's or a tenant's): `destroy` removes the machine and every other disk, and
  leaves the kept disk's volumes, exports and mirror legs, with a record of them (`workloadkept_<name>`). `create` attaches them again
  with no zvol-create, image or wipe, and refuses (3), changing nothing, when the size, legs, hosts, tenant or workload name differ or a
  leg is missing. `hps-workload drop-disk <name> <vm> <disk>` (and `hps-tenant <tenant> drop-disk`) removes one, only when the machine
  does not exist; `destroy --forget` and `forget` refuse while a kept disk exists; `list --kept` shows them; `define --replace` refuses
  to rename a kept disk, take `keep` off it or shrink it. A kept disk counts in the allocation, `capacity` and the pools while its
  machine is gone. A definition without `keep` is unchanged. Not run on the lab. `docs/WORKLOADS.md` "A disk that outlives its machine".

## A foreign sender no longer writes into the cluster's views; a tenant's forwarded syslog has its own files (2026-12-03)

- **Fixed** the boot server's views (`events.log`, `audit.log`, `metrics.log`) took a line when the host name inside it was a single label or
  `<label>.<network_dns_domain>`, whatever machine sent it. One `logger -n <boot server> -P 514` line from a foreign machine appeared in
  `hps-log events`, and a line with a tag of the derived table (`hps-node:` with FAULT, `hps-bmc: action=`) would have been read as a cluster
  event or alert. A view now takes a line from the boot server itself (loopback), or from a sender whose address lies in a network the
  cluster's nodes live in (the provisioning network, the storage networks, a layout network of purpose provisioning) **and** whose host name
  has the cluster's form. A workload or transit network of the layout is not on the list. What the file cannot know is which hosts of those
  networks are registered (they change as nodes pair and the file is made once), so a machine inside them is still not told from a node;
  `docs/LOGGING.md` "Whose lines" says what remains. The nested clusters' forward (`<prefix>.<hostname>`) behaves as before. Takes effect at
  a boot server start (the file is generated then).
- **New** cluster key `syslog_tenant_forwarders`: `<address>=<tenant>` entries separated by commas or spaces (at most 16; the tenant 1 to 32 of
  `a-z 0-9 -`; checked by `hps-cluster-config set`). Lines from such an address are filed as `tenant/<tenant>/<host>/<date>.log` under
  `$HPS_LOG` and nowhere else: not in the views, not in the day file of the forwarder's address. The host is the host name of the line, made
  a plain path component (lower case, 1 to 63 of `a-z 0-9 _ . -`, no leading dot or dash; anything else is `unsafe`). `hps-log-rotate`
  compresses and prunes these files like the other day files (`log_retention_days`), one directory level deeper.
- **New** `hps-log tenant <name> [--host H] [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]`, read-only, with the redaction,
  limits and exit codes of the other verbs (4 for a tenant with no forwarder or no lines yet), open to the operator API like `dns`.
  Tests: `t/462-tenant-syslog.t`, `scripts/tests/test_p3_462_tenant_syslog_rsyslog.bats`, and the `tenant` case of `test_p3_206_hps_log_wiring.bats`.

## OpenSVC leaves the design (2026-12-03)

- **Removed** OpenSVC (om3) from HPS, by the owner's ruling of 3 December: it did membership and heartbeat only, and `hps-monitor`
  with ctrl-exec cover what is needed (`docs/adr/0012-opensvc-leaves-the-design.md`, which supersedes the OpenSVC parts of ADR 0001;
  `docs/OPENSVC.md` is gone). The node image and the node bundle carry no om3: the nix module, the package and flake input, the unit,
  the ports 1215 and 10000, the `osvc-*` node scripts and their allowlist entries, and the `check_osvc_hb` plugin and its check. The
  boot server no longer delivers anything at pairing: `bin/hps-osvc`, the `osvc-deliver` job and the `osvc_delivered_at` key, the node
  list (`cmd=cluster_nodes`), the older `opensvc-functions.sh` and the supervisor calls, the operator-API entry, the `osvc_*` cluster
  keys and their menu step, the `om3-hb` issue rules and healer check, the `om` row of the syslog files and the label in
  `hps-metrics`.
- **Added** the tolerance for what older nodes and an older boot server leave behind. An `osvc_hb` result from a node that has not
  rebooted is dropped when the monitor reads the reply. An open `om3-hb` issue is resolved by the healer's next tick, once, with the
  reason. A queued `osvc-deliver` job is refused as an unknown kind. A host record holding `osvc_delivered_at` pairs as any other, with
  no deliver job. `t/462-opensvc-retired.t` and `scripts/tests/test_p3_199_net_up_hook.bats` pin them.
- **Unchanged** a lost node is still reported: `hps-monitor` logs `UNREACHABLE` and `REACHABLE` and the issue register opens and
  resolves the `unreachable` issue. What is no longer seen is a cut between two nodes that both reach the boot server, and the
  15-second staleness of a peer (`docs/MONITORING.md`). Guests are untouched.

## A tenant is told how to stop a guest that will not shut down, and reads its console whole (2026-12-03)

- **Fixed** `hps-tenant <tenant> stop <workload>` of a guest stuck in its firmware (nested cluster, 3 December) failed with "the HPS
  operator has the detail" while the operator's `hps-workload stop` said "did not shut off within 60 s; not forcing (use --force)". A tenant
  could always pass `--force` (it is `hps-workload stop --force` under the one ownership check, and it passes the ips-admin gate), but
  nothing said so. A stop or restart that fails for that reason now says `the machine did not shut off within N s; stop <workload> --force
  powers it off`; any other failure keeps its wording. `destroy` of a running guest needed no change: `hps-workload destroy` already forces
  the stop after the graceful wait. New tests pin the forced stop, the refusal of another tenant's workload and that no other option passes.
- **Fixed** `hps-tenant <tenant> console` showed the last 60 lines by default, so a ready line of a chatty boot scrolled out between two
  polls. The default is now 200, the operator's; the top stays 500 and the usage text and `docs/TENANTS.md` say so. The operator's console
  verb has no `--grep`, so none was added.
- **Fixed** a guest console holding a non-ASCII character (box drawing, a bullet) wrote `Wide character in print at .../hps-tenant line 287.`
  into the text. `hps-tenant` now writes UTF-8 once, on STDOUT and STDERR, for every verb (the text from a node is characters, decoded on
  input); an image name read from a file name is decoded once too. `hps-workload console` has the same print and is not changed here.

## A create builds the fabric bridge of its machine (2026-12-03)

- **Fixed** `hps-workload create` of a machine with a fabric NIC (nested cluster `nt1`, 2 December) ran `vm-define` on a host that had no
  fabric bridge when `hps-onboard nets --attach fab` had listed the network in the host key `nets` first: create only built the networks
  the key did not list, and `--attach` only writes the key, so `vm-define` was refused ("bridge 'br-fab' does not exist") and the build
  script ran `hps-node net-apply` by hand. create now runs the node script `net-bridge-ensure` (the one `net-apply` runs, idempotent) once
  per compute host for every fabric network of the machine, listed or not, before `vm-define`. Plain networks are as before.

## A create that stops says where, and a plain retry finishes it (2026-12-03)

- **Fixed** `hps-workload create` that failed part way (nested cluster `nt1`, 2 December: `vm-define` refused for a missing bridge) left the
  record `creating` with no sign of the step, and `create` without `--resume` refused the retry, so the lab build script grew a "resume of
  creating" step. The record now carries `create_failed` (step n of m, the node script, the step key, the error line, the time), shown by
  `hps-workload status` and in the refusal of `start`; the state stays `creating`. `create` on a `creating` workload continues it exactly as
  `create --resume` does; steps already done are skipped. A created workload is refused as before.

## BMC sensors: fans, temperatures and power, read and kept in the stats (2026-12-03)

- **New** `hps-bmc sensors <host> [--json]`, a read-only action of the driver contract: the fans (name, percent or rpm, health),
  temperatures (name, Celsius, the BMC's upper thresholds when given, health) and power (consumed watts, power supplies with
  health) of the host's BMC. `hpe-ilo` reads `/redfish/v1/Chassis/1/Thermal/` and `Power/`, `redfish-generic` (and `dell-idrac`)
  discover the chassis and follow its links, `ipmi` reads `ipmitool sdr`, `external` and `manual` exit 5. Only GET is sent; the
  credential is handled as by every other action. The verb is open through `ips-admin` (`hps-op hps-bmc sensors <host>`).
  A successful read is not logged and is not recorded as `bmc_last`; the rsyslog `bmc` event rule leaves `action=sensors` out.
- **New** the check `bmc` (`bin/check_bmc`, nagios-style: exit 0 to 3), run by `hps-monitor` on the boot server for every host
  with a BMC driver (not `manual` or `external`) in each run of every host, beside the node calls, and logged as
  `host=<fqdn> check=bmc` so its perfdata reaches `metrics.log`: `<name>_fan_pct` or `<name>_fan_rpm` per fan, `<name>_temp_c`
  per temperature (with the BMC's thresholds), `power_watts`, `<name>_psu_watts`, `fans`, `temps`, `psus`. WARNING or CRITICAL
  from the BMC's own health and from a temperature at its upper threshold; UNKNOWN, with the reason, when the BMC does not
  answer (one try, never an error that stops another check). **Boot server side:** it starts when `hps-monitor` is restarted on
  this tree; no cluster key, no node image. It runs at `monitor_interval_seconds` (the monitor has no interval per check).
- **Changed** `hps-metrics`: the `bmc` check shows in `last` with its text (every figure in `--json`); `series` has the raw
  `bmc_temp_max_c`, `bmc_fan_max_pct`, `bmc_fan_max_rpm` and `bmc_power_watts`. Not a utilisation and not in the compound.
- Tests: `scripts/tests/test_p3_460_bmc_sensors.bats` (drivers, fixtures in the shape of an iLO 4 and a generic BMC under
  `scripts/tests/data/bmc-sensors`), `test_p3_461_bmc_sensors_check.bats` (CLI, check, monitor), `t/460-bmc-sensors.t`.
  `docs/BMC.md` "Sensors", `docs/MONITORING.md` "The BMC check".

## Power-off waits for the machines the host carries (2026-12-02)

- **Fixed** `hps-node power-off base-001` forced the power off through the BMC 120 s after asking the host to halt. The host is a base
  with five machines (240 GiB of guest memory); the node stopped them one after the other (up to 60 s of clean stop each, 120 s at most),
  so the force cut their clean shutdown short, and the shutdown unit's own limit (300 s) would have done the same on a host with more than
  about five machines. This is boot server side and takes effect with this release: without `--force-after` the wait is now
  `power_off_wait_seconds` (new cluster key, default 120) plus `power_off_guest_stop_seconds` (new, default 120) for each group of
  machines running on the host (the same priority and storage role; the workload records say which, the node is not asked), at most
  `power_off_wait_max_seconds` (new, default 1800). A host with no machine still waits 120 s. `base-001` (two storage hosts, three
  compute hosts, three groups) waits 480 s. `--force-after N` is used as given. The first line of the output states the limit and why:
  "waits up to 480 s before forcing: 5 machines in 3 stop groups". When the records cannot be read the wait is the maximum.
- **Changed** node side, **reaches a host only with a new node image** (it is `hps-shutdown-storage` and the unit that runs it): the guests
  of one priority and storage role are stopped at the same time (every `vm-stop` is started, then all are waited for) and the groups one
  after the other as before (every consumer before any provider, priority 5 before 4 and so on); the mirrors, targets, sessions and pools
  follow only when every guest has stopped. A stop that fails is a fault of its own and does not hide another's or end the sequence. A
  group takes as long as its slowest guest (120 s at most), not the sum. `TimeoutStopSec` of the unit is 1800 s (was 300), room for 10
  groups of 120 s and 600 s for the storage steps. Until a host has the new image it stops its guests one after the other and its unit
  still gives up at 300 s: the boot server's longer wait helps the machines that stop in time, it does not make an old image stop five
  machines faster.

## A forced power-off is read until it settles; `on` waits for it (2026-12-02)

- **Fixed** `hps-node power-off base-001` forced the power off after 120 s, read the BMC once, immediately (it still said on; an iLO 4 takes
  seconds to act), and exited 6 saying "BMC power state after force-off: on". The host went off moments later and stayed off, and nothing
  in the cluster said so. After an accepted force-off the BMC is now read every 5 seconds until it reads off or the cluster key
  `bmc_power_settle_seconds` (default 60) ends. It reports "forced off through the BMC, BMC reads off after N s" (exit 6), or, when it
  still reads on, "the BMC accepted the force-off but did not carry it out" (new exit 8) and opens the urgent issue `power-off-not-done`
  for the host.
- **Fixed** `hps-bmc on` one second after that force-off was answered "already on" from one read and sent nothing. When a power-off or
  force-off was issued for the host less than `bmc_power_settle_seconds` ago (host key `bmc_off_at`, new, or `powered_off_at`), `on` reads
  the state until it reads off or the window ends, then sends the power-on when the state is off; "already on" stands only when it is still
  on at the limit. With no recent power-off `on` is as before: one read, no delay.

## The boot bridge keeps its guests through a boot server outage (2026-12-02)

- **Fixed** on 2026-12-02 the lab boot server was away from 05:35 to 08:58 UTC. The boot bridge `br-prov` of a NetworkManager
  host holds its address by DHCP with a lease of one hour; with no server NetworkManager failed the activation of `hps-boot-bridge` every
  45 seconds, and each failure took the bridge device down and made it again, so every guest tap fell off it. The guests ran, cut off, after
  the boot server came back, and `hps-issues list` said nothing. The profile is now made with `ipv4.dhcp-timeout 2147483647` (infinity):
  the activation waits for a lease and the bridge and its members stay. The systemd-networkd form (`hps-net.sh`) has no activation to fail
  and is unchanged.
- **Added** `net-bridge-ensure` (so `hps-node net-apply <host>`) sets the setting on the stored profile of a running host that lacks it,
  with `nmcli connection modify` only, and says so in one line; it never activates or reapplies the bridge (the host is reached over it), so
  the running device takes the setting at its next activation.
- **Added** `hps-node net-replug <host> [--dry-run] [--json] [--wait SECONDS]` and the node script `net-guest-replug`: for every NIC of a
  running guest whose source is a bridge, a tap that is not a port of it is put back, with its VLAN port settings (`vm-start <guest>
  --vlans-only`, new). One line per NIC, then `NET-REPLUG <host> checked= replugged= failed=`.
- **Added** the monitor check `guest_nics` (`check_guest_nics`) and the issue `guest-nic-off-bridge`: a running guest with a NIC off its
  bridge is an issue in `hps-issues list`, naming the host, the guest and `fix=net-replug`.

## A disk held in memory: no mount (2026-12-01)

- **Fixed** a machine with a disk held in memory failed to start on a real node (`Cannot access storage file
  '/run/hps/memdisk/<vm>/d3/disk.img': No such file or directory`). `vm-start` mounted a tmpfs per disk, but node scripts run in the ctrl-exec
  service's own mount namespace (`ProtectSystem=strict`, `PrivateTmp`), so libvirtd and QEMU, in the host's namespace, saw an empty
  directory. The tests did not see it because they run the scripts and the shims in one namespace. `vm-start` now mounts nothing: it checks that
  the filesystem of `/run/hps` is a tmpfs with the disks free (refuses, exit 3, otherwise), makes one new sparse file of exactly the size
  per disk (directories 0711, file 0660; QEMU runs as `qemu-libvirtd` with `dynamic_ownership`), and unlinks it once QEMU holds it. The size
  marker stays; `vm-status` shows `present` while the machine runs and the marker exists.

## A disk held in the memory of the compute host (2026-12-01)

- **Added** the disk `{"name": "scratch", "memory": "8G"}` (64M to 64G; an operator's or a tenant's definition) for work that keeps nothing,
  such as the storage hosts of a short-lived nested test cluster and scratch space for builds and tests (rebuild piece L9). It is made when
  the machine starts, is empty at every start and is gone when the machine stops, however it stops, and nothing of it is written to a disk
  of the host. `memory` excludes `size`, `legs` and `host_disk`; it cannot be the first disk of a machine that boots from its disk (the
  image would be lost at the first stop); a `boot: network` machine may have memory disks only.
- **Added** the node side: `vm-define --mem-disk <MiB>` (a `<disk type='file'>` with cache `writeback`, I/O `threads`, discard `unmap`, the
  serial by position, `<hps:memdisk/>` in the domain, the default hard limit counting the disks), `vm-start` makes a tmpfs of exactly the
  size for each disk under `/run/hps/memdisk/<vm>/d<N>/` (root only) with one sparse file, takes it out of the mount tree once QEMU holds
  the file (the kernel frees it when the process ends, on a stop, a shutdown from inside, a crash or a kill), refuses on a host with swap or
  with less available memory than the disks plus the host's reserve, counts the disks in the guest memory budget (4 GiB of memory and an
  8 GiB disk need 12 GiB), removes a leftover of an earlier run first and sweeps those of guests that are shut off, and prints one line for
  each disk that it is empty and transient. `vm-stop`, `vm-undefine` and a failed start remove what is there. `vm-status` prints
  `MEMDISK <vm> <target> <MiB> present|absent`; `host-resources` adds the disks to what the guests hold; `vm-save` refuses such a guest.
- **Changed** every budget of a machine's memory goes through one function, `HPS::Capacity::vm_memory_mib` (its `memory_mib` plus its memory
  disks): the host's guest memory limit at define, move and drain, a tenant's allocation of memory, the capacity report, placement of a
  tenant's machine, the move's choice of a host and the `COMMITTED` line of `hps-node resources`. A memory disk counts for nothing in a disk
  figure and a pool's commitment.
- **Changed** `create` makes nothing for a memory disk; `grow-disk` and `suspend` refuse it with the reason; `move` of a stopped machine
  works; `drain` never suspends such a machine (stops it, and moves it like a machine of a host with no pool in class 1 to 3) and its plan
  says its memory disks are lost; `hps-tenant status` and `start` show it with no host detail. `docs/WORKLOADS.md` "A disk held in memory".
  Tests: `t/440-workload-memdisk.t`, `scripts/tests/test_memdisk_define.bats`, `scripts/tests/test_memdisk_lifecycle.bats`.

## The audit lists the drives a controller does not present to the OS (2026-12-01)

- **Fixed** the audit of a DL360 Gen9 with a Smart Array P440ar in HBA mode listed two disks, and a reader concluded the machine had no
  boot disks: its two SAS drives (HP EG0300FCVBF) are masked by `hpsa` and appeared only as kernel-message text. The audit now holds a
  structured list, the key `hidden_drives` (count, one record for each drive with controller, SCSI address or bay or slot, vendor,
  model, size, transport, why it is not presented and which sources said so, and the sources asked with their result), built when the
  audit is stored (`bin/hps-audit-hidden`, run by `host_audit_intake`; `HPS::HiddenDrives`). The node collects the evidence under
  `hidden_sources`: every device line of the controller driver for the whole boot (kept before the log is cut), read-only `smartctl
  --scan` and `-d cciss,N -i` / `-d megaraid,N -i` identity queries (vendor, model, size and transport only), SAS end devices without a
  SCSI target and SES enclosure slots without a device. A source that is absent or fails is recorded as not available with the reason.
- **Added** to `hps-onboard show`: the line "Hidden drives: N drives behind the controller, not presented to the OS" with the headline facts
  when N is not zero, and the block "Behind the controller, not presented to the OS" after Disks (one line for each drive, or one line
  saying none was found and which sources were asked). The old kernel-message block stays under it as the raw evidence. A host audited
  before this change is shown from its stored kernel messages, marked as such, with the advice to `hps-onboard reaudit <mac>`.
- **Added** `hps-onboard list` marks a held host that has hidden drives, `assign` prints one line about them, and the audit intake writes
  an event line when it stores a non-zero count. No issue is opened: a hidden boot pair is normal.
- **Scope** presence and visibility only. No serial number, WWN, firmware revision, SMART data, erase or encryption capability of a hidden
  drive is read or stored, and nothing writes to a drive or a controller. The audit image loads the `ses` kernel module (`smartctl` was
  already on it). `docs/IPXE.md` "Drives behind a controller that the OS does not see". Tests: `t/418-hidden-drives.t`,
  `scripts/tests/test_p3_418_hidden_drives_node.bats`, `scripts/tests/test_p3_419_hidden_drives_intake.bats`.

## The machines of a base start with it, in order (2026-12-01)

- **Changed** `hps-workload autostart` on a base host (TYPE `BASE`) starts its machines in the definition's order key, the VM's `priority`
  (a storage host, a network-boot machine with a disk, is 1 by default and a compute host 3), storage before compute at one priority,
  then workload name and start order; the survey carries `priority`, `plan` takes `base => 1`, and the result has `base`. Any other
  host keeps its order. A base has no `SCH` role, so the pairing hook queues no `storage-up`, `net-up` or retry for it and its
  `workload-autostart` names nothing to wait for: no storage host has to be up. A machine that fails to start opens its one issue and
  the next is tried; a machine the operator stopped (recorded `stopped`) is not started. `docs/WORKLOADS.md` "The base". Tests:
  `t/432-base-autostart.t`, `scripts/tests/test_rebuild_r1_base_hook.bats`.

## The base as a kind of host (2026-12-01)

- **Added** the role word `BASE` for the registry `TYPE` (`hps-onboard assign --type BASE`, alone: no other word may go with it): the
  machine that runs the machines of a cluster that lives on one physical host. The node bundle gives it the compute role (`lib/starter/<os>.roles`
  `BASE` line, libvirt, AppArmor, md and iSCSI tools, bridges, shutdown order, the `vms` check) and nothing of the storage role. It holds no pool
  (`hps-storage create` refuses it). `is_compute_host` stays false; placement, `move --to`, drain's choice and `hps-tenant-admin set --host`
  or `--disk-host` leave it out with the reason; `define` refuses a machine on it that does not boot from the network; `hps-workload
  capacity` lists it apart (`base` in `--json`). `host-reserve-apply` keeps 2 CPUs and 8192 MiB for a base by default and applies the
  compute limits to `machine.slice`; no ARC cap. `docs/WORKLOADS.md` "The base". Tests: `t/431-base-host.t`,
  `scripts/tests/test_p3_251_host_reserve.bats`, `scripts/tests/test_p3_266_node_role.bats`.

## A disk that is a whole disk of the host, and a machine with no disk (2026-12-01)

- **Added** `"host_disk": "<name under /dev/disk/by-id/>"` for a disk of a machine definition (an operator's definition only; a tenant's
  define refuses it): the whole disk of the machine's compute host is handed to the guest as it is, a raw virtio disk (cache `none`,
  I/O `native`, as for a zvol or an md mirror). HPS never writes to it. `vm-define --host-disk <id>` refuses, with the reason, an id that
  is missing, a partition, a device-mapper, md, zvol or loop device, a disk with a holder, a mounted one (or a partition of it), swap,
  a member of an assembled md array or an imported pool, or a disk another defined machine of the host has, and refuses when a check
  cannot be made; `vm-start` makes the check again before every start. `define` refuses the same disk of the same host twice. No
  throughput limit is derived for it; an explicit `mbps_max` or `iops_max` stands. `vm-status` adds a `HOSTDISK <vm> <target> <id>
  present|missing` line and `hps-workload status` shows it. Capacity does not count it; `destroy` never touches it; `grow-disk`,
  `move` and a drain's move refuse it with the reason. `docs/WORKLOADS.md` "A whole disk of the host, and a machine with no disk".
  Tests: `t/430-workload-host-disk.t`, `scripts/tests/test_rebuild_r1_host_disk.bats`.
- **Changed** a `boot: disk` machine with no disk is refused with a message that says only a `boot: network` machine may have none; the
  paths that assumed a first disk (image write, seed, `grow-disk`, status, capacity, drain's node test, move) are tested with none
  (`t/430-workload-host-disk.t`). `vm-start` reads the guest's definition (`virsh dumpxml`) before it starts it, so the call order of a
  start has one more call (`domstate dumpxml start domstate dumpxml`; three tests updated).

## agent-setup says what it does, never waits unbounded, and leaves the agent serving (2026-12-01)

- **Fixed** `bootstrap/scripts/agent-setup` was silent on a real host for an hour (the fetch of 118 files, the install and every refused
  pairing attempt). One line now starts and ends each of its four steps with what was done; a refused or waiting pairing attempt shows at
  most once a minute with the boot server's reason; everything is also appended with a time to `/var/log/hps-agent-setup.log` and,
  when stdout is not a terminal, written to `/dev/console` when writable.
- **Fixed** a run that never returned (74 minutes on a second host): `curl` has connect and total limits; `apt-get` runs noninteractive
  with `NEEDRESTART_MODE=a`, `DPkg::Lock::Timeout=600`, `--force-confold` and a time limit; `install.sh --agent` has no stdin and a time
  limit; a long command prints a line a minute and one past its limit is stopped and named.
- **Fixed** after a pairing the agent was not listening (only `ctrl-exec-agent-renew.service` ran: `install.sh --agent` neither enables nor
  starts the agent). `agent-setup` now enables the unit, restarts it after pairing, waits up to 30 s for its port on an address the boot
  server can reach and fails with a plain line when it does not; a loopback `bind` is commented out; a second run repairs a paired
  host whose agent is not serving and says so; `--status` shows the unit and what it listens on. `docs/STATE.md`. Tests:
  `scripts/tests/test_p3_404_agent_setup.bats`.

## A second host's pairing window can be opened (2026-12-01)

- **Fixed** `hps-onboard pair-open` of a second host failed ("Stop it first with: ctrl-exec-dispatcher pairing-mode stop") while the
  first host's window was open, and the second host was refused `no_window` for an hour. `hps-forget-hook.sh pair-window` now runs
  `ce_pairing_window_ensure`: it starts the listener when off, leaves it when HPS noted that it lasts past every open window, and
  otherwise restarts it for the longest remaining window, never while an approved pairing is being handed over (then exit 6 and the
  host's window is taken back). `docs/OPERATOR.md`. Tests: `scripts/tests/test_rebuild_r2_pair_open_two_hosts.bats`,
  `t/422-onboard-pair-open-two-hosts.t`.

## An operator applies the network layout to a running host (2026-12-01)

- **Added** `hps-node net-apply <host> [--dry-run] [--json] [--wait SECONDS]`: runs the node script `net-bridge-ensure` on a host that
  is up and prints one line per network its `nets` key lists. The exit status is the script's own, read from the run's result (the
  dispatcher's client reports 1 for any failure): 0 done, 5 a requested drop of the untagged provisioning port was refused and held
  back, 3 refused, 1 failed. A name in `nets` the layout does not hold is refused before any call. One `net-up` or `net-apply` at a time
  per host. It replaces the root-only `hps-run --json <host> net-bridge-ensure` of `docs/OPERATOR.md` ("Changing a host's switch port
  from access to trunk"). Tests: `t/421-node-net-apply.t`, `scripts/tests/test_p3_406_operator_api_batch3b_args.bats`.

## One disk out of a mirrored pool, and back (2026-12-01)

- **Added** `hps-storage <host> pool-detach <pool> <disk-id>` and `pool-attach <pool> <disk-id> [--wipe]`, with the node scripts
  `storage-pool-detach` and `storage-pool-attach` (both allowlists). The detach is refused, on the IPS and again on the node,
  unless the pool is one mirror of exactly two disks, both online with no error, the pool online with no resilver or scrub and no data
  errors, and the disk one of the two; it runs `zpool detach` and nothing else (no wipe, no label clear, so a later `create` or
  `pool-attach` on that disk needs `--wipe`). The host record notes the pool runs on one disk and who detached it and when
  (`storage_redundancy`, shown by `status`), and a warning issue `pool-no-redundancy` stays open until the pool is attached to again
  or destroyed. The attach gives a single-disk pool a second disk (whole, unused, at least as large) and waits for nothing. No signed
  approval is involved (ADR 0007): the host, pool, action and disk are in the call and ctrl-exec's allowlist and the operator API
  decide who runs it. `docs/STORAGE-FAULTS.md` "One disk out of a mirrored pool". Tests: `t/420-storage-pool-detach-attach.t`,
  `scripts/tests/test_rebuild_r2_storage_pool_detach.bats`, `..._storage_pool_attach.bats`, `..._operator_gate_storage.bats`.

## A card is given the MTU of its bridge (2026-12-01)

- **Fixed** a guest on a VXLAN segment kept an MTU of 1500 under a bridge of 1450 (the transit network less the 50 bytes of VXLAN), so a
  frame over 1450 was dropped on the bridge and a bulk transfer between two guests stalled; HPS never told a guest the size of its
  network. `vm-define` now reads each bridge's MTU on the node (`/sys/class/net/<bridge>/mtu`) and writes `<mtu size='N'/>` in every
  card's `<interface>`, 1500 too, so a virtio guest takes it by itself; a bridge it cannot read refuses the define, by name. The
  element is not in the spec hash: a guest defined before keeps its XML until it is defined again (create, a start that finds no
  definition, or `vm-define --replace` while it is shut off, which also applies a changed bridge MTU). `docs/WORKLOADS.md` "Network
  cards and MTU". Tests: `scripts/tests/test_p3_388_nic_mtu.bats`.
- **Changed** `vm-status` ends each `NIC` line with `mtu=<n>` (`-` when the definition has none). The one reader of the line
  (`HPS::Workload::_status_macs`) stops at the MAC and is unaffected.
- **Fixed** `net-vxlan-ensure` set the bridge MTU only when the bridge reported another value, and a bridge follows the smallest MTU
  of its ports until it is set by hand: it now sets it by hand to the VXLAN's MTU before `vxlan<vni>` joins it, so no later port with
  less pulls the segment down.
- **Added** the segment's MTU, worked out from the layout (the entry's `mtu`, else the transit's less 50), in `hps-segment list` and
  `show` (an MTU column and line; `--json` key `mtu`) and `hps-tenant <tenant> segment list`. `docs/TENANTS.md`.

## A running host carries provisioning on a trunk port (2026-12-01)

- **Added** `vlan` and `untagged` (`keep` or `drop`) on a `network_layout` network with `uplink` `boot`. `net-bridge-ensure`
  makes `<bootnic>.<vlan>`, brings it up with the bridge's MTU and adds it to the boot bridge as a second port; the boot NIC stays a
  port, and the bridge's address is never touched, restarted or flushed, so the host's own connection to the IPS holds while the
  switch port is changed from access to trunk at any moment. `untagged` `drop` takes the boot NIC out of the bridge only when
  the boot server's MAC is learnt (`bridge fdb`, after one probe) on the tagged port and not on the boot NIC, probes again
  afterwards and puts the NIC back when the boot server does not answer; a held-back drop says why, changes nothing, applies
  the other networks and exits 5 (the bundle's role step does not count 5 as a failure). `keep` after `drop` puts the NIC
  back; taking `vlan` out of the layout removes the tagged port, only while the boot NIC is a port of the bridge.
- **Changed** the layout validator: `uplink` `boot` now accepts a `vlan` (it was refused) and `untagged`; `untagged` without a
  `vlan`, a value other than `keep` or `drop`, and a `vlan` another network already uses are refused with plain messages. The
  node refuses the same VLAN number twice, and never moves a tagged port of the boot bridge to another network.
- **Added** the section `=== boot bridge ===` to `net-status` (and so to `hps-node net-status`): the bridge's ports with their
  VLANs, and the port the boot server's MAC is learnt on, which shows that the switch change has taken effect.
- **Not changed** a host still BOOTS untagged (`hps-net`, firmware, iPXE and the kernel command line are as they were).
  `docs/OPERATOR.md` ("Changing a host's switch port from access to trunk") has the procedure and says what this means for a
  port whose untagged frames are not the provisioning VLAN; `docs/CLUSTER-CONFIG.md` has the layout fields. Tests:
  `scripts/tests/test_p3_417_trunk_provisioning.bats`, `t/417-trunk-layout.t`; `test_p3_81` and `t/81` no longer
  refuse an `uplink` `boot` network with a `vlan` (the test that did is now about a `nic`).

## A host HPS does not boot is registered, paired and given packages (2026-12-01)

- **Added** `hps-onboard add <mac> --type BSL --hostname NAME --ip A.B.C.D`: registers a machine HPS does not boot
  (`STATE=UNMANAGED`, role `BSL`, `added_by`, `added_at`), with the address and name checked against the registry, the
  reservations and the leases, and the DHCP and DNS files regenerated. `hps-onboard forget` removes it as any host.
  Test: `t/403-onboard-add.t`.
- **Added** `hps-onboard pair-open <host> [--seconds N]` and the one new case of `ce_approve_pair_request`: an `UNMANAGED`
  host is approved only inside the window an operator opened, once, with the other bindings unchanged; with none the answer is
  refused, reason `no_window`. ADR 0002 has the amendment. The pairing approver's answer for every other state is pinned by
  `scripts/tests/test_p3_400_approver_states_pinned.bats`; the new case by `test_p3_401_approver_unmanaged.bats` and
  `t/404-onboard-pair-open.t`. The workload autostart after a pairing is skipped for such a host (`test_p3_402`).
- **Added** package sets through the carry-in: `hps-cnh-publish --index packages/NAME/VERSION` writes a `hps-pkgset/1` manifest for a
  directory of `.deb` files (an encoded epoch `%3a` in a name becomes `_`); `hps-cnh-publish --code-only --package packages/NAME/VERSION`
  and `hps-node carry-in <cnh> --package ...` carry its files; the dry run lists them and the result line counts them. The prune never
  removes a set. The unchanged `cnh-ips-bootstrap` takes the paths. Tests: `t/405-cnh-package-set.t`,
  `scripts/tests/test_p3_403_cnh_package_set_bootstrap.bats`.

- **Added** `bootstrap/scripts/agent-setup` (a host HPS does not boot installs its package set from the boot server's HTTP, offline,
  installs the ctrl-exec agent, writes its allowlist and pairs; `--status` reports) and `bin/hps-bootstrap-kit` (the tarball of
  `bootstrap/`, `hps-state` and its receiver module, served from `packages/bootstrap-kit/`). Tests:
  `scripts/tests/test_p3_404_agent_setup.bats`. The boot server writes the kit at every start (`test_p3_405_bootstrap_kit_start.bats`);
  `--index` renames a tilde in a file name to `_` as it does `%3a`.

## A package set is named NAME:VERSION through the operator API (2026-12-01)

- **Fixed** `hps-node carry-in --package packages/NAME/VERSION` could not be run through the operator API: its argument filter allows a `/` only in
  an IPv4 CIDR. `--package` (of `hps-node carry-in` and `hps-cnh-publish`) and `hps-cnh-publish --index` now also take `NAME:VERSION`
  (`debian-bsl:13.7`), meaning `packages/NAME/VERSION`, held to the same pattern; the path form still works for direct use. The filter is
  unchanged. Test: `scripts/tests/test_p3_406_operator_api_batch3b_args.bats` sends the new options through the real filter and the auth hook
  (`hps-node carry-in`, `hps-onboard add`, `pair-open`).

## hps-state through the operator API (2026-12-01)

- **Added** `hps-state generation|targets|status|push` as an `ips-admin` script: a full operator can see and drive the copy of the state through the
  operator API; a tenant login is refused. `push` is queued as the `state-push` job (now taking `--json` and `--target NAME`) and waited for
  (`bin/hps-state-push-queued`), because the `ips-admin` profile cannot read every file of the state set. The receiver verbs and anything with
  `--root` are refused with a plain line. Tests: `scripts/tests/test_p3_406_operator_api_batch3b_args.bats`, `test_p3_407_state_push_queued.bats`,
  `t/396-state-push-job.t`.

## hps-onboard takes a host name (2026-12-01)

- **Changed** `hps-onboard show`, `set-key`, `unset-key`, `nets`, `repin`, `boot-mode`, `accept-move` and `forget` take a registry host name (the
  whole name or its first label) as well as a MAC, resolved as the label verbs resolve one: an unknown name is refused (4), a name more than one host
  carries is refused naming them (3). `assign` and `reaudit` stay MAC-only: they act on a held host, which has no name yet. `hps-onboard add` prints
  `Next: hps-onboard pair-open NAME` and `show NAME` now works. Test: `t/406-onboard-host-names.t`.

## A tenant reads its console and the image list (2026-12-01)

- **Added** `hps-tenant <tenant> console <workload> [--vm NAME] [--lines N] [--json]`: the serial console text of the tenant's own
  machines, as `hps-workload console` reads it, with none of what HPS adds (no heading naming the compute host, no node call line, no
  node text). `--lines` is 1 to 500 (default 60), otherwise a usage error. The ownership check and the one refusal are `status`'s; a
  machine that is not running, or whose console cannot be read, gives one line that names no host, with the detail in the operator's
  event log. Read-only, no workload lock. Test: `t/387-hps-tenant-console.t`.
- **Added** `hps-tenant <tenant> images [--json]`: the names and sizes of the images a definition may name, with no path, checksum or host.
- The ips-admin gate and the auth hook needed no change (`--vm`, `--lines` and their values are plain tokens; the tenant is the first
  argument). Test: `scripts/tests/test_p3_387_console_images_wrapper.bats`.

## Drain moves an operator's workload too (2026-12-01)

- **Changed** `hps-workload drain` on a host with no pool now moves a workload that has no tenant as it moves a tenant's, instead of leaving it
  (owner ruling). Its new host is chosen among every compute host of the registry (host key `TYPE` has `TCH`; `HPS::Placement::is_compute_host`) that is usable (paired, not powered off, not marked `drain`), is not the
  draining host, has the layout networks the VMs name attached (host key `nets`), has no registry problem for the move and has memory room,
  by most guest memory left, then name. A tenant's workload is unchanged. When no host qualifies it is left running, never stopped, with each
  host's reason, `guests-left`, exit 5; `--dry-run` shows the host. `hps-workload move <name>` without `--to` still refuses an operator's
  workload: `HPS::Workload::Move` takes the option `any_host`, which only drain passes. Test: `t/388-drain-operator-move.t`.

## The boot server sends its state to the other disk hosts (2026-12-01)

- **Added** `hps-state push [--target HOST]...`: the boot server sends its state to every paired host whose `TYPE` holds the new role word
  `BSL` (the bootstrap layer of a disk host), or to those named, over the node-call channel (ctrl-exec): one pack for the run, `begin`,
  `chunk` and `commit` to each target, which holds the copy only when the receiver has checked it. A target that already holds the generation
  is left alone and one that fails does not stop the others. The outcome is the host key `state_generation` of each target (generation, content
  hash, confirmed time, last error), written without moving the counter and left out of the copy. It reads every file of the set, keys
  included, so it refuses with one line unless it can (it runs as root); a second push waits for the first. `hps-state status` without
  `--root` shows the generation now and, for each target, the generation it holds, the age of its last confirmed push and its last error;
  `hps-state targets` lists them. Tests: `t/393-state-targets.t`, `t/395-state-push.t`.
- **Added** the bootstrap-layer scripts `ips-state-receive` (`begin`, `chunk`, `commit`) and `ips-state-status` with `bootstrap/allowlist`
  (profile `bootstrap`, raw input for the receiver). They refuse unless the state volume is mounted at `STATE_MOUNT`. Not wired into any image
  yet. Test: `t/394-bootstrap-state-scripts.t`.
- **Added** the job kind `state-push` (no arguments, 900 s, work lane; nineteen kinds now) and `bin/hps-state-sync`, a supervisor program that
  queues it every `ips_state_sync_seconds` (new cluster key, default 15) while a target is behind, and opens the issue `state-lag` for a target
  behind for more than three intervals. `ips_state_keep_archives` (default 3) is catalogued for a later step. Tests: `t/396-state-push-job.t`,
  `t/397-state-sync.t`, `scripts/tests/test_state3a_01_sync_wiring.bats`.
- **Added** a new key is copied before it is used: `HPS::Keysafe` does not return a new key, cluster secret or stored secret until every target
  holds a generation that has it (a `state-push` job is queued and waited for, up to `HPS_STATE_KEY_WAIT` seconds, 120 by default; inside the
  job runner the push is made in the same process), or it refuses naming the target and leaves the key in the keysafe with a marker, so that
  asking again confirms first. `hps-storage create` makes no node call when a target does not confirm. With no target nothing changes.
  Test: `t/398-state-key-wait.t`.
- **Changed** one generation has one content: every write of an issue (open, a repeat sighting, a note, a state change, the resolution) and of the
  sysadmin keys file moves the counter, and the files ctrl-exec writes itself are counted by `HPS::State::count_external` (a fingerprint of their
  path, mode and hash, looked at before every push and by every pass of `hps-state-sync`). `tftp/` and the BMC `known_hosts` files, whose writers
  cannot count, are left out of the copy. A target that answers and then refuses is not sent a pack on every pass: it is skipped until a time that
  doubles from one interval to 300 s, `hps-state push --target` and a waiting key ignore that, and `hps-state status` shows it. Tests: `t/399-state-counting.t`,
  `t/400-state-backoff.t`.
- **Changed** the chunk of the copy is 512 KiB (about 700 KiB as base64): ctrl-exec refuses a run whose input is over 1,048,576 bytes, which
  a 1 MiB chunk was not under. `make_pack` refuses a chunk over 700,000 bytes. `hps-onboard assign --type` takes `BSL`.

## Drain on a host with no pool; label rulings of 1 December (2026-12-01)

- **Changed** `hps-workload drain` on a compute host with no storage pool: a running guest of class 1 to 3 cannot be suspended there (suspend
  saves its memory to the host's pool), so its workload is now stopped cleanly (never forced), moved with `hps-workload move` (the host is
  chosen by `HPS::Placement`: the tenant's allocation, `needs`, `apart_from`, never the draining host or another draining host) and started on
  the new host, action `move`. The workload is the unit and the run lock is taken once for the three steps. A workload that cannot be moved is
  left where it is (running when never stopped, stopped when the move failed); one that moved and did not start is `moved-stopped` with
  `moved_to`; each is `guests-left`, exit 5. A node or infrastructure guest and a host with a pool are as before. `--dry-run` shows `move` with
  the host it would go to or why it cannot. Before this, drain marked the host and each such guest was attempted and refused for want of a pool,
  so nothing was handled and the exit was 5. `undrain` does not bring a moved workload back: it drops the entry and says where it runs. Test: `t/386-workload-drain-move.t`.
- **Fixed** drain's wording and readiness for a workload it could not move: a guest left stopped is reported as `stopped on <host>, not moved`
  (`not_moved`), one moved and not started as `moved to <host>, not started`, and only a guest still running on the draining host is called
  still running and blocks `ready_for_reboot`. A dry run of `move`, and drain's check before it stops anything, no longer log a "placed" event
  (`HPS::Placement::assign` takes `quiet`).
- **Fixed** `hps-workload move` left the workload's entries in the old host's drain record, so `undrain` acted on a guest that was no longer
  there. `move` now takes them out (the mark and the other entries stay), and `undrain` skips an entry whose workload is no longer on the host,
  saying where it is.
- **Changed** an allocation label that is a bare name covers every value: an allocation that lists `gpu` permits the need `gpu` and every
  `gpu=<value>`; one that lists `gpu=<value>` permits exactly that and no longer the bare name (it used to permit the bare name). How a need
  is matched against a host's labels is unchanged.
- **Changed** the audit names the GPU model: for each display-class PCI device of an NVIDIA or AMD/ATI vendor it gives `gpu=<model>`
  (for example `gpu=nvidia-a100-pcie-40gb`), once for each model, and no longer the bare `gpu`; a need of `gpu` is still met by any of them.
  `AUDIT_RULES` may return a list. A host audited before keeps `gpu` in `labels_audit` until its next audit or until `bin/hps-audit-labels <mac>`
  is run for it.
- **Changed** `hps-onboard label-add`, `label-remove` and `labels` take a MAC or a registry host name, resolved as `hps-node` resolves a host; an
  unknown name, or one that more than one host has, is refused. A value that is not a MAC used to be a usage error and is now a host name (not found).
  Tests: `t/370-labels.t`, `t/372-placement-needs.t`, `scripts/tests/test_p3_371_labels_wrapper.bats`.

## The IPS state has a generation counter and a verified whole copy (2026-12-01)

- **Added** `hps-config/GENERATION`, a plain integer that every registry write (Perl and Bash), keysafe write, workload definition write
  and removal, and BMC record moves by one, after the write has succeeded, under its own lock. Issues, jobs, logs, the generated
  `services` tree, lock files and temporary files do not move it. A damaged file is an error that names it and is never read as 0.
  `hps-state generation` prints it; `HPS::Generation` and `hps_generation_read` read it.
- **Added** `hps-state` and `HPS::State`: the state set (`hps-config` without `jobs`, `services`, `.lock`, lock and temporary files;
  `ctrl-exec/conf`; `ctrl-exec/state` without `runs` and `locks`), a MANIFEST that lists every entry with its size, mode, owner and
  sha256, a pack into a tar stream of chunks of at most 1 MiB, `push` through a transport the caller supplies, and the receiver verbs
  `receive`, `verify`, `status`, `promote` and `archive`. A copy replaces nothing until every entry has been checked against its
  MANIFEST; a refused copy leaves `replica/current` as it was. The receiver uses core Perl only. Nothing sends a copy to another host
  yet. See `docs/STATE.md`.

## The state volume and its network keys (2026-12-01)

- **Added** `bootstrap/`: the host-side scripts for the encrypted state volume of a disk host. `bootstrap/scripts/state-key` makes the
  LUKS2 volume with one 32-byte key (`init`), wraps it with Clevis against the Tang servers of other hosts (`wrap`, `rewrap`,
  `unwrap --check`), opens it at boot with an endless retry, a recovery device labelled `hps-recovery` and a key typed at the console
  (`open`), and rotates the key one host at a time (`rotate-add`, `-prove`, `-finish`, `-abort`, `rotate --local`). A key in the clear
  lives only in a file on a tmpfs and is removed on exit; it is never an argument. `bootstrap/scripts/key-server-setup` makes a host a Tang
  server (port, key directory and avahi advertisement, by drop-ins). A systemd unit opens the volume at boot, and its waiting line says how to enter the recovery key at the console.
  Nothing is installed or run by any image yet. Document: `docs/STATE-KEYS.md`, including the list of what is not established until the
  scripts run on Debian. Tests: `scripts/tests/test_state2_*.bats`, against fake commands.

## The self-check says whether the executor is in use (2026-11-30)

- **Added** `hps-ips-check` has a line `ctrl-exec executor`: not in this image; in use, with the capabilities and groups the check itself ran
  with (through the operator API those are the `ips-admin` profile's); or a FAIL when `agent.conf` names an executor socket that is not
  there. Nothing else showed which of the two an operator run was under.

## One operation at a time on a workload (2026-11-30)

- **Fixed** a race between `start` and `move`: a `start` that passed its checks just before `move` marked the record could re-define and
  assemble on the old host after `vm-undefine` while the exports were being replaced. Every verb that changes a workload's running state or
  its node-side objects (`HPS::Workload::run` but for `status` and `console`, and `move`) now holds one per-workload lock,
  `<definitions dir>/.<name>.run.lock`, for its whole run. A verb that finds it held waits up to 120 s (`HPS_WORKLOAD_LOCK_WAIT`) and then
  refuses (exit 3) saying another operation on the workload is running. `hps-workload restart` takes it once for both halves. Drain, undrain,
  autostart and the boot watch act through `run`, one workload at a time, and need no change. Test: `t/385-workload-lock.t`.
- **Fixed** `t/360-cnh-code-only-reuse.t` failing about one run in three: `HPS::CnhPublish::_reusable_code_only` ordered manifests by
  whole-second modification time and broke a tie by name, so two manifests written in one second were ordered by their hashes. It reads the
  time with `Time::HiRes::lstat` now.

## hps-workload move (2026-11-30)

- **Added** `hps-workload move <name> [--to <host>] [--dry-run] [--json]`: a STOPPED workload whose disks are all on storage hosts goes to
  another compute host, and the next `start` runs it there. The old host is asked first (read-only: `vm-status`, `mirror-status`) and the
  verb refuses (exit 3, nothing changed) unless it answers and confirms that the guests are shut off and none of their mirrors or iSCSI
  sessions is up; a host that does not answer is the fenced case, which the verb does not handle, and there is no force. It then prepares
  the new host's bridges, marks the record `move_pending`, removes the guest from the old host (`vm-undefine`), replaces each export with
  one for the new initiator alone (`iscsi-unexport`, then `iscsi-export`, through `HPS::Storage`, so `storage_exports` agrees) and rewrites
  the stored definition (`compute_host`) and the record (`host`, the image directory of the recorded `vm-define` arguments, `moved_from`,
  `moved_at`; `last_owner` stays). Every step can be run again; a move that stops says in what state it is, and `move --to <old host>` puts
  it back. A tenant's workload with no `--to` is placed by `HPS::Placement` among the allocation's hosts with the current one left out,
  holding to `apart_from` and `needs`; an operator's needs `--to`. A tenant has no such verb. Docs: `docs/WORKLOADS.md`, `docs/FEATURES.md`,
  `docs/TENANTS.md`, `docs/QUICKREF.md`, `docs/REGISTRY-KEYS.md`.
- **Changed** `HPS::Placement::assign` takes `verb` (the word its events open with) and `operator` (a refusal that carries the detail of each
  host); `define` passes neither and is unchanged.

## The set verbs hold the define lock (2026-11-30)

- **Fixed** `hps-workload set-class`, `set --tenant` and `set` of the network, per-VM and per-disk fields wrote a stored definition without the
  define lock, so one could interleave with a `define`, another `set` or `hps-segment remove`. They now hold it from the read of the
  definition to the write, as `define` does; a caller that holds it passes `lock =>` and it is not taken twice, and a dry run takes none.
  This closes the gap noted under "Every define holds the define lock". Test: `t/380-set-lock.t`.

## The ips-admin profile under the executor (2026-11-30)

- **Changed** the `ips-admin` profile of the boot server's agent lists `CAP_CHOWN`, `CAP_FOWNER` and `CAP_FSETID`, and bring-up puts root in
  the groups `ctrl-exec` and `hps` when the image carries the executor (`ce_ips_agent_root_groups`). Tried on a nested cluster on 30 November
  2026 without them, every tool that reached a node or took a registry lock stopped working: the executor gives root no capability the
  profile does not list and no group `/etc/group` does not give it. Docs: `docs/OPERATOR.md`.

## hps-workload restart (2026-11-30)

- **Added** `hps-workload restart <name> [--force] [--dry-run]`: `stop`, then `start`, of the whole workload. Each half runs as the verb alone
  does, so the refusals and exit codes are each half's own, the boot gate of `start` applies, and `--force` is `stop --force`. It stops at the
  first half that does not end 0, names the half and exits with that half's code. No `--vm` and no `--json`. Docs: `docs/WORKLOADS.md`,
  `docs/QUICKREF.md`.
- **Changed** `hps-tenant <tenant> restart` and `hps-workload restart` run one definition of the two steps (`HPS::Workload::restart_steps` and
  `run_steps`); the tenant tool still re-checks the owner before each step and prints its own one short line. The tenant verbs behave as before.

## Every define holds the define lock (2026-11-30)

- **Fixed** a race between `hps-workload define` of a workload with no tenant and `hps-segment remove`. `HPS::Segment->remove` holds
  `.segment.lock` and `.define.lock` while it checks that no stored definition names the segment, but `HPS::Workload::define` took the define
  lock only for a definition that carried a tenant (or when the caller passed one), so an operator's define could be checked against the layout,
  wait out the removal and then store a definition naming a segment that no longer existed. `define` now takes the lock before its first check
  and holds it to the write, for every define that writes. A caller that already holds it (`hps-tenant define`, from the choice of host) passes
  `lock =>` and it is not taken a second time. A dry run takes none.
- Left as they are: the other writers of a stored definition (`hps-workload set` verbs) do not take the define lock.

## destroy --forget forgets the registry host of a network-booted VM (2026-11-30)

- **Changed** `hps-workload destroy <name> --forget`. A VM defined with `boot: network` onboards itself as a registry host keyed by its MAC;
  destroying the workload left that host record, which then showed as an unreachable host until an operator ran `hps-onboard forget <mac>`.
  `--forget` now forgets each host record whose key is one of the destroyed VMs' own MACs (`vms.<vm>.macs` of the workload record), through
  `HPS::Onboard->forget`, the code path of `hps-onboard forget`, and prints one line per host (`forgot registry host <mac> (<name>), the host
  record of VM <vm>`). A MAC with no host record is skipped. A host that `hps-onboard forget` would not forget (a pool, storage exports, a
  workload on it) is kept and named in a note, with the destroy done. A host that lists the MAC only as an alias is not touched. Without
  `--forget` nothing changes. `hps-workload` sets `HPS_ONBOARD_FORGET_CMD` to `scripts/hps-forget-hook.sh` as it already does for the DNS hook.

## Carry-in reuses an unchanged manifest (2026-11-30)

- **Changed** `hps-cnh-publish --code-only` (and so `hps-node carry-in`). The tarball was already reproducible, but the manifest carries
  `created_at`, so its sha256 and file name were new on every run. A publish whose files list and ctrl-exec version equal those of the newest
  code-only manifest in `packages/cnh/` now reuses that manifest: the same id, no new manifest or tarball written, and one line,
  `reused: ...` from the tool and `CARRY-IN reused ...` from the carry-in, in place of `CARRY-IN published ...`. Only the newest code-only
  manifest is compared, and a manifest whose bytes do not hash to its name is not trusted. The reused manifest's modification time is renewed
  so the prune's age rules keep the manifest the host is about to fetch. The host still fetches (it skips files it holds) and restarts, and the
  prune still ends the publish. A change of one byte in the tree or in the ctrl-exec tarball gives a new manifest and tarball.
- **Fixed** `--no-prune` warned `Odd number of elements` (the prune result was an empty list inside a hash).

## Labels on hosts: a tenant asks for a capability or a place (2026-11-30)

- **Added** labels on hosts (`HPS::Labels`): `name` or `name=value`. A host has two sets, both host keys, and carries their union: `labels_audit`,
  derived from the audit the registry already holds, and `labels`, set by the operator.
- **Added** the audit derivation. `hps-audit-labels` runs after `host_audit_intake` stores an audit and is the only writer of `labels_audit`; it is
  not an ips-admin script. The one rule is `gpu`, from the PCI list the audit captured: a VGA, 3D or display-class device of NVIDIA or AMD/ATI. The
  BMC's own video gives nothing and neither does an Intel display device. Nothing new is probed on a node.
- **Added** `hps-onboard label-add`, `label-remove` and `labels [<mac>]`. A label that only the audit gives is not removed by the operator verb
  (exit 3). `show` lists the labels. Each change is an event line with the acting user.
- **Added** `hps-tenant-admin set --label L` (repeatable): the labels a tenant may ask for, kept in the allocation (`labels`) and shown by `show`,
  `list` and `hps-workload capacity` (a LABELS column, and each compute host's labels, when there are any; each host row of the JSON report carries `labels`).
- **Added** the workload key `needs`, a non-empty list of labels without duplicates, on the tenant allow list. A tenant define refuses a need the
  allocation does not list (`label <l> is not in the allocation`, exit 3). `HPS::Placement` keeps only the hosts that carry every need, with one host in the
  allocation as well; a tenant with no candidate is told `no machine with <needs> has room now; the HPS operator has the detail` and the log has each
  host's reason. An operator's define is checked against the host it names. A definition without `needs` places as before.
- **Added** `hps-tenant <tenant> labels [--json]`: the allocation's labels, one on each line, and nothing of any host. `show-definition` shows `needs`.
- A label changed on a host later moves and stops nothing; it is checked at define only. See docs/TENANTS.md "Labels".

## Placement across hosts: HPS chooses the host of a tenant's machine (2026-11-30)

- **Added** several compute hosts in one allocation: `hps-tenant-admin set ... --host A --host B`. The allocation stores the list `hosts`; one
  stored with the scalar `host` reads as a list of one and is not rewritten (`HPS::Allocation::hosts`). With several hosts every disk host is a
  storage host that is none of them, `--single-copy` alone is refused, and the placement and storage-network checks pass for every compute
  host. `show`, `list` and `hps-workload capacity` show the list.
- **Added** the choice of host at `hps-tenant define` (`HPS::Placement`). The candidates are the allocation's hosts that are in the registry,
  paired, not powered off, not draining and with memory room by the room check. The order is the fewest VMs of the tenant, then the most memory
  left, then the host name; a workload of several VMs places each in turn. The host is written into the stored definition as `compute_host`
  and never moved. With one host nothing is chosen and the outcome is as before. An operator's define names its host.
- **Added** the workload key `apart_from`, a list of the tenant's own workload names: no VM of the workload goes on a host that carries a VM of
  a named one. A tenant define that cannot honour it is refused; an unknown or foreign name gives the uniform `no workload <n> of tenant <t>` line;
  an operator's define is checked against the host it names. It is checked at define only. It is on the tenant allow list and `show-definition`
  shows it.
- **Changed** `hps-tenant define` holds the define lock from the choice of host to the write, so two defines cannot both take the last room.
- A tenant with no candidate is told `no room for the machine now; the HPS operator has the detail` or `the machine cannot be kept apart from
  <names> now; the HPS operator has the detail`; the detail of each host is one log event with the acting user. No `hps-tenant` verb names a host.
  Docs: `docs/TENANTS.md` ("Several compute hosts"), `docs/WORKLOADS.md`, `docs/FEATURES.md`, `docs/QUICKREF.md`.

## hps-node bundle-refresh: the bundle refresh for an operator (2026-11-30)

- **Added** `hps-node bundle-refresh <host> [--wait SECONDS] [--json]`. It calls the node action `bundle-refresh` (no arguments), which
  runs the node's own bootstrap with `refresh`, so a changed node script, allowlist or agent reaches a running node with no reboot.
  Until now that was `hps-run <host> bundle-refresh` for root on the IPS, which the operator API does not open; `hps-node` is open, so
  the verb is too, with no change to the gate. It works on any host that runs the agent with that action. It prints the node's output
  (a line that may carry a secret as `[redacted]`, by the rule of `hps-log`), then `BUNDLE-REFRESH ok <host>` or `BUNDLE-REFRESH failed
  <host>: <reason>`. Exit 0 ok, 1 the node call failed, the host did not answer or its bundle has no such action, 2 usage, 4 not
  found. The call lasts as long as the node's fetch: give `--timeout` on the API call. One event line records the act and the acting
  user. `docs/BUNDLE.md`, `docs/QUICKREF.md` and `docs/OPERATOR.md` name the operator form.

## Segment verbs: a VXLAN network made and removed at run time (2026-11-30)

`hps-segment create|remove|list|show` makes and removes a VXLAN network, a segment, for the operator, and `hps-tenant <tenant>
segment create|remove|list` does the same for a tenant, within the new `segments` figure of its allocation
(`hps-tenant-admin set ... --segments N`, default 0, shown by `show`, `list` and `hps-workload capacity` as "N of M"). HPS gives a
segment the bare network only: a number from 10000 to 19999 (the lowest one no layout entry uses), the bridge `br-s<number>`, no cidr and no
DHCP; addresses and every other network service on it are the tenant's. A segment is a layout entry of kind `vxlan` with
`segment: true` and, for a tenant's, `tenant`; a tenant's is stored as `<tenant>-<name>`. A vxlan network's name may now have 40
characters (other kinds keep 16), and a net name in a workload definition or an allocation takes 40; no existing layout is refused
and a hand-written network keeps its number.

Create writes the layout and the owner's allocation together (the layout is put back when the allocation write fails) and builds the
network on every transit host with `net-vxlan-ensure`; a host that is not built is named and the segment stays (exit 4). Remove acts on a
segment only, is refused while a stored definition or another tenant's allocation names it or when it is its owner's only network,
runs the new node script `net-vxlan-remove <vni> <bridge>` on every transit host (idempotent; refuses while a guest is attached;
a host with an older bundle that lacks it is named and does not stop the removal) and then updates the allocation and the layout
(exit 4 when some hosts were not cleaned). A tenant's verbs touch only its own segments; any other name gives the one line
`hps-tenant: no segment <name> of tenant <tenant>`. `hps-tenant-admin unset` is refused while the tenant owns a segment, `set` may not
leave one out of `--net`, and `show` flags a listed network the layout no longer has. Every create and remove is an event line with the
acting user. The ips-admin wrapper `hps-segment` is registered like the other tools; the auth hook is unchanged and denies it to a
tenant credential. Details: `docs/TENANTS.md` "Segments", `docs/CLUSTER-CONFIG.md`.

## Old carried trees and manifests are pruned (2026-11-30)

`hps-resources/packages/cnh/` gained a tree tarball and a manifest with every publish and every carry-in, and nothing removed
them (about 70 trees and 60 manifests, 350 MB, on the lab after three weeks). Every publish, full and code-only, now ends with a
prune of that directory, and `hps-cnh-publish --prune [--keep N] [--days D] [--dry-run]` runs it by hand (`--no-prune` skips the
automatic one). Kept: the manifest `latest` names and its trees, the newest 5 manifests by modification time and their trees,
everything younger than 7 days, any tree a kept manifest lists, the image archives and their `.sha256`, an unreadable manifest
(left alone, with a note) and any name it does not recognise. Only files directly in that directory named exactly
`manifest-<64 hex>.json` or `hps-system-<16 hex>.tar.gz` are ever removed; a symlink is never followed or removed, and the pins,
starter sets and images a manifest lists are never touched. The publish prints one `prune:` line before `MANIFEST`; an event
line records what was removed; a prune that fails is logged at warning and never fails the publish. A container host being in
the middle of a fetch is not recorded on the boot server, so the 7-day age rule is the only guard for that.

## The carry-in also carries ctrl-exec (2026-11-30)

`hps-node carry-in <cnh>` now carries the ctrl-exec release this boot server serves along with the hps-system tree, so
the inner boot server on a container host upgrades its ctrl-exec itself at the restart the carry-in already does (its
bring-up installs a served `ctrl-exec-latest.tar.gz` newer than what it holds, and never downgrades). The code-only
manifest (`hps-cnh-publish --code-only --with-ctrl-exec`) lists the tree and `packages/ctrl-exec/ctrl-exec-latest.tar.gz`
under the same name and with the same entry a full publish gives it (the file the `latest` link names, a regular file on
the container host); the api-plugins `.deb` is not carried, since bring-up does not use it to upgrade. It is on by default
in the verb; `--no-ctrl-exec` carries the tree alone, and the publish tool's option is off unless given. Nothing else on the
container host's disk is touched (extended byte-for-byte test); a tarball the container host already holds is not fetched.
The result names the version carried (read from the tarball) and, after the restart and the answer, the version the
running container reports (`cnh-ips-show` now asks it `ctrl-exec-dispatcher --version` through `podman exec`, read as data
and validated as X.Y.Z): `upgraded=yes` only when both were read. A container host without that answer reports
`ctrl_exec=unchecked` and nothing is claimed; a container that answers with an older version than carried fails the verb.
The event lines now name who ran it from the caller name ctrl-exec gives (`HPS::Event::acting_user`), for the record only.

## A tenant's remote legs use the storage network (2026-11-30)

The remote legs HPS makes for a tenant's mirrored disk were reached on the provisioning network: a managed leg
had no portal, so the export and the compute host's login used the disk host's registry address. A cluster with
storage networks now uses the disk host's address on a storage network (the host part of its provisioning address inside
`network_storage_vlan<N>_subnet`, as `hps-node net-up` gives it; the copy at position i takes storage network i in VLAN
order), the same address for the export and for the login, written on the leg as `portal` by the tenant define so that
create, resume, start and destroy agree and a later change of the configuration does not move a created mirror. A cluster
with no storage network keeps the registry address. If the address cannot be worked out, `hps-tenant-admin set` refuses with
the reason and a tenant define fails with the generic line; there is no fall back to the provisioning network. `show`
and `list` print the address of each copy (`copies`). An existing export of the leg's iqn on another address is refused.
See docs/TENANTS.md "Placement".

## The boot server uses the ctrl-exec executor when the image has it (2026-11-30)

hps-container's image gains `gcc`, `libc6-dev` and `libcap-dev`, so `install.sh --agent` of the ctrl-exec 0.14.9 tarball
builds `ctrl-exec-executor`. HPS now uses it when the binary exists and changes nothing when it does not: `agent.conf`
gets `executor_socket`, supervisord runs `program:ctrl-exec-executor` (started before the agent), its log lines are audit
lines, and bring-up logs whether the `ips-admin` profile is applied. Unproven until a rebuilt image runs on a real boot
server. See docs/OPERATOR.md "The local agent" and "Gaps".

## Tenant logins through the operator API (2026-11-30)

A full operator can issue, list and revoke logins that are bound to a tenant through the operator API, so a nested boot
server (where `hps-operator` is not reachable) can get tenant logins without root. `hps-tenant-login-issue <tenant>
<name>` is a new `ips-admin` script allowlisted `output=confidential` (ctrl-exec returns the login file and stores and
logs none of it); `hps-tenant-admin login-list [<tenant>]` and `login-revoke <tenant> <name>` are ordinary. They call
`HPS::Operator` through the new `HPS::TenantLogin`, which fences them: a login always has a tenant and the tenant has an
allocation; only tenant-bound logins are listed or revoked, and revoke needs the exact tenant (an unknown name, a full
operator's name and another tenant's login give one answer). `hps-operator` stays root-only; a tenant credential is
denied all of it by the hook. The issuer is recorded (event line and stored `by`, from `HPS::Event::acting_user`), never
as an authorisation. The plain `hps-tenant-admin` wrapper now takes only its verbs first and refuses `login-issue`.
`HPS::Operator::credential_text` replaces the file text of `hps-operator issue` (output unchanged). See docs/TENANTS.md,
docs/OPERATOR.md and docs/SECURITY.md.

## Bring-up upgrades ctrl-exec when the tarball is newer (2026-11-30)

A restarted boot server container kept its ctrl-exec binaries, so a newer `packages/ctrl-exec/ctrl-exec-latest.tar.gz`
was never installed (the lab stayed on 0.14.7 until the tarball's `install.sh` was run by hand). `ce_dispatcher_bring_up`
and `ce_ips_agent_bring_up` now compare the installed dispatcher and agent version with the tarball's (read without
installing: the `ctrl-exec-X.Y.Z/` directory name, confirmed by `VERSION`) and, when the tarball is newer, install the
dispatcher and API, or the agent, with one log line giving from and to. Equal or older is left alone (no downgrade); an
unreadable version is one warning; a failed install is an error and bring-up carries on with what is installed. It runs
before supervisord starts the programs. See docs/OPERATOR.md "Upgrading ctrl-exec".

## ctrl-exec 0.14.9: maintenance counts and the caller's name (2026-11-30)

HPS uses what ctrl-exec 0.14.9 adds and works unchanged with 0.14.7 and 0.14.8 (the minimum stays
0.14.7). `hps-ctrl-exec-maintain` reads the new fields of `maintain --json`: the pass line gains the agents
renewed, the renewal failures and the dispatcher certificate rotation (`pass ok (5/5 agents pinged, 2 renewed, 0
renewal failures, dispatcher certificate rotated)`; expired, retired and purged counts when not zero), and a renewal
failure or a rotation error makes it a warning that names up to five of the agents and gives the error as plain
text. Without the fields the line is as before. The auth hook prints `caller=<operator name>` on an allow for an
operator call (full or tenant), nothing else on stdout and nothing on a deny; root on the unix socket and `ced` name
no caller. The tools record that name, through `HPS::Event::caller_name` and `acting_user` (`ENVEXEC_CALLER_NAME`
first, then the old `SUDO_USER`, `USER`, fixed word): workload `by`, tenant allocation `set_by`, `hps-issues`
filed and resolved by, `hps-onboard accept-move`, the job queue, `hps-tenant` log lines and the `ips-admin` syslog
lines. The name is a record, never an authorisation. See docs/LOGGING.md "ctrl-exec maintenance",
docs/OPERATOR.md and docs/SECURITY.md.

## Code-only carry-in to an inner boot server: hps-node carry-in (2026-11-30)

`hps-node carry-in <cnh-host> [--dry-run] [--no-restart] [--wait SECONDS] [--image REF --iface NAME [--address CIDR]]`
takes the current hps-system tree of an IPS into the inner boot server that runs on a container host of the same
cluster, restarts it and says what it checked, without a pin or a node image (29 November 2026: 3.4 GB went to `s1`
beside one changed file). `hps-cnh-publish --code-only` writes a manifest that lists the tarball alone; `cnh-ips-bootstrap`
takes it as it is and, as for every manifest, leaves every file it does not list (pins, packages, images, starter sets,
state) where it is. `cnh-ips-run` now records its image, interface and address in `/var/lib/hps-ips/ips-run.args`;
the new node scripts `cnh-ips-restart` (stop and start with the record, then ask the new container which tree it
sees) and `cnh-ips-show` (read-only report) are in the `node-cnh` image only, so a CNH built before this change needs
a new pin and a reboot, or the three run options once (the verb then uses `cnh-ips-run`, and the container's tree is
reported `unchecked`). The result is `CARRY-IN ok <cnh> manifest=<sha256> files=<n> fetched=<n> restarted=yes|no` or a
failure line naming the step and what a retry does; two event lines (kind `node`) name who, which CNH and the manifest.
The ips-admin gate learns one thing: the value after `--image` may hold `/`. This is the code-only form for a CNH the
outer IPS can reach; the export to media and the import on an isolated host (plan step 18, with the container image and
the bootstrap OS image in the manifest) is not built. See docs/CONTAINER-HOST.md "Carrying new code to an inner boot
server".

## Tenant stop --force, hps-workload forget, refusal log level (2026-11-30)

`hps-tenant <tenant> stop <workload> --force` and `restart ... --force` pass `--force` to the stop of the
tenant's own workload (same ownership check; `--force` on any other verb is a usage error); the ips-admin gate
and the auth hook already pass the option. `hps-workload forget <name> [--dry-run] [--json]` removes a stored
definition that has no workload behind it and releases its DHCP reservations; it is refused when a record exists or
there is no definition, and a tenant credential cannot run it. A refusal of a tenant's own request is logged at
notice (hps-tenant, and the node steps `hps-workload` runs for it), a failure stays at error. See docs/TENANTS.md
and docs/WORKLOADS.md.

## A tenant's disks are mirrored at the hypervisor (2026-11-30)

The allocation of a tenant now says where the copies of its disks go:
`hps-tenant-admin set ... --host H --disk-host A --disk-host B` gives every disk the tenant defines
through its credential two legs, one on each disk host, in the form an operator writes for a
two-leg disk, so the guest sees one ordinary, already mirrored disk. A disk host that is the compute
host is a local leg in its pool; any other is a remote leg, so a thin compute host (TYPE TCH, no pool)
with two storage hosts has two remote legs and a converged host with one other disk host has a local
and a remote leg. One disk host, or `--single-copy` alone (the compute host), needs `--single-copy`,
the operator's explicit choice of one copy; a single copy as a remote leg is refused. `set` with neither,
or with two disk hosts and `--single-copy`, is refused, and a tenant define under an allocation stored
before the choice existed is refused with a reason that names what to set; no stored allocation is read as
either. The legs are checked by the rules `define` applies to an operator's disk, and every disk host
must have a pool recorded (`storage_pool` or `storage_state`). `hps-tenant-admin show` and `list` and
`hps-workload capacity` (text and `--json`) state per tenant mirrored across A and B, single copy on A,
or not chosen. Disk use keeps counting every leg on its own pool, so a mirrored tenant's disk use
doubles. A tenant sees no leg, host or pool. The remote legs need no operator step: each carries
`"managed": true` (written by the tenant define, never accepted from a tenant), `create` makes its zvol
on the disk host and exports it to the compute host's initiator before the mirror and the VM (four steps
for two remote legs), and `destroy` removes them. A remote leg without the mark is left as before. See
docs/TENANTS.md "Placement".

## Repeated refusals raise a warning (2026-11-30)

The auth hook's refusals are filed in the audit log at level info, so nine
refusals in a few seconds raised nothing. `hps-issue-watch` now counts them
(`HPS::RefusalWatch`): 5 refusals of one operator (or, with no operator named,
one source address) within 10 minutes raise one `HPS-ALERT pri=warning kind=auth`
event naming the operator or source, the tenant, the count and the scripts asked
for, shown by `hps-log events` and `hps-log attention`. One alert per operator
per 10 minutes at most. The boot server's DENY lines are also copied by rsyslog
to `ips/hps-auth-hook/<date>.log` for the watcher. Takes effect at the next boot
server start. See docs/LOGGING.md "Repeated refusals".

## Tenant scope: allocation, capacity and define through the credential (2026-11-30)

- **Added** the allocation of a tenant: `hps-tenant-admin set|show|list|unset`, stored as the cluster key
  `tenant_allocation_<tenant>` (memory, vcpus, disk, workloads, the networks the tenant may attach to and the
  compute host its own workloads go to). `unset` is refused while the tenant owns a workload.
- **Added** the allocation held at `hps-workload define` (and `--replace`, which counts the replaced definition
  out) and at `set --tenant`: exceeding a figure, or a network outside the list, is refused (3) with the figure,
  the limit, the use and the request. A tenant with no allocation is not held for an operator. Disk is counted per
  leg, as the cluster spends it.
- **Added** `hps-workload capacity [--json]`: per compute host and in total the guest memory and vcpus, per storage
  pool the size and what the disks commit, per tenant the allocation and use. Committed comes from the stored
  definitions; limits come from the nodes. A host or pool that cannot be read is named and the exit status is 1.
- **Added** a refusal at every `define` for memory that does not fit the guest memory of the compute host (until now
  only `hps-node resources` reported it).
- **Added** `create`, `destroy` and `show-definition` to `hps-tenant`, and `define` through the new
  `hps-tenant-define` (the definition is the run's input). A tenant's definition is held to an allow list; no host,
  pool, path, priority, class, boot server or limit can be named, and HPS places the disks on the compute host the
  allocation names. Names are global: a name that is taken is "not available", whoever has it.
- **Changed** the auth hook: a tenant credential may run `hps-tenant` and `hps-tenant-define`, both only with its own
  tenant as the first argument. `hps-tenant-admin` stays closed to it.

## The auth hook's refusals can be read through hps-log (2026-11-30)

Seven of the hook's refusal reasons held the word "credential". `hps-log`
withholds a line that holds a secret name, so an operator saw each of those
refusals as `[redacted]` at level info and could not tell why a call was
refused, or by whom. Seen on the lab with the first tenant login: nine
refusals, nine withheld lines. The reasons are reworded ("unknown or revoked
operator", "a tenant operator runs only hps-tenant, not <script>"), and
`t/329-hook-deny-readable.t` checks every reason in the hook against the same
rule `hps-log` applies.

## Tenant scope: an owner label, a tenant credential and `hps-tenant` (2026-11-30)

- **Added** the owner label of a workload: an optional top-level `tenant` in the definition (`^[a-z][a-z0-9-]{0,31}$`,
  validated at `define`), copied to the record at `create`. `hps-workload set <name> --tenant <T>` writes it to the
  definition and the record, `--tenant ''` removes it. `list` has a `TENANT` column and `--tenant T` filter, and
  `list --json` and `status` (text and `--json`) show the tenant.
- **Added** the tenant credential: `hps-operator issue <name> --tenant <T>`. The tenant is kept in the keysafe record
  beside the digest; the hook's `hps-operators` file gains an optional third field. A two-field line stays a full
  operator. `hps-operator list` shows the tenant, `export` keeps it, and the credential file prints a `tenant =` line.
- **Added** the auth hook rule for a tenant credential: `api` and a ping of the IPS agent as for any operator, and
  `run` only for `hps-tenant` with the credential's tenant as the first element of `ENVEXEC_ARGS_JSON`, decoded as
  JSON (an array of strings only). Everything else is denied with code 3 and a `DENY` line naming operator and tenant.
  A malformed third field, an unreadable file and a missing `perl` deny.
- **Added** `bin/hps-tenant` and its `ips-admin` wrapper: `<tenant> list|status|start|stop|restart [<workload>]`
  on the workloads whose tenant is exactly the one named. A workload of another tenant, of none, or that does not
  exist gets the same refusal and exit 3. `start` and `stop` run `hps-workload`; `restart` is stop, then start.
- **Added** `docs/TENANTS.md`, the reference of the HPS and tenant contract and of what is built. Tests in
  `t/327-workload-tenant.t`, `t/328-hps-tenant.t`, `t/190-operator.t`, `t/191-hps-op.t` and
  `scripts/tests/test_p3_343_auth_hook_tenant.bats`; docs `docs/OPERATOR.md`, `docs/WORKLOADS.md`, `docs/SECURITY.md`.

## ctrl-exec maintenance reports what the adoption step did (2026-11-30)

- **Added** a summary event after `hps-ctrl-exec-maintain` has asked nodes to adopt staged certificates: nodes asked,
  accepted, skipped as not permitted and failed, and whether the boot server's own agent was restarted. It is
  `state=ok` unless a node call or the restart failed, then a `state=failed` warning. A pass with nothing staged logs
  no extra line. The pass line is unchanged: `maintain --json` reports no renewal or rotation counts, so none are
  shown. Tests in `t/325-ctrl-exec-maintain.t`; docs `docs/LOGGING.md`.

## ctrl-exec certificate lifetimes are set by cluster keys (2026-11-29)

- **Added** the optional cluster keys `ctrl_exec_cert_days`, `ctrl_exec_cert_renewal_days` and
  `ctrl_exec_cert_overlap_days` (whole days 1 to 3650, empty by default). `ce_cert_lifetimes_apply`, called from
  `ce_api_bring_up` at boot server start and before the services start, writes `cert_days`, `cert_renewal_days` and
  `cert_overlap_days` to `ctrl-exec.conf` once each, after a `# HPS: cluster key <name>` comment, replaces its earlier
  value, and removes the line when the key is unset, so ctrl-exec's own defaults apply as before. A line written by hand
  without the comment is left alone with one warning; an invalid value writes nothing and logs one warning naming the
  key. The values take effect at the next boot server start. Tests in `scripts/tests/test_cert_lifetime_keys.bats` and `t/326-cert-lifetime-keys.t`;
  docs `docs/LOGGING.md`, `docs/CLUSTER-CONFIG.md`, `docs/REGISTRY-KEYS.md`.

## The nodes adopt a renewed certificate (2026-11-29)

- **Added** the node action `agent-cert-adopt` (`node-manager/nixos-26/scripts/agent-cert-adopt`, no arguments, in the
  bundle allowlist and in `nix/modules/hps-ctrl-exec.nix`). It runs `ctrl-exec-agent cert-staged`: when nothing is
  staged it says so and exits 0, otherwise it schedules a restart of the node's agent a few seconds later (a transient
  timer on NixOS, as `svc_restart_later` does; on Alpine a request to `hps-refresh-watch`, which restarts the agent in
  the init namespace, because the executor's private mount namespace cannot). The agent promotes the staged certificate
  at that start. Starter nodes and Alpine nodes had no timer, so a renewed certificate waited for the next boot.
- **Added** to `bin/hps-ctrl-exec-maintain`: after each pass and the boot server's own check, `ping --json` of the
  registered agents (the reply carries `staged`; `maintain --json` does not) and `agent-cert-adopt` on each agent that
  reports one. One event per node asked, one warning per node where the request failed, nothing when none is staged; a
  node without the action is skipped without a line. A failure changes neither the loop nor the status of `once`.
- A node needs the new bundle (`bundle-refresh`, no reboot) for the action; an Alpine node booted before it also needs a
  reboot for the new `hps-refresh-watch`. A pinned image has the action once it is rebuilt.
- **Changed** `docs/BUNDLE.md`, `docs/LOGGING.md` "ctrl-exec maintenance" and ADR 0003 (amendment 2026-11-29).

## The boot server's agent adopts a renewed certificate (2026-11-29)

- **Added** to `bin/hps-ctrl-exec-maintain`: after each pass, in `once` and in `loop`, `ctrl-exec-agent cert-staged` is
  run, and when it exits 0 the supervised agent is restarted (`supervisorctl restart ctrl-exec-agent`, which runs
  `promote-cert` first) and one event says a staged certificate was adopted. A renewed certificate was staged by the
  agent and then waited for the next start of the boot server. A failed restart is one warning and changes neither the
  loop nor the status of `once`. A restart leaves running scripts to finish. The environment variables
  `CTRL_EXEC_AGENT` and `HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL` name the two commands for tests.
- **Changed** `docs/adr/0003-ctrl-exec-agent-packaging.md` to say what is true: it stated that HPS schedules a periodic
  agent restart on Alpine nodes, and none exists. `docs/LOGGING.md` "ctrl-exec maintenance".

## The boot server runs ctrl-exec's maintenance pass (2026-11-29)

- **Added** `bin/hps-ctrl-exec-maintain` and the supervisor program `hps-ctrl-exec-maintain`. `loop` waits 300 s after
  start, then runs `ctrl-exec-dispatcher maintain` as root every 14400 s (4 hours); `once` is one pass and exits with
  its status. Nothing ran the pass before, so agent certificates were never renewed and ctrl-exec never purged its
  run store. A failing pass logs one line with the exit status and the failed phases and the loop carries on.
  `docs/LOGGING.md` "ctrl-exec maintenance".

## The image builder builds only what it is told to build (2026-11-29)

- **Removed** the flake's `default` package (it pointed at `audit`), so a bare `nix build` has nothing to build, and
  the default profile list of `nix/build.sh` (`audit node-cnh node-builder`). Owner ruling 29 Nov 2026: it should only
  build when it has explicit details of what to build. The images (`audit`, `node-cnh`, `node-builder`) are unchanged,
  and so is the use of the audit image.
- **Changed** `nix/build.sh`, `builder-build`, `repo-update`, `hps-builder-run --mode build|update`, `hps-repo build`
  and `hps-repo update` to refuse a call with no `--profiles` (usage, exit 2) and to say which images exist; the
  profile names are images or packages (`pkg-<attr>`, `out-<attr>`). `hps-builder-run --mode update` no longer reads
  the default list out of `build.sh`. A caller that built the three images by leaving `--profiles` out now says
  `--profiles "audit node-cnh node-builder"`. The flake change is unevaluated: this host has no Nix, so
  `nix flake check` has to be run on the builder. Tests in `scripts/tests/test_p1_40_build_sh.bats`,
  `test_p3_202_builder_scripts.bats`, `test_p3_204_repo_scripts.bats` and `t/205-repo.t`; docs `docs/BUILDER.md`,
  `docs/REPOSITORY.md`.

## The seed HPS composes for a guest points the time service at the boot server (2026-11-29)

- **Added** the cloud-init `ntp:` block to the seed that `create` composes for a `boot: disk` VM that has none (the seed
  made of `access.ssh_keys`): `pools: []` and `servers: ["<ip>"]`, the IPS address (`network_dhcp_ip`) of each network of
  the VM whose `cidr` holds it. Owner ruling 28 Nov. A guest on networks the boot server has no address on gets no
  `ntp:` block, and a seed the definition gives a VM is not altered. The servers written are kept in the VM's record
  (`seed_ntp`) and `status` compares with them, so a record made before reads `as written` and a stored definition loads
  as it did. No new definition field, so nothing new is validated. Tests in `t/230-workload-ssh-keys.t`; docs
  `docs/WORKLOADS.md`.

## Starter nodes name the boot server as their only time source (2026-11-29)

- **Fixed** a stock-starter node looking up `0.nixos.pool.ntp.org` to `3.nixos.pool.ntp.org` in its first minute (seen in
  the air-gapped run). The image's own `timesyncd.conf` names the pool, and `NTP=` entries add up across files, so the
  drop-in that `lib/hps-time` wrote (`NTP=<ips>`) left the pool in the list. The drop-in now reads `NTP=` (clears the
  list), `NTP=<ips>`, `FallbackNTP=` (cleared). The clock step also runs first in `init` for every host, right after the
  OS compatibility step, instead of inside the storage and compute role step after a registry lookup: a host of any
  other type had no clock step at all. What remains before it: the image's own `systemd-timesyncd`, which starts in
  sysinit with the pool servers and cannot be changed without a new image. The Alpine adapter already starts busybox
  `ntpd -N -p <ips>` only and has no pool. `network_time_upstream` is unchanged. Tests in
  `scripts/tests/test_p1_91_hps_time.bats` and `scripts/tests/test_p3_266_node_role.bats`; docs `docs/BUNDLE.md`.

## A node powered off on purpose is not unreachable (2026-11-29)

- **Added** the host key `powered_off_at` (epoch). `hps-node power-off` writes it after the storage is down and before
  the node is told, and removes it again when the power-off fails. `hps-monitor` does not call a host carrying it (a
  named `--host` is still called) and logs it `state=STOPPED powered off on purpose at <time> (hps-node power-off); not
  checked`, as it logs the host of a stopped workload. No `unreachable` issue opens for it, and the existing
  `unreachable` resolve rule on a STOPPED line resolves an open one. The key is removed when the node next
  network-boots (the boot handler that writes `last_boot_at`) and when it pairs. `hps-onboard show` prints "Powered off
  on purpose" (and `--json` carries `powered_off_at`). The workload-level stop of a nested node is not seen by the inner
  boot server, so only the verb counts. Tests in `t/324-monitor-powered-off.t` and `t/93-node-poweroff.t`; docs
  `docs/MONITORING.md`, `docs/ISSUES.md`, `docs/REGISTRY-KEYS.md`.

## Assign refuses a profile whose image the pin lacks (2026-11-29)

- **Changed** `hps-onboard assign` to refuse (exit 3, kind refused) a profile whose image the named pin does not hold,
  in the words `repin` and `boot-mode --pinned` already use: "Pin P has no node-converged image, which host profile
  CONVERGED boots; give a pin that holds it". Step 7 removed the node-role image profiles from new pins, so a
  `CONVERGED` or `DEFAULT` host assigned to a new pin would have failed at its first boot. Nothing is written when it
  refuses. The profile `STARTER`, a profile outside the image map and a pin directory that does not exist yet are
  unaffected, as before. Tests in `t/323-onboard-assign-image.t`; docs `docs/QUICKREF.md`.

## Verify reports a short read (2026-11-29)

- **Fixed** file hashing that could not tell a short read from a wrong file: `Digest::SHA::addfile` ignores a read error,
  and once a publish hash (28 Nov) matched nothing for a file whose content was right. The new `HPS::FileHash` counts
  the bytes hashed and compares them with the file's size taken before and after. On a size or hash mismatch it hashes
  once more; when the second pass agrees with the expected hash the file passes and a warning names the file, both
  hashes and both byte counts; otherwise it fails with the file, the expected and found hashes, the bytes hashed and the
  file size. There is no silent retry. Used by `hps-pins verify` (artefacts and layers), `hps-starter verify` and the
  starter sync, and `hps-cnh-publish`. Tests in `t/322-file-hash.t`; docs `docs/DEVELOPER.md`.

## Run records are kept seven days (2026-11-29)

- **Added** the cluster key `run_records_keep_days` (whole days 1 to 3650, or 0 to keep for ever; default 7, owner
  ruling 29 Nov 2026) and a retention rule for the ctrl-exec dispatcher's run records, one JSON file per node call in
  `/srv/ctrl-exec/state/runs`. Nothing pruned them: the lab held 305,822 files (3.5 GB) after 20 days. `hps-log-rotate`
  deletes the plain `<id>.json` files of that directory whose modification time is older than the key, on its daily
  rotating pass (no new timer or daemon), through the new `HPS::RunRecords`. It never follows a symlink, never enters a
  subdirectory and never removes the directory. One event line says how many were removed and how many remain; none is
  logged when none was removed. A value outside the range is reported and 7 is used. The lock files in
  `ctrl-exec/state/locks` are not touched. Tests in `t/321-run-records.t`; docs `docs/LOGGING.md`,
  `docs/CLUSTER-CONFIG.md`, `docs/REGISTRY-KEYS.md`.

## A resolve line for a key with no open issue no longer dies (2026-11-29)

- **Fixed** `hps-issue-watch` dying on every resolve line (and settled resolve) whose key had no open issue: "Too few
  arguments for subroutine 'HPS::IssueWatch::_resolved' (got 1; expected 2)". A bare `return` gives an empty list in
  list context, and `HPS::Issues::resolve_key` returns nothing when no issue is open; the commit that replaced
  `return undef` with a bare `return` left the two call sites passing that result straight to a sub with a signature.
  Both now say `scalar`. A resolve line for such a key is a quiet no-op and `on_resolve` is not called. A scan of every
  caller of the roughly 90 subs changed that way found no other call site in `lib/perl`, `bin` or `http` in list
  context; four test assertions that passed such a result straight to `is()` or `ok()` now say `scalar`.

## A time limit on a starter node's first fetch (2026-11-29)

- **Fixed** the fetch of the node bootstrap script on a stock-starter node's kernel command line, which had no time
  limit: a connection that died after the request was sent held the boot for about ten minutes before the retry. The
  fetch now has `--connect-timeout 10 --max-time 60`; the 60 retries stay. It takes effect at a node's next network
  boot. Seen twice in a cold start on a nested cluster (pairing request 693 s after the boot script).

## Autostart waits for the host's net-up (2026-11-29)

- **Fixed** the autostart of a compute host after pairing, which could run before the host's `net-up` job had finished
  and fail with `net-vxlan-ensure` refusing the start (the transit address was not on the host yet); the guest then
  waited for a later autostart run. Owner ruling: autostart after pairing is ordered behind the node's network job on
  every host, as it already was behind `storage-up` on a storage host.
- **Added** the argument `--after-net-job <id>` to the job kind `workload-autostart` (both validators) and to
  `hps-workload autostart`. The pairing hook names the `net-up` job it queued; the runner holds the autostart until that
  job and the named `storage-up` have run, and the verb starts nothing unless each exited 0 (new outcome `net-not-up`,
  exit 1, a warning event naming the job; checked before the storage-up). Without a queued `net-up` (not a NixOS
  `SCH` or `TCH` host, or the job could not be queued) the autostart is queued as before. The autostart jobs queued by
  the retry on storage arrival, and the retry job itself, do not name a net-up job. Tests in
  `t/294-workload-autostart-cli.t`, `t/295-jobs-autostart.t`, `t/296-workload-autostart.t`,
  `scripts/tests/test_p3_304_autostart_hook.bats`; docs `docs/WORKLOADS.md`.

## Autostart retried when a storage host arrives (2026-11-29)

- **Added** the job kind `workload-autostart-retry <mac> --after-job <id>` and the verb `hps-workload autostart-retry
  <storage host> --after-job <id> [--dry-run] [--json]`. The pairing hook queues the job behind a storage host's
  `storage-up`; when that storage-up has exited 0, the verb queues `workload-autostart` for every other paired host with
  a guest recorded running that has an iSCSI disk leg on the arriving storage host. Before, a mirror guest refused for a
  missing leg stayed stopped until a person started it. The mirror refusal is unchanged and `--peer-gone` is never
  passed; a guest recorded stopped is not counted. A host whose latest boot (`last_boot_at`) is newer than its pairing
  (`ctrl_exec_paired_at`) is skipped as booting and logged; its own pairing runs its autostart. A host with no
  `last_boot_at` is retried when paired. The autostart jobs the retry queues carry the new flag `--on-storage-arrival`
  (`hps-workload autostart`, job kind `workload-autostart`, both validators); such a run pings the host once and skips
  a host that does not answer as a whole (no start attempt, alert or issue, exit 0, one info event), because a power-off
  leaves the pairing time in the registry and a host still booting cannot be told from a paired one by it. The ordinary
  autostart is unchanged. Tests also in `t/296-workload-autostart.t`, `t/295-jobs-autostart.t`,
  `scripts/tests/test_p3_304_autostart_hook.bats`. Test `t/312-workload-autostart-retry.t`; docs `docs/WORKLOADS.md`,
  `docs/SECURITY.md`.

## Features page brought up to the tree (2026-11-28)

- **Documented** in `docs/FEATURES.md`: how an attempt to reach outside is seen (`hps-log dns --outside`, `hps-node
  capture`) and that a stock Debian guest image asks public time servers by itself (Air-gapped operation); the issues
  opened for an unreachable host, a failed pairing and disk usage (Monitoring); the throughput limit of a disk changed
  with `hps-workload set --disk-mbps` (Quotas). New entries: Guest access keys (implemented for a disk-booted VM) and
  Software bill of materials (partial: the flake lock and the starter package lists only).

## Air-gapped test: an operator verb for net-capture (2026-11-28)

- **Added** `hps-node capture <host> <interface> <seconds> [dhcp|all] [--json]`: the node script `net-capture` (a bounded,
  read-only tcpdump summary of one bridge, bridge port or VLAN interface: 1 to 120 seconds, at most 200 header lines)
  reached through the operator API, so a sampled capture on a guest's tap needs no shell on the node. The interface,
  seconds and filter are checked on the IPS as the node script checks them; a line that may carry a secret shows as
  `[redacted]`. The node script and its allowlist are unchanged. Test `t/311-node-capture.t`; docs `docs/QUICKREF.md`,
  `docs/OPERATOR.md`.

## Air-gapped test: a read of the DNS query log (2026-11-28)

- **Added** `hps-log dns [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--outside] [--json]`: the lines of
  `ips/dnsmasq/<date>.log` (every query dnsmasq receives and its answer), read-only, redacted as the other views, open to
  the operator API (`ips-admin-exec` lists `dns`). `--outside` keeps only the lines about a name outside the cluster's own
  domain, so an attempt to reach outside by name is visible without a shell on the boot server. Query logging was already
  on (`log-queries`), so no cluster key is added and nothing that exists changes behaviour. Tests `t/310-hps-log-dns.t`
  and `scripts/tests/test_p3_206_hps_log_wiring.bats`; docs `docs/LOGGING.md`, `docs/QUICKREF.md`, `docs/OPERATOR.md`.

## Step 7 stage C: docs and comments follow the retired profiles (2026-11-28)

- **Documented** that the converged and base images are no longer built and that a record naming `CONVERGED` or `DEFAULT`
  still boots the pin it holds: `docs/BUNDLE.md` (the opening, the table of what the converged image did and where the
  starter does it, the AppArmor check), `docs/STARTER.md` (the way back and the refusal for a pin without the image),
  `docs/CONFINEMENT.md`, `docs/MONITORING.md`, `docs/OPENSVC.md`, `docs/CLUSTER-CONFIG.md`, `docs/STORAGE-FAULTS.md`,
  `docs/CONTAINER-HOST.md`, `docs/IPXE.md`, `docs/OPERATOR.md` and the compute line of `docs/FEATURES.md`. Comments in
  `node-manager/bundle/role`, `lib/starter/nixos.packages` and `hps-iscsi-name.sh` no longer name the deleted modules
  (comment lines only; no script changes behaviour).

## Step 7 stage C: a move to a pin without the host's image is refused (2026-11-28)

- **Changed** `hps-onboard repin` and `hps-onboard boot-mode --pinned`: the pin must hold the image the host's profile
  boots (`CONVERGED` node-converged, `CONTAINER_HOST` node-cnh, `BUILDER` node-builder, `DEFAULT` node-base). A pin built
  after the node-role profiles left the build holds only audit, node-cnh and node-builder, and a `CONVERGED` or `DEFAULT`
  host moved to it would have failed at its next boot. The move is refused (exit 3, nothing written) and names the missing
  image. A host profile outside the four is not checked.
- **Kept** `CONVERGED` and `DEFAULT` as host profiles: `nixos_image_profile` and the way back of `boot-mode --pinned` read
  them, because a record (a host on a pin, or the `boot_mode_previous` of a host on the starter) may still name them and an
  already-built pin still holds their images. `hps-onboard show` and `list`, `hps-pins list` and `verify`, and the boot script
  of such a host are unchanged. Tests: `t/309-node-role-records.t`, `test_p3_340_node_role_pins_still_boot.bats`.

## Step 7 stage C: the second pin pruner is removed (2026-11-28)

- **Removed** `scripts/nixos-prune-pins.sh` and its test file `test_p2_12_nixos_prune_pins.bats` (the one test of
  `test_p3_197_firmware_layer.bats` that ran it went with the Nix batch). It kept `latest`, `system_pin`,
  `system_pin_previous` and the cluster default, and did not read `boot_mode_previous`, so it could remove the pin a host
  goes back to. `hps-pins prune` (also the `pins-prune` job) does the same work and protects every way back. Nothing in
  the tree runs the script.

## Step 7 stage C: the Nix profiles only node-role pins used are removed (2026-11-28)

- **Removed** the four Nix profile modules `nix/modules/profiles/converged.nix`, `storage.nix`, `compute.nix` and
  `compute-apparmor.nix`, the flake outputs `node-converged` and `node-base`, and `node-converged` and `node-base` from the
  default profile list of `nix/build.sh`. A build now makes `audit`, `node-cnh` and `node-builder`. The flake's `default`
  package is `audit`. The storage and compute roles run on the stock starter; the node bundle does what those modules did.
- **Changed** the flake check `apparmor-profiles`: it parses the plain files under `node-manager/apparmor/` with the
  `@@NAME@@` marks filled in with store paths (the text `compute-apparmor.nix` used to read), so it no longer needs the
  deleted module. `nix/modules/hps-monitor.nix` loses its storage and compute branches (`check_zpool`, `check_zpool_io`,
  `check_vms`, `zpool_cap`); no image built from the tree has those roles, and the node bundle writes those checks itself.
- **Removed** three test files that tested only the deleted modules (`test_p3_02_compute_profile`,
  `test_p2_36_storage_profile`, `test_p3_315_no_libvirt_guests`); the tests that read the modules now read the node bundle
  role or the kept modules.
- **Kept** the boot path unchanged: a host recorded with `HOST_PROFILE` `CONVERGED` or `DEFAULT` still boots the
  `node-converged` or `node-base` image of a pin that holds it. Removing a profile from the build removes nothing from a pin
  already built.
- The Nix edits are not evaluated here (no Nix on the development host); one build on the builder confirms them.

## hps-node journal hides key-like text (2026-11-28)

- **Changed** `hps-node journal`: every line it prints, in text and in `--json`, now passes the redaction `hps-log` applies
  (`HPS::Log::is_secret`: a secret-like word, a PEM marker, an operator token or 64 hex digits), and a line it hides prints
  as `[redacted]`. The rule is applied on the IPS, so it holds whatever image runs `node-journal`. `--json` gains `redacted`,
  the count of lines hidden. The verb stays open to any unit name. `docs/LOGGING.md`, "Redaction".

## Workload documentation: where a guest's address comes from (2026-11-28)

- **Documented** that HPS takes a guest's address from the DHCP lease only and reads no console line for it, and that the
  seed made of the keys alone prints no `HPS-READY` line, so the address of such a guest is the `address` line of
  `hps-workload status`. No code change. `docs/WORKLOADS.md`, "Access keys".

## Workload definitions: the keys-only seed sets the guest's hostname (2026-11-28)

- **Changed** the seed `create` composes from `access.ssh_keys` alone: its `meta_data` is now `instance-id: <vm>` and
  `local-hostname: <vm>`, the same two lines `vm-seed-write` writes for a seed with no `meta_data`, so the guest's
  hostname is the VM's name instead of the image's (`localhost` on the Debian image). Only a first `create` and a
  `create --resume` that has not yet written the seed use it; the record of a seed written this way carries
  `seed_named`. A workload that exists is not changed, and `status` compares a seed written without the mark with the
  instance-id only form, so it still reads `as written`. `docs/WORKLOADS.md`, "Access keys".

## Workload definitions: keys alone give a disk-booted guest a seed (2026-11-28)

- **Added** a seed made of `access.ssh_keys` alone for a `boot: disk` VM whose definition has none. `create` composes
  `#cloud-config` with only the `ssh_authorized_keys` list (the image's default login user) and `meta_data` of
  `instance-id: <vm>` only, so the guest keeps its image's hostname and network, and writes it with the existing
  `vm-seed-write` step right after `vm-image-write`, with the same record marks as a seeded VM (`seed_sha256`,
  `seed_keys`), so `status` compares it as `as written` or `changed since create`. `vm-seed-write` writes into the image's
  own filesystem, so `vm-define` needs nothing for it. It applies at the first `create` of a workload and at a
  `create --resume` of a create that planned it (the record carries `seed_planned` for the VM). A workload that exists
  already is not changed: a record from before has none of the marks, and `status`, `start`, `stop`, `report`,
  `autostart` and a `create --resume` of it do what they did, whatever the definition says now. A `boot: network` VM still
  gets a note only, a definition without keys is unchanged, and a seed with its own `users:` list is refused at `define`
  as before. `define` prints a note for each VM that gets such a seed. `docs/WORKLOADS.md`, "Access keys". Item F34 of
  step 10 of the plan.

## hps-onboard accept-move (2026-11-28)

- **Added** `hps-onboard accept-move <mac> [--dry-run] [--json]`: releases the way back of a host that has been seen to
  work. Nothing removed `boot_mode_previous` (only a switch back with `boot-mode --pinned`) or `system_pin_previous`, so a
  pin those records name could never be freed and `hps-pins delete` refused it for good. The verb removes both records,
  logs one `HPS-EVENT` line (kind `node`, the host as subject, the user the tool runs as, what was released), and prints
  for each pin the records named whether it has a reference left. It deletes no pin; `hps-pins delete` stays a separate
  step. It refuses (exit 3, nothing written, the failing fields named) a host with neither record, a host that boots a
  pinned image and carries `boot_mode_previous` (no move in effect), a record with no readable date, and a host that has
  not booted and paired since the switch: the switch time is the `at` of `boot_mode_previous` (or `repinned_at` when only
  `system_pin_previous` exists) and the host must show `last_boot_at` and `ctrl_exec_paired_at` after it and `init_ok`
  true with an `init_result` after it. `--dry-run` runs the same checks and writes nothing. `boot-mode --pinned` on a host
  without the record says there is no previous record to return to. Open through the operator API like the other
  `hps-onboard` verbs. `docs/STARTER.md`, "Accepting the move". Step 7 of the plan, stage B and "What is not decided".

## Workload definitions: access.ssh_keys reaches the guest's cloud-init seed (2026-11-28)

- **Fixed** `access.ssh_keys` of a workload definition being checked and then read by nothing, so a definition with keys
  and a seed gave a guest the keys never reached. `create` now merges the keys into the top-level `ssh_authorized_keys`
  list of each seed's `user_data` (the image's default user), after the keys it already lists and without repeating one,
  before the seed goes to `vm-seed-write` on stdin. A definition without the field composes the same seed bytes as
  before. `define` checks each key as one OpenSSH public key line of a known type (no options field, private key or
  second line) and refuses a bad one naming the workload and the key index without repeating the value, and refuses a seed
  the keys cannot be merged into (not `#cloud-config`, a `users:` list, a list that is not a block of plain lines). It
  prints a note for a VM the keys cannot reach (network boot, no seed). The seed applies at first boot only: a key added
  to the definition of an existing workload shows in `status` as a changed seed and reaches a guest at its next create;
  HPS does not re-run cloud-init. `docs/WORKLOADS.md`, "Access keys". Item F34 of step 10 of the plan, wiring half.

## hps-metrics: the summary line names the check behind the state (2026-11-28)

- **Fixed** `hps-metrics last` printing a host as `UNKNOWN compound 72%` without saying which check is unknown. The first
  line of a host whose worst state is WARNING, CRITICAL or UNKNOWN now names the checks in that state
  (`UNKNOWN [osvc_hb] compound 72%`); `--json` and the exit codes are unchanged. `hps-metrics` takes no check name, so the
  "unknown check name" exit code the brief for this item described does not apply: the audit's finding was the
  unnamed check. Item 1.3 of the non-functional report, third of four. The fourth, `delete` and `unset` in
  `http/api/api.sh` `handle_registry_action` answering success with the registry's status discarded, is held back by the
  owner and is still open.

## hps-op: a failed call and a missing result have their own exit codes (2026-11-28)

- **Fixed** `hps-op` answering exit 1 for a call that failed (client not run, API unreachable, token refused) and for a
  reply with no result, the same 1 a tool returns for its own failure. A failed call now exits 70 and a reply with no
  result, or a result without a usable exit status, exits 71; the tool's own status still passes through unchanged, as
  do 0 and 2. `--json` follows the same codes and still prints the reply. `scripts/lab-op` and `scripts/s1-op` only
  exec `hps-op`, so they pass the new codes on; a caller of them that tests for exactly 1 sees 70 or 71 for a
  failed call. Item 1.3 of the non-functional report, second of four.

## hps-node power-off: its own exit code when the state is not confirmed (2026-11-28)

- **Fixed** `hps-node power-off` answering exit 0 for a node it had asked to stop but whose power state it could not
  confirm (no BMC driver: `hps-bmc` missing, or exit 5). That is now exit 7 with the message that the state is not
  confirmed; exit 0 is only a node the BMC reported Off. The other codes keep their meaning (1 failed, 2 usage, 4 not
  found, 6 forced off after the grace time). Item 1.3 of the non-functional report, first of four.

## Gate: every test file is executable (2026-11-28)

- **Fixed** the execute bit of the 24 Perl test files under `t/` that lacked it (the bats files already had it). The runners
  pass files by name, so they ran either way; the owner rule is that a test file is executable. A new test pins both
  directories. The browser tests, `prove -j` and a gate time line, the other parts of that audit item, are not part of this
  change: the browser tests live in another repository and the gate script is the owner's.

## Gate: the sixteen shellcheck errors of the storage network fragment (2026-11-28)

- **Fixed** the 16 error-severity shellcheck findings (SC2168, `local` outside a function) of
  `scripts/cluster-config.d/050-set-storage-network.sh`. The fragment is sourced by `run_cluster_configuration` in
  `cli/cluster-configure.sh`, a function, so its `local` and `return` are valid; a directive in the file says so, with the
  reason. The script's behaviour is unchanged. A new test pins every fragment of `cluster-config.d` at shellcheck error
  severity clean.

## API: the log_message action defines the function it calls (2026-11-28)

- **Fixed** `http/api/api.sh`: the action `log_message` called `log_from_host`, which no file defined (it has been so since the
  first version of `api.sh`, commit `d0eb964`), so every such request stopped the handler. The action is reachable (lighttpd
  serves `/api/api.sh`, and `n_remote_log` of the legacy `n_api_client.sh` posts to it), and the same request on
  `boot_manager.sh` (`cmd=log_message`) is the live path, so the function is defined, not the action removed.
  `log_from_host <mac> <function> <message> [level]` is in `lib/functions.d/host-functions.sh`: the three texts go through
  `host_log_message_normalise` (a line break, `%` or `\` cannot start a log line of its own), and one line
  `[<mac>] [<function>] <message>` is written through `hps_log` at info, or error, warn or debug. The action's reply is
  unchanged. No registry write is involved.

## Documents: QUICKREF lists hps-workload report and autostart (2026-11-28)

- **Fixed** `docs/QUICKREF.md`: the two verbs were in the usage text and in `docs/WORKLOADS.md` and missing from the quick
  reference. No code changed.

## Workloads: a disk's throughput limit can be changed without destroying the workload (2026-11-28)

- **Added** `hps-workload set <name> [--vm <vm>] [--disk <disk>] [--disk-mbps <n|derived>] [--disk-iops <n|none>]`. It writes
  `mbps_max` (1 to 999999 MiB/s) or `iops_max` (1 to 99999999) of one disk into the stored definition, checked as `define`
  checks it. `derived` removes an explicit `mbps_max` and puts in its place the figure `define` would derive now (none when no
  pool write figure is measured, and the verb says so); `none` removes `iops_max`. `--vm` and `--disk` may be left out when
  there is only one. The verb passes the `ips-admin` argument gate unchanged.
- **Changed** the start of a shut-off guest: it re-defines the guest in place (`vm-define --replace`, the recorded MACs) when
  the disk limits in the definition differ from the ones it was defined with, as it does for `boot_nic`; the record keeps the
  new `vm-define` arguments. A running guest keeps its limits until it is shut off and started, and the verb says so; nothing
  is applied live. A lost guest is re-defined with the new limits, and an edit of the definition that is not a limit still
  refuses that re-define.

## Storage: the pool write figure includes the flush (2026-11-28)

- **Changed** the zvol write test of `storage-io-measure` (the pool figure `storage_pool_write_mbps`, set by `hps-storage create`
  and `hps-storage <host> measure`): the 256 MiB write now ends with `conv=fsync`, so the clock stops after the data has been
  flushed to the pool. The data was already 256 MiB of random data prepared in RAM beforehand (`/dev/urandom` into a tmpfs
  file; the figure never used zeros, and the 256 MiB are all different, so the pool's compression has nothing to remove), so the
  data is unchanged. What the 28 November comparison with a guest showed (a guest wrote zeros at 483 MiB/s and random data at
  65 MiB/s with a flush) is a flush effect on top of the compression effect: a direct write to a zvol returns once ZFS holds
  the data in memory, and the host figure of 262 MiB/s was taken without a flush. The 4 KiB synchronous writes were already
  `dsync`.
- **Added** the host key `storage_pool_write_method` (`random-fsync`; `random-direct` for a figure from a node script that does
  not report a method) and the line `IOMETHOD <method>` of `storage-io-measure`. `docs/REGISTRY-KEYS.md` is regenerated.
- **Fixed** the summary of `hps-storage <host> measure`: it printed the registry's figures, so a new pool write figure stood
  beside the raw-disk write and fsync figures of the create. It now prints this run's figures (disk read, pool write, the zvol's
  fsync median and largest) and the figures held from the create under their own heading.
- A host measured again shows a lower pool write figure. Limits already in a definition are unchanged; limits that
  `hps-workload define` derives for workloads defined afterwards (`tenant_write_fraction`, `image_write_fraction` of the figure)
  follow the new figure. How `fill_limits` derives them is not changed (`docs/WORKLOADS.md`, `docs/CLUSTER-CONFIG.md`).
- Not yet measured on a host; `hps-storage <host> measure` on sch-001 is the check.

## Starter: a spare port with no address yet never takes one (2026-11-28)

- **Changed** the other-NICs step of the node bundle (`net_others_off` in the NixOS adapter): before it waits for the boot NIC
  to hold an address (up to 45 s), it now sets aside every spare port that holds no IPv4 address yet, naming it in the
  NetworkManager conf.d file of this boot, disconnecting it and setting its link down. A lease such a port was still asking
  for is not taken during the wait. A spare port that already holds an address is set aside after the wait, as before (it may
  hold the only address on the node). The boot NIC, bridges and the before and after reports are unchanged. The conf.d file is
  written twice, the second time with every spare port; both writes reload NetworkManager.
- **Window that remains**: from the moment the stock starter's NetworkManager starts until the bundle's first step runs, every
  port with a carrier asks for an address. No kernel word closes it: the stock initrd has no network daemon, `ip=`, `BOOTIF`
  and `ifname=` are read by nothing in it, and NetworkManager reads no kernel word in the running system. A lease taken in
  that window is shown by `report before:` (a foreign address, router, DNS server or domain) and removed by the step. The
  Alpine bundle runs `udhcpc` on the boot interface only and its adapter is unchanged; what the stock Alpine initramfs does
  with other ports is not measured.
- Not yet shown on a node; the three-NIC miniature is the check: no `ACK` to the spare port's MAC from the foreign server
  after the step has started.

## Documents: the Alpine statements follow the 17 November trial (2026-11-28)

- **Fixed** `docs/BUNDLE.md` "Local packages (built)": it said an Alpine node with the four local packages was "expected to
  pair", with the proof left to the trial, and that the `libvirt-apparmor` set was "unverified until a real build". The nested
  Alpine trial of 17 November 2026 showed the packages built, nodes installing them, pairing and answering `node-facts`,
  and a guest running confined under AppArmor in enforce mode. The page states that.
- **Fixed** `docs/STARTER.md` "What works" had no line for Alpine. It has one, with its limit: shown on nested nodes, not on
  a physical machine.
- **Fixed** `docs/STARTER.md` "What a starter node needs" and `docs/FEATURES.md` gave the 840 MiB of the feasibility check
  alone for Alpine; both now also give the 1,167 to 1,262 MiB the trial measured with the roles, ZFS and a guest running.
  `docs/FEATURES.md` "OS coverage" names the nested limit.
- No code changed. The entry "Alpine on the stock starter (2026-11-16)" below is history and stands as written; its last
  line (the Alpine builds are missing and a node cannot pair until they are added) is superseded by the entries dated
  2026-11-17 and by this one.

## Starter: addresses, routes and resolver of a node can be read (2026-11-28)

- **Added** two boot notes to the other-NICs step of the node bundle (`net_others_off` in the NixOS adapter): `report
  before:` just before any port is set aside and `report after:` at the end of the step. Each is one line with the IPv4
  addresses of every physical NIC (and the boot bridge), the IPv4 default routes (`ip -4 route show default`) and the DNS
  servers and search domains of the node's resolver (`/etc/resolv.conf`, or `resolvectl` behind the stub of systemd-resolved).
  A tool that is missing is reported as `unknown` and never fails the step. Reason: the 28 November test of a spare port on a
  foreign LAN with its own DHCP server could not show whether the foreign router, DNS server or domain were applied during
  the window before the port was set aside, or remained after it.
- **Added** two sections to the node script `net-status` (so to `hps-node net-status`): `routes` (the IPv4 default routes and
  the IPv4 routes of each physical port that is not a bridge member) and `resolver` (DNS servers and search domains). They come
  after the three existing sections, which are unchanged. No new verb, no new allowlist entry, no new package; a node picks
  the notes up with the bundle at its next boot or refresh and the sections with the bundle's scripts.
- Not yet shown on a node; the three-NIC miniature is the check.

## Starter: the last lines of a shutdown reach the IPS (2026-11-28)

- **Fixed** the log forwarder of the starter node bundle (`lib/hps-log-journal`) dropping the last lines of a power-off. The
  shutdown unit already stops before the network and the forwarder (`After=` NetworkManager, network.target,
  `hps-log-journal.service`), but the forwarder's own stop signalled `journalctl`, `jq` and the sender together, so lines that
  were in the journal and not yet read were lost: on sch-001 the starter's log ended at "exporting pool lab", the pinned image's
  (rsyslog, which drains its queue on stop) went on to "done: storage quiesced". The script now takes the stop itself: it reads
  on for a second, ends `journalctl`, closes the pipe and exits when the sender has written what it holds. The unit has
  `KillMode=mixed` (the stop signals the script only) and `TimeoutStopSec=15` (an IPS that does not answer cannot hold the
  power-off). Pinned images unchanged. The send waits at most 15 s at power-off; no new reboot, no new package.

- **Added** the per-VM definition field `boot_nic` (with `"boot": "network"` only; a NIC number as an index into `nets`,
  0 for the first entry, as `hps-workload reserve` numbers NICs; it must name an existing NIC), `vm-define --boot-nic <n>`
  and `hps-workload set <name> [--vm <vm>] --boot-nic <n|none>` (stored definition only, `--dry-run` honoured, open through
  the operator API). `vm-define` renders `<boot order='1'/>` inside that NIC and `<boot order='2'/>` in the first disk, in place
  of the OS-level `<boot dev=.../>` list (libvirt refuses both together). Reason: no verb could make a node boot from its
  second NIC, so the `dhcp-follow` path had only run against stubs.
- **Changed** `hps-workload start`: a guest that is defined and shut off is re-defined in place (`vm-define --replace`, the
  recorded MACs kept) when the stored `boot_nic` differs from the one it was defined with, which the record's `define`
  arguments say (a re-define updates them). Before this, `start` re-defined a guest only when its compute host no longer had
  it. The comparison of the record with the definition ignores `--boot-nic`, so setting it never refuses a re-define. A
  running guest is left alone and keeps its order until it is shut off and started.
- Nothing changes for a guest without the field that was never defined with it: no `--boot-nic` argument, no extra step,
  the domain XML and the spec hash are byte for byte what they were (the option joins the XML only when given). `create` and
  `start` first ask the node script whether it knows `--boot-nic` (a call that defines nothing) and refuse naming the cause when
  it does not. `vm-define` is a node script: a pinned node needs a new image pin before `--boot-nic` works on it; a starter
  node gets it with the bundle. Not yet shown on a node.

## boot_console: one serial console, the named port (2026-11-27)

- **Fixed** the kernel line that `boot_console` produces. The kernel has one serial console and it follows the first
  `console=ttyS` word, not the last. With `boot_console=ttyS0` the starter line was `console=tty0 console=ttyS1,115200n8
  console=ttyS0,115200n8`, which left /dev/console and the serial getty on `ttyS1`, a port a one-port VM does not have
  (the node's journal showed `Started Serial Getty on ttyS1` looping and no `ttyS0` getty). With a port named, the starter
  line now carries exactly `console=tty0 console=<port>,115200n8`, and a pinned line has the image's own `console=ttyS` words
  taken out and the port added last, so it too has one serial console. With the key unset both lines are byte for byte what
  they were (the DL360 has no key). The earlier entry below, which says the later console wins, is superseded by this one.
  Unproven on a node: one starter boot with the key set is the check (`Started Serial Getty on ttyS0`, no `ttyS1` getty,
  the console log shows init's output).

## hps-onboard reservations (2026-11-27)

- **Added** `hps-onboard reservations [--json]`: read only, the DHCP reservations the boot server generated
  (`services/dhcp_addresses`). Per host: name, address, the MAC that holds the reservation (`host_reserved_mac`'s rule: the
  MAC it last booted from when that is one of its recorded MACs, else its host key), its other recorded MACs (which get pool
  addresses), and whether the file on disk agrees with the registry (`ok`, `differs`, `missing`, `no-file`, `no-address`), so
  a stale file is visible. Exit 1 when a line differs or is missing. It regenerates and reloads nothing. Open through the
  operator API like the other `hps-onboard` verbs. Reason: a rehearsal could not verify which MAC of a host held its
  reservation.

## Issues: who opened one is kept (2026-11-27)

- **Fixed** `by` of `HPS::Issues::open_issue` was accepted and dropped: `HPS::Workload::Autostart::open_issue` passed it
  and the issue register never read it, while a resolution keeps its `by`. A new issue now records `opened_by`
  (cleaned like other text); a repeat sighting keeps the first opener. `hps-issues show` prints it after the opened time
  (`opened    <time> by <who>`), `hps-issues open` records `operator <who>`, and the autostart and guest-watch issues
  record `hps-workload autostart` and `hps-guestwatch`. `--json` and the stored record carry the new `opened_by` key;
  an issue opened before this has none.

## Perl validators: end of string, not "before a final newline" (2026-11-27)

- **Fixed** the pattern that checks the host key `boot_bridge` (`^br-[a-z0-9-]{1,12}$` in `HPS::Onboard`): in Perl `$`
  also matches before a final newline, so `br-prov` plus a newline passed and was stored. It is `\z` now. The bash checks
  of the same key (`nixos-boot-functions.sh`, the node's `role` and `hps-net.sh`) are `[[ =~ ]]`, where `$` is the end of
  the string, and were right. The same slip is fixed in the other Perl checks that take an operator's text:
  `HPS::Registry::normalise_mac` (a MAC plus a newline was accepted and used as a host directory name), the profile,
  OS, pin and network name checks of `hps-onboard assign`, `repin` and `boot-mode`, and in `HPS::BMC` the outlet, address,
  power-device target, console seconds and condition key, `hps-bmc console --seconds`, `hps-osvc`'s host and
  `hps-storage`'s verb check.

## log_message: the text is cut and cleaned (2026-11-27)

- **Fixed** `cmd=log_message` on the boot server: the text had no length limit, and a caller could write log lines of its
  own: `hps_log` decodes `%XX` and `\n` itself, so an encoded newline (`%0a`, or `%250a` after the CGI decode) became a real
  line break and the text after it a forged line. The message and the function name now go through
  `host_log_message_normalise` (the rule of `host_progress_normalise`): a line break becomes ` | `, every character outside
  printable ASCII, and `%` and `\`, becomes `?`, and the text is cut to 1000 characters (the function name to 40;
  `HPS_LOG_MESSAGE_MAX` overrides the first). An ordinary message is unchanged. A message that carried a literal `%` or `\`
  now shows `?` in its place.

## hps-onboard unset-key (2026-11-27)

- **Added** `hps-onboard unset-key <mac> --host-key NAME [--host-key ...] [--dry-run] [--json]`: removes a host key again.
  Nothing removed a key `set-key` had written (`boot_console` stuck on a test node). It takes the names `set-key` may set
  (`boot_bridge`, `boot_console`) and no others, as NAME only (a `NAME=VALUE` is refused, so a mistyped `set-key` is never
  read as a removal; an empty value for `set-key` is still refused). A key the host does not have is reported as not set
  (exit 0); an unknown host is exit 4, a key outside the list exit 2. `--dry-run` prints what would be removed and
  writes nothing. Open through the operator API like the other `hps-onboard` verbs. The node needs a reboot, as after `set-key`.

## hps-iscsi-test: work directory under TMPDIR (2026-11-27)

- **Fixed** a flaky test, and made the script's scratch directory follow `TMPDIR`. `test_p2_74` test 16 looked for any
  `/tmp/hps-iscsi-test-*` on the whole host, so any other run of the script at that moment (another gate, a real test of
  a target) failed it. The script now uses `${TMPDIR:-/tmp}/hps-iscsi-test-<pid>` (no change when `TMPDIR` is unset) and
  the test looks only in its own directory.

## Job queue: submission order within one second (2026-11-27)

- **Fixed** the order of jobs queued in the same second. The job file name `<epoch>-<pid>-<id>.json` carried whole seconds,
  so two jobs of one second tied and fell back to the random id, and the runner took them in no fixed order (about one
  pair in twenty came out reversed; `test_p3_199` test 7 failed from it). The epoch is now nanoseconds, from the bash
  `hps_job_submit` and from `HPS::Jobs::submit` on the real clock (never repeated within a process), so the name order is
  the submission order. Files already in a queue with the old seconds naming still match, sort before any new file, and
  are taken as before; an injected test clock keeps whole seconds.

- **Added** `hps-node confinement <host> [--json]`: the operator check that no guest on a host runs unconfined, through the
  existing read-only node script `vm-confinement-report` (open through the operator API; pinned and starter nodes). A guest is
  confined when its QEMU AppArmor label is a profile in mode enforce; `unconfined` and anything unreadable ("unknown") count as
  not confined. Exit 0 all confined or no guest, 3 at least one not (named), 1 the node call or the report failed (never read as
  confined), 2 usage, 4 not found. Nothing is written. `hps-workload report` is unchanged.

## hps-node journal (2026-11-27)

- **Added** `hps-node journal <host> <unit> [--lines N] [--json]`: one unit's journal of this boot on a host, through
  the existing read-only node script `node-journal` (open through the operator API). The unit is checked on the IPS as
  the node script checks it (1 to 64 characters of `[A-Za-z0-9@:_.-]`, not starting with `-`), `--lines` is the
  node script's own 1 to 500, nothing is written. The node script has no unit allowlist. Reason: `libvirt-guests.service`
  on a starter node could not be read with any operator verb.

## net-up on the stock starter (2026-11-27)

- **Fixed** `net-up` on a starter node: `net-vlan-address` called `networkctl reload`, and the starter runs
  NetworkManager, not systemd-networkd, so every storage and transit VLAN failed (and with them the VXLAN and
  client networks). With NetworkManager active and networkd not, the script now makes a NetworkManager vlan
  profile `hps-vlan-<sub>` (static address, MTU) and brings it up; with networkd running, or no manager known, it
  is unchanged. `net-vxlan-ensure` sets its bridge and VXLAN link unmanaged for NetworkManager when it runs.
  No image change: the scripts are delivered by the bundle. Not yet shown on a real starter boot.

## Two NICs on one segment: the reservation follows the booted port (2026-11-27)

- **Changed** `dhcp_addresses`: one line per host for ONE MAC, the one the host last network-booted from
  (`boot_mac_last`; the host key MAC while none is recorded). The host's other MACs keep resolving to the host
  but are answered from the pool. Before, every MAC was on the line, so a node with two NICs on one segment was
  offered its address twice, lost it on the boot NIC to address conflict detection, and dnsmasq disabled the
  reservation for ten minutes: the starter on the nested `s1` nodes never paired.
- **Added** the root job `dhcp-follow <host mac> <previous reserved mac>` (fast lane) and `bin/hps-dhcp-follow`:
  when a network boot comes from another recorded MAC, the iPXE init handler records it, queues the job and waits
  for it (bounded, 20 s) before the boot goes on; the job sends the previous port's DHCPRELEASE
  (`HPS::DhcpRelease`) and regenerates the DHCP and DNS files and reloads dnsmasq through the existing program
  (`scripts/hps-forget-hook.sh dns-dhcp`). An ordinary boot changes and reloads nothing. `boot_mac_last` is only
  written for a MAC the host records.
- **Changed** the starter's `other NICs` step: it waits (45 s) for an IPv4 address on the boot NIC before it sets any
  other NIC aside, and if there is none it leaves them and fails the step, reporting what each NIC holds.
  New progress phase `note` (`boot note: <step>: <text>`).
- **Changed** the node's progress reporting: a report that fails is said on the console and journal, giving up is
  said, tries continue every 30 s, and the first one that gets through is followed by `reports: resumed, N lost`.

## Guests wait for their boot server (2026-11-27)

- **Added** the VM field `boot_server` (a workload name, or `workload/vm`; `boot: network` only; never the VM
  itself) and `hps-workload set <name> [--vm <vm>] --boot-server <workload[/vm]|none>` (`workload:vm` is the same
  for the operator API, which passes no "/"). Autostart starts the guests with no boot_server first (the boot servers among them), then
  the guests that boot from another guest, grouped by boot server (a chain in dependency order, a cycle never),
  and starts a dependent only once the boot server is ready, waiting once per boot server per run up to the cluster key
  `boot_server_wait_seconds` (default 600). A boot server that does not become ready leaves its dependents
  not started, each with a `guest-not-running` issue naming it, and the exit status of a failed guest. `hps-workload
  start` of such a VM waits for the boot server instead of this IPS's own boot services (refuses, exit 3, naming it).
  Cause: after a restart of `sch-001` the six nodes of the nested cluster `s1` were started with no wait on the
  inner IPS and all stayed in the firmware shell.
- **Added** the node script `cnh-ips-status` (container host image; read-only): hps-ips.service active, UDP 67 and
  69 bound on the inner address, the HTTP boot path answering. On an image without it the check falls back to
  the guest running for `boot_server_settle_seconds` (default 90); a new image pin and a restart of the container
  host are needed for the full check.

## A starter boot can be seen (2026-11-27)

- **Added** the host key `boot_console` (`hps-onboard assign --host-key` and `set-key`; `ttyS0` to `ttyS3`, strict
  pattern, checked at set time and again when the boot line is made): the serial port that carries `/dev/console` of
  a netboot. The starter line ends its `console=` list with `ttyS1` (the DL360's iLO port), a port a VM does not
  have, so init's output went nowhere that `hps-workload console` reads. With `boot_console=ttyS0` the starter line
  is `console=tty0 console=ttyS1,115200n8 console=ttyS0,115200n8`; a pinned line gets the port added after the
  image's own. With the key unset both lines are byte for byte what they were.
- **Added** early boot progress from the bundle's init to the IPS: `cmd=host_init_progress` (known host, POST, 4 KiB
  cap, every string cut and reduced to safe characters) logs each step's start and end (`boot progress: <step> start`,
  `ok (<n>s)`, `FAILED rc=<n> (<n>s): <last lines>`) and, once, each NIC's name, MAC, state and IPv4 addresses
  (`boot network: ...`), so `hps-log ips --grep $MAC` shows how far a starter boot got, with no console at all. It
  stores nothing, sends nothing secret, tries for four seconds at most per request and stops after two failures, so
  it cannot slow or fail the boot.
- Both parts are made on the IPS (the kernel line, the bootstrap script and the bundle are built per request), so they
  reach a starter node at its next boot with no image rebuild. Tests: `t/299-boot-console-key.t`,
  `test_p3_306_boot_console_key.bats`, `test_p3_307_boot_progress_intake.bats`, `test_p3_308_init_progress.bats`.

## A flag a verb ignores is refused (2026-11-27)

- **Fixed** `hps-onboard repin $MAC --pin $PIN --dry-run` applied the repin: `--dry-run` was parsed for every verb
  and honoured by three. A verb that does not implement an option now refuses it with exit 2 and
  `hps-onboard $VERB: --dry-run is not supported by this verb; nothing was changed`, before anything is read or
  written. This covers `--dry-run`, `--force` and the options of other verbs (`--pin`, `--os`, `--attach`,
  `--to-latest`, `--starter`, `--pinned`, `--type`, `--profile`, `--storage`, `--host-key`). `forget`, `prune-agents`
  and `boot-mode` behave as before.
- **Added** `hps-onboard repin --dry-run [--json]`: runs every check, prints the host, the old and new pin and each
  key it would change (`system_pin`, `system_pin_previous`, `repinned_at`), writes nothing and calls no node.
- **Fixed** `hps-pins delete $PIN --dry-run` and `latest --dry-run` deleted or moved for real; `--dry-run` and
  `--keep-previous` are now for `prune` only and `--all` for `verify` only. `hps-cluster-config sysadmin-key add`
  and `remove` wrote with `--dry-run`; `--dry-run` is now for `set` and `apply`, `--config-base` for `sysadmin-key`
  and `--allow-empty` for `sysadmin-key remove`. Each refuses with exit 2 and changes nothing.
- Surveyed and already correct: `hps-workload`, `hps-storage`, `hps-node`, `hps-osvc`, `hps-log-rotate`, `hps-bmc`
  (each refuses or honours its options per verb), and `hps-repo`, `hps-starter`, `hps-cnh-publish`, `hps-monitor`,
  `hps-issues` (no `--dry-run` or `--force`). Test: `t/298-dry-run-refusal.t`.

## Starter for a nested IPS with no upstream (2026-11-27)

- **Added** `hps-cnh-publish --starter OS/VERSION` (repeatable): the manifest also carries the parent's synced
  starter (`starter/<os>/<version>/`) and its package repository (`packages/<os>/<version>/`), the files each
  `manifest.json` records and the `manifest.json` itself, last. It is refused (exit 3) unless the parent's own
  `hps-starter verify` of both is clean. Without the option the manifest is unchanged.
- **Changed** `cnh-ips-bootstrap` accepts `srv/hps-resources/starter/<os>/<version>/<file>` (same sha256, traversal
  and subtree checks as before) and fetches a set's `manifest.json` only when every file before it arrived, so
  the inner IPS's `hps-starter verify` passes after the bootstrap and never sees a half set called complete.
- **Added** the ips-admin tool `hps-starter`, open for `list` and `verify` only (`hps-op --cred FILE hps-starter
  verify nixos --release 26.05`); not `sync` or `add-local`. `docs/STARTER.md` "A nested IPS with no upstream".

## Guests start again after a host restart (2026-11-27)

- **Added** `hps-workload autostart <host> [--after-job <id>] [--dry-run] [--json]` (`docs/WORKLOADS.md` "Guests after a
  host restart"): starts each guest the workload records say is running on a compute host whose node state is not
  running, through `start` itself (a guest the host lost is re-defined first). Nodes and storage providers first, then
  class 1 to 4. It never starts a guest recorded `stopped` or `suspended`, nothing on a host with the `drain` mark, and
  nothing when the cluster key is off. One guest failing does not stop the rest.
- **Added** the pairing hook queues the job `workload-autostart <mac> [--after-job <id>]` for every host that pairs (the
  role is no sign that a host has no guests), behind its `storage-up`: no guest starts unless that job finished with exit 0, and `hps-jobs` holds the autostart
  back until the storage-up it names has run. Until now a restarted host kept its guests "recorded running ... shut off"
  until each was started by hand.
- **Added** VM flag `provides_network` (definition and record, default false) and a place for it in the autostart order: nodes and
  storage providers, then network providers (routers), then class 1 to 4. A router declared in its definition is started before
  the ordinary guests; an existing workload needs the flag in its definition (docs/WORKLOADS.md).
- **Added** `hps-workload set <name> [--vm <vm>] [--provides-network on|off] [--priority 1-5]`: marks a router and sets a VM's
  priority in the stored definition of an existing workload (define --replace refuses while it exists), checked as define
  checks it, nothing on a node touched; the record's `provides_network` follows. `provides_network` takes effect at the next
  autostart, `priority` at the VM's next `vm-start`.
- **Added** cluster key `workload_autostart` (`on`, the default, or `off`).
- **Added** issue kind `guest-not-running` (`docs/ISSUES.md`): a warning, key workload and VM, opened when autostart could
  not start a guest and by the new guest watch (`HPS::GuestWatch`, in `hps-issue-watch`) when a guest recorded running is
  not in the newest `vms` sample of its reachable host, 5 minutes after it was first missing. It resolves when the guest is
  seen running or is no longer recorded running. The watch works with `workload_autostart` off.
- **Changed** the job allowlist has a sixteenth kind, `workload-autostart` (Perl and Bash validators, `docs/SECURITY.md`).

## DHCP guard (2026-11-26)

- **Added** `hps-dhcp-guard` (supervisor program, `probe`, `status`, `loop`; `docs/DHCP-GUARD.md`): a probe every
  `dhcp_guard_interval_seconds` (default 60) looks for another DHCP server on the provisioning network, which can
  answer a node's boot request before the IPS does. It opens a `warning` issue (`dhcp-foreign-server`) naming the
  server's address and MAC, and resolves it after 3 clean probes. A probe that cannot run, 3 times in a row, opens
  `dhcp-guard-blind`. The guard only reports: it changes nothing in dnsmasq.
- **Added** cluster keys `dhcp_guard` (`report`, the default, or `off`), `dhcp_guard_interval_seconds` and
  `dhcp_guard_allow`.
- **Changed** the generated `dnsmasq.conf` ignores the probe's MAC (`dhcp-host=02:48:50:53:00:01,ignore`).

## Power-off order and the init result (2026-11-18)

- **Fixed** guests were killed by systemd, not stopped by `hps-shutdown-storage`: a libvirt machine scope is
  `After=` `libvirtd.service`, `virtqemud.service` and `machine.slice` only (the starter has no
  `libvirt-guests.service`), nothing ordered it against the unit, and systemd SIGKILLs a scope the moment it
  stops, so the scopes died in the second the unit's stop began and `vm-stop` found every guest off. The bundle
  now writes a drop-in for the prefix `machine-.scope` (`Before=hps-shutdown-storage.service`: a scope that
  starts before the unit stops after it); the unit is also `After=systemd-machined.service` and writes to the
  console. The pinned image's nix module has the same drop-in.
- **Fixed** `hps-storage <host> destroy <pool>` said "pool is busy" on a starter node: an action runs in a mount
  namespace of its own and the images dataset is mounted in PID 1's; `storage-pool-destroy` exports from PID 1's
  namespace. `hps-shutdown-storage` tries a busy export three times and logs what holds the pool.
- **Added** a starter boot reports its init result to the IPS as the pinned images do (`host_init_result`: ok,
  or the failed step names), with the bundle id, OS and release: `hps-onboard list --all` (INIT, LAST INIT) and
  `show` (Last boot) now follow starter boots.

## Starter network hardening (2026-11-17)

- **Fixed** a starter host could keep a lease, routes and DNS from a NIC other than its boot NIC: the stock
  starter's NetworkManager puts DHCP on every cabled Ethernet port at start, and the bundle set the others
  unmanaged only after the boot bridge was up, and only for a host with `boot_bridge`. The first step of
  `init` now sets every physical Ethernet NIC but the boot NIC (`hps.mac`) aside for every starter host: a
  NetworkManager conf.d file for this boot (it holds across a NetworkManager restart and a re-plug), the
  device disconnected, its addresses and routes flushed, its link down, then a read-back that the default
  route is via the boot NIC or its bridge (a default route a foreign NIC had taken is removed and logged).
  No kernel word is added: the stock initrd has no network daemon to read one. Alpine is unchanged (it runs no
  network manager; `udhcpc` only on the interface that reaches the IPS).
- **Fixed** `net-bridge-ensure` assumed systemd-networkd on every node: on the NetworkManager starter it wrote
  Unmanaged files nothing reads, said `left to systemd-networkd` of a bridge NetworkManager made, and called
  `networkctl reload`, which logged a failure. It now asks the init system which manager runs and says so:
  networkd active is unchanged; NetworkManager active gets a conf.d section of this boot for the bridges and
  VLAN devices it makes (reloaded before the first is made, plus `managed no` at once) and no networkctl; neither
  active writes the networkd files for a later networkd and reloads nothing.
- **Fixed** a failed `net-bridge-ensure` at boot was logged as `exited N (continuing)` and not counted, so `init`
  reported success with a network missing. It is now a failed role step like the others (the boot goes on, `init`
  ends 1 with `a role step failed: bridges`, the IPS log has it). And a refusal on one network no longer stops the
  rest: each network is checked and built on its own, every failure is named, the exit is 3 or 1.
- **Fixed** the starter's `hps-shutdown-storage` unit was ordered After= systemd-networkd and systemd-resolved but
  not NetworkManager, so at power-off the starter's network could be torn down before the unit's stop (iSCSI
  logouts, the report to the IPS) ran. It is now After= `NetworkManager.service` and `network.target` too (After=
  means stopped before at shutdown). The pinned image's unit is unchanged: its network manager is networkd and
  resolved, which it already lists.

## Healer retries, storage-up, AppArmor reads (2026-11-17)

- **Fixed** an issue that went to needs-human only because a host was away is tried again when the host
  is back: the healer records why it escalated (`heal.cause`, `away` or `refusal`); an `away` issue gets
  its attempts again, once, when the storage-up of a host holding one of its legs finishes or when its own
  host pairs again, with the cause in the trail. A refusal (`DIVERGED`, no workload record, an operator's
  pause) is never retried automatically. Seen 17 Nov: issue 20261117-016 stayed stuck for 17 minutes after
  the nodes were back.
- **Changed** the guest abstraction `node-manager/apparmor/libvirt-qemu` allows read of
  `/sys/devices/virtual/block/*/queue/discard_granularity` and `.../zoned` (was `block/md*`), so a guest
  whose disk is a zvol no longer logs two AppArmor denials at every start; md devices are covered by the
  same glob, the Alpine translation passes the lines unchanged. Only those two files, read only.
- **Fixed** the 17 Nov case after the retry above: `hps-workload start` or `resume` that worked now tells the
  healer its mirrors are assembled, which retries the `away` issues that name them (or the guest) once and makes
  open mirror-leg issues of them due at once; and a mirror the node does not know for a VM the workload records as
  not running (stopped, suspended, defined, creating) no longer escalates to needs-human urgent: it stays open,
  uncounted, until the guest is started.
- **Fixed** `hps-storage <host> up` racing the pairing hook's storage-up (or the healer's export): the node
  script `iscsi-export` now treats `already exists in configFS` for the very object it was creating as
  success when listing shows the object as wanted, and a wildcard portal that is already gone as removed;
  every other failure is still an error. Seen 17 Nov: a manual `up` exited 1 with `This NetworkPortal
  already exists in configFS` although the export had been made.
## Headless QEMU for the NixOS compute role (2026-11-17)

- **Changed** the NixOS `TCH` role installs `qemu-headless` (a local package, store path in
  `lib/starter/nixos.packages`) instead of the stock `qemu-host-cpu-only`; the stock QEMU
  leaves the package list. To be measured on a nested node before it stays.

## The NixOS starter carries the boot bridge and the pinned console set (2026-11-17)

: A starter host with `boot_bridge` gets `hps.bridge=` on its kernel line and the bundle's first step
  (`role_boot_bridge`) puts the boot NIC under that bridge through NetworkManager, keeping the
  address, idempotently, rolling back and failing loudly if the address does not return; other Ethernet
  NICs are set unmanaged. The kernel line gains `hps.hostname=` and the console set of the pinned
  images. `lib/starter/nixos.caps` now lists `boot_bridge`, so `hps-onboard boot-mode` accepts such
  a host; Alpine keeps the refusal.

## An assigned host moves to the stock starter in place, and back (2026-11-17)

: New `hps-onboard boot-mode <mac> --starter|--pinned`: switches an assigned host
  between its pinned image and the starter without forgetting it, so a host with a
  pool, exports and workloads (the DL360) can move. Changes only `HOST_PROFILE`,
  `PROFILE`, `os_id` and `system_pin`; the old values are kept in `boot_mode_previous`
  and `--pinned` restores them. `--dry-run`, `--json`; refusals for an unsynced
  starter, an uncovered role, a missing pool key, a boot bridge the starter cannot
  carry (`lib/starter/<os>.caps`) and a vanished pin. `hps-pins delete` protects the
  recorded pin.
## hps-workload report is fast, current and schema 2 (2026-11-17)

- **Fixed** `hps-workload report` taking 1 m 20 s to 2 m 41 s on the lab. The time was in the log
  reads, not in the nodes: `ips_log` alone took 48 s (a 24 MB `ips/hps` day file, and every older
  `.gz` day file of the IPS and of the host read line by line, for each name asked, up to the byte
  budget; one 7 MB `.gz` is 84 MB and 9 s line by line) and the node probes ran one after another at
  the full ping timeout. The report now reads the logs itself (`HPS::Workload::LogScan`): a time
  window (`--since`, default 24h, at most 7d; the output states it), only the day files that can
  hold a line inside it, one pass per file for every name at once, a plain file at most its newest
  64 MiB. The nodes are asked at once, one process each, under one deadline (10 s), and the storage
  section is printed before any log is read. No index, cache or state is kept.
- **Changed** `why it will not start` reflects the present: a guest that is running, or a failure
  that has been fixed since (a later success, a resolved issue, a later heal attempt that worked)
  says that nothing currently prevents a start, and the old failure is listed under the last
  errors as superseded with the time. `why_it_will_not_start.status` is `none-on-record`,
  `current-failure`, `superseded` or `guest-running`.
- **Added** the guest's live state next to the recorded one (from `vm-status`), and per leg whether it
  is an active member of the array (`in-sync`, `rebuilding:N%`, `faulty`, `not-a-member`): the node
  script `mirror-status` prints `member=` on its `LEGSTATE` lines (a node on an older image yields
  `not reported by this node image`).
- **Changed** the reconstruct block is two groups: commands an operator runs (`hps-storage <host>
  up`, `hps-workload start`) and commands for a shell on the IPS (`scripts/hps-run.sh ... mirror-status`,
  `mirror-assemble` with the legs). A log line that arrives on two paths is listed once.
- **Fixed** log lines matched to a workload by substring: a workload `t0` listed UEFI firmware lines of an
  unrelated machine (`Boot0003`, `0x0)/Pci(0x1,0x0)`). The workload, VM, mirror and zvol names now match only as
  whole tokens (not bounded by `[A-Za-z0-9_.-]`; `t0-app` is not in `st0-app-x`). A displayed line has its
  runs of `#010` escapes collapsed to `[ctl]` and is cut at 400 characters with a truncation mark.
- **Changed** `--json` is schema 2: `reconstruct` entries are `{where, command, comment}`; new keys
  `log_window`, `live_guest`, `why_it_will_not_start.last_failure` and `.note`, `array_member` in a
  leg's `live`, `status`, `superseded_at` and `superseded_by` in a last error, `heal_cause` (the healer's `away` or
  `refusal`) in an open issue. `docs/WORKLOADS.md` "report".

## A VM that will not start: where its storage is, why, the last errors (2026-11-17)

- **Added** `hps-workload report <name> [--vm <vm>] [--no-probe] [--json]`: per VM, on one screen,
  its storage first (per disk the mirror, size, and per leg the storage host with address, pool,
  zvol, iSCSI target, from the IPS's records alone, complete with every node off), the live facts
  beside them for the nodes that answer (`not reachable` for those that do not), the last failed
  or refused operation with its line verbatim, the open HPS-ISSUEs, the newest error lines with
  time and source, and the commands that assemble the mirror by hand. Read-only; `--json` carries
  all of it. `docs/WORKLOADS.md` "report", `docs/STORAGE-FAULTS.md` "A guest that will not start:
  where to look".
- **Added** `ARRAY` (kernel `array_state`) and `LEGSTATE` (session, device state) lines in the node
  script `mirror-status`, before its last `MIRROR` line; a node on an older image prints neither
  and the report says so. **Changed** the `hps-workload` failure event carries the node script's last
  stderr line; the `jobs/` result carries the job's `args`; `create` records a remote leg's portal,
  pool, mirror name and size next to host, iqn and zvol. Workloads created before this lack those
  extra leg fields (the report reads the leg specs and the storage host's `storage_exports`
  instead); no migration is written.

## Report and suspend wording (2026-11-17)

- **Fixed** `hps-workload report` listing one node syslog line twice when it matched both the VM name and
  its mirror name; and the `suspend` refusal for a compute host with no pool naming a verb that does not
  exist (`hps-storage pool-create`): it now names `hps-storage <host> create <pool> --disk <by-id>`.

## A new host is not given an address another MAC still leases (2026-11-17)

- **Fixed** pairing refused ("request source address does not match the allocation") for a host that
  got the address of a host forgotten less than an hour before: dnsmasq will not give a static address
  another client still holds on a lease ("not using configured address ... because it is leased to
  <mac>") and offered a pool address instead. `_find_available_ip` now skips an address an unexpired
  lease of another MAC holds (`/var/lib/misc/dnsmasq.leases`, or `HPS_DNSMASQ_LEASES`); an unreadable
  file changes nothing.

## Boot-readiness refusal reports 0 s when it did not wait (2026-11-17)

- **Fixed** `hps-bmc on` reading "do not answer after 1 s" with `boot_ready_wait_seconds` 0 on a busy
  host (a flaky `t/274` test 39): `HPS::BootReady::wait_ready` reported the clock difference, which a
  slow check can push over a second. `waited` is now the time slept between checks.

## Per-guest metrics are stored whole (2026-11-17)

- **Fixed** `vms` results cut at 1024 bytes in `metrics.log` (a host with 13 guests lost the
  perfdata of about half of them): util-linux `logger` cuts a message at 1024 bytes unless
  given `--size`. `hps-monitor` now passes `--size` and the generated rsyslog.conf sets
  `maxMessageSize="64k"` (the daemon's own default is 8 KB). A line over
  `HPS_MONITOR_LINE_MAX` (32000) is cut at a token boundary, ends in `hps_truncated=<bytes>`,
  is logged by the monitor, and `hps-metrics last` reports it. The IPS rsyslog must be
  regenerated and restarted for the new limit to apply. `docs/MONITORING.md`.

## om3 heartbeat counts delivered peers only (2026-11-17)

- **Fixed** `osvc_hb` reading CRITICAL on lab trial nodes: the node list given to om3
  (`cmd=cluster_nodes`, `osvc_cluster_node_list`) held every paired host, including hosts that
  were never delivered an om3 configuration (sch-001, bld-001, cnh-004), which never beat. It now
  lists the hosts with `osvc_delivered_at` only. A delivered peer that stops beating is still
  stale and CRITICAL below quorum. `hps-osvc deliver` records the host before it sends (a
  failed deliver restores the record), because the node's daemon must find itself in the list
  when it restarts. A member takes the new list at its next daemon restart. `docs/OPENSVC.md`.

## Sysadmin key verb (2026-11-17)

- **Added** `hps-cluster-config sysadmin-key list|add|remove`: the operator's way to keep
  `<config>/sysadmin_authorized_keys`, which nodes fetch as `cmd=node_sysadmin_keys`. One line,
  ed25519, ecdsa or rsa of 3072 bits or more (DSA refused), base64 decoded and the embedded
  type checked, no options, no private key (never echoed), no duplicate by key blob; fingerprint
  computed in Perl; atomic write, mode 0644; removing the last key needs `--allow-empty`.
  Nodes take a change at the next `bundle-refresh` or boot. `docs/BUNDLE.md`.

## Registry values keep their text (2026-11-17)

- **Fixed** registry values that look like numbers being turned into floats. The Bash wrappers
  (`host_registry`, `cluster_registry`, `system_registry`, `os_registry`) and
  `HPS::Registry` stored any scalar that parsed as JSON as a JSON number, and `jq` re-prints
  a number: a MAC `5254000870e4` became `5.254000870E+13`, a hex hostid `8187e907` became
  `8.187E+910`, `007` became `7`. Every scalar is now stored as the JSON string of the text
  given (`registry_encode_value` in Bash, `_encode_value` in Perl); an object or array stays JSON.
- **Added** `hps-registry-keys --check [--config-base DIR]`, a read-only list of stored values
  already mangled into a number (host, key, stored value). It repairs nothing.

## ctrl-exec 0.14.8 and plugins 0.3.13 ready for the next build (2026-11-17)

- **Changed** docs only: `docs/BUILDER.md` says how the `lab/builder` ctrl-exec source copies
  are exported (release tag, `git archive`) and switched; `docs/BUNDLE.md` no longer names a
  version. ctrl-exec 0.14.8 adds only `addr` to the dispatcher's run results; the agent and
  executor are unchanged from 0.14.7, so no node needs the update before the next build.
  The minimum ctrl-exec version HPS requires stays 0.14.7.

## Workload VM management, from a multi-day project VM (IPS-42, 2026-11-17)

- **Changed** the flavour seeds of the hps-workloads skill: the lab proxy reaches
  services as well as login shells (systemd `DefaultEnvironment` for the system and
  user managers, `/etc/gitconfig`, and the podman and docker service drop-ins for the
  container host flavours). `docs/WORKLOADS.md` "The proxy reaches services as well
  as login shells" lists each file; the skill and its test live outside this
  repository, and `test_ips42_01_seed_proxy.bats` runs the skill's test.
- **New** `flavour` and `egress` in a workload definition (checked strictly, kept by
  `validate`), and `hps-workload egress [--project P] [--json]`: the workloads that
  declare egress hosts with their flavour, state and addresses. Per-workload
  allowances for the lab egress proxy follow from it: `lab/egress-allow` writes
  `IP=hosts` lines for only the hosts the owner lists per flavour in
  `lab/egress-approved` (anything else is refused, naming that file), and
  `lab/egress-proxy.pl --allow-for-file FILE` reads the file at every connection.
  `production.cloudfront.docker.com` leaves the proxy's default list and is allowed
  for `podman-host` and `odoo-test` workloads that way. `docs/WORKLOADS.md` "Egress
  hosts"; tests `t/284-workload-egress.t` and `test_ips42_02_egress_allow.bats`.
- **New** `hps-vm run <project> <vm> <script> [--as <user>]` and `hps-vm load-image
  <project> <vm> <image:tag>` in the hps-workloads skill (outside this repository, beside
  `hps-ssh`, which it calls): a local script on a VM, optionally as another user, and a
  container image streamed from ai-dev into the VM's docker or podman, with every argument
  checked by a strict pattern. `hps-ssh` is unchanged. `docs/WORKLOADS.md` "Running a
  script and copying an image"; `test_ips42_03_hps_vm.bats` runs the skill's `test-vm.sh`.
- **New** a DHCP reservation per workload NIC, by MAC, made from the current lease when
  first recorded (by `create`, `start`, `stop`, `suspend`, `resume` or
  `hps-workload reserve <name>`; `status` and `list` only read), so an existing
  workload keeps its address. Recorded with the workload (cluster key
  `workloadnet_<name>`), shown by `status` and `status --json` (`reserved`,
  `reserved_ip`, source `reservation` for a NIC with no lease now) and `list --json`,
  moved to the new MAC when the VM is re-created, released by `destroy --forget`. It is
  written through the generators the registered hosts use (`dns_regenerate` reads the
  published `services/workload_hosts`; same duplicate checks) and dnsmasq is told by the
  `hps-forget-hook.sh dns-dhcp` hook. `docs/WORKLOADS.md` "DHCP reservation per NIC";
  `t/285-workload-reservation.t`, `test_ips42_05_workload_hosts.bats`.
- **New** `hps-workload set <name> [--flavour F|none] [--egress h1,h2|none] [--dns wildcard|none]
  [--dry-run]`: exactly those three declared fields of an existing workload's stored definition,
  which `define --replace` cannot change while the workload exists, validated as at define time;
  nothing else of the definition or the record changes and no VM is touched. `t/287-workload-set-net.t`.
- **New** `"dns": ["*"]` in a workload definition (one pattern exists; the table takes more):
  the IPS's dnsmasq answers `<vm>.<cluster domain>` and `*.<vm>.<cluster domain>` with the
  VM's reserved address. Published as `wild` rows beside the reservation rows and written
  by `dns_regenerate` as `address=` lines in `services/dns_wildcards`, which `dnsmasq.conf`
  includes; dnsmasq reads those only at start, so a changed wildcard file rewrites
  `dnsmasq.conf` and restarts dnsmasq (new `supervisor_restart_service`), and any other
  regeneration stays a reload. Removed by `destroy`, with the reservation by `--forget`.
  `docs/WORKLOADS.md` "DNS for a workload's names"; `t/286-workload-dns.t`,
  `test_ips42_06_dns_wildcard.bats`.
- **Changed** the naming rule is said plainly (no rename verb; a workload's name is in its
  definition, record, zvols and the guest's hostname): the date suffix of
  `<project>-<purpose>-<YYYYMMDD>` marks "destroy me after this task", and a VM that may live
  beyond one task is named without the date from the start. In the skill and in
  `docs/WORKLOADS.md` "Names and lifetime"; `test_ips42_07_name_rule.bats`.
- **Changed** the skill's render step puts the owner's public key in by default, so an owner
  can log in to a VM on their own hardware: the file named by `HPS_OWNER_KEY`, else
  `~/.config/hps-workloads/owner.pub`; `--owner-key` replaces it, `--no-owner-key` leaves it
  out, a missing setting is said in the render output, a private key is refused. No owner key
  path was recorded anywhere in the tooling, so the owner sets one once.
  `docs/WORKLOADS.md` "The owner's key"; `test_ips42_08_owner_key.bats` runs the skill's test.

## Alpine libvirt with AppArmor: the builder's Alpine chroot (2026-11-17)

- **Added** the preset builder action `builder-apk-build <source-sha256> <recipe>` (node script, builder
  image only) and its job `hps-apk-build` / `hps-apk-inner`: an Alpine chroot on the builder's disk (minirootfs
  pinned by sha256, `alpine-sdk` and the makedepends from Alpine's signed repositories through the egress
  proxy, `abuild` as an unprivileged user with a throwaway key). The recipe is data in the source tree,
  `alpine/recipes/libvirt-apparmor/` (`PINS`, `recipe.conf`, `APKBUILD.patch`): Alpine's own `APKBUILD` at a
  pinned aports commit with `-Dapparmor=enabled -Dsecdriver_apparmor=enabled`, upstream's profile texts off,
  release 100. A `RECORD-ME` pin makes the job observe and report the values instead of building.
  The built set is verified (helper present, driver compiled in, no profile texts, closed dependencies) and
  published as `out/pkgs/libvirt-apparmor/` for `pkg-fetch.sh` and `hps-starter add-local alpine`.
  Built on the builder on 2026-11-17 (first full build 3 min 16 s of job time): eight apks, 12.3.0-r100, helper
  in `libvirt`, driver in `libvirt-libs` (`docs/BUILDER.md` "Local packages: the Alpine chroot", with the statement
  of what the builder gains). Not added to the lab IPS yet.
- **Changed** `hps-starter sync alpine`: every local apk is a candidate that replaces the snapshot's
  package of the same name, so a local set (`libvirt-apparmor` and the rebuilt subpackages) is served from
  `local/` and no stock `libvirt-*` package is held; the local index carries `install_if`, provider
  priority and origin (`HPS::Apk::index_record`).
- **Changed** the Alpine node side to the paths of that build: the helper is `/usr/lib/libvirt/virt-aa-helper`
  (Alpine's `--libexec=/usr/lib/libvirt`), the template and per-guest profiles are in `/etc/apparmor.d/libvirt/`
  (the directory libvirt compiles in), through adapter answers (`aa_helper_path`, `aa_profile_dir`) and sed
  expressions on the profile texts; NixOS writes the same files in the same places as before.

## Local packages from the builder (2026-11-17)

- **Added** `nix/build.sh` package mode (`--profiles "pkg-<attr> out-<attr>"`, through the
  existing `builder-build`): a flake package is built by name, staged under `out/pkgs/<attr>/`
  (cache or files, `pkg.json`, `SHA256SUMS`), no pin, `latest` untouched. Flake attributes
  `ctrl-exec-agent`, `om3-static`, `ctrl-exec-executor-static` (static, musl),
  `qemu-host-cpu-only`, `qemu-headless` (closure 551.6 MiB against 1,486.6 MiB).
- **Added** the Alpine apks `ctrl-exec-agent`, `om3`, `nagios-check`, `hps-nagios-plugins`
  (packed with `HPS::Apk`; recipes in the lab's `lab/builder/`). Not done: the AppArmor build
  of libvirt, which needs a root chroot the builder does not allow yet. `docs/BUILDER.md`
  "Local packages".

## AppArmor: two md queue limits for a guest on a mirror (2026-11-16)

- **Changed** the guest abstraction `node-manager/apparmor/libvirt-qemu` allows read of
  `/sys/devices/virtual/block/md*/queue/discard_granularity` and
  `/sys/devices/virtual/block/md*/queue/zoned`, which QEMU reads of a guest disk that is
  an md mirror and the lab denied. Only those two files. The pinned images
  (`compute-apparmor.nix`) and the starter's role step read the same file, so there is
  still one copy; the test checks the two lines and that the nix module has none.

## hps-onboard forget --force (2026-11-16)

- **New** `hps-onboard forget <mac> --force`: a host with a pool recorded is forgotten
  anyway. The ctrl-exec agent registration, the registry host (and so the recorded pool
  entry) and the DHCP and DNS entries go as in a plain forget, and one
  `discarded recorded pool entry <pool>` line says what was thrown away (`would
  discard` under `--dry-run`). Storage exports and workloads still refuse, with or
  without `--force`.
- **Changed** the refusal for a recorded pool names `--force`. Without it `forget` is
  unchanged. Usage text, `docs/NAMING.md`, `docs/QUICKREF.md` and `docs/OPERATOR.md`
  say so.

## A paused guest on a broken mirror is reassembled by the healer (2026-11-16)

Lab trial of step 3 (`docs/STORAGE-FAULTS.md` "A broken mirror"). On kernel 6.18 a
raid1 that lost both legs is marked `broken` and fails writes until it is stopped and
assembled again; `vm-resume` refused it (344250b) and the healer retried until it
escalated. The owner ruled that the healer reassembles the mirror.

- **New** node script `vm-reassemble <vm>` (allowlisted under profile `node` in
  `hps-ctrl-exec.nix` and `node-manager/bundle/allowlist`; no input). Only for a guest
  paused by an I/O error with a mirror whose `array_state` reads `broken`, and only
  when both legs of that mirror resolve (present, iSCSI logged in); else exit 3 with
  `REFUSED not-paused | not-ioerror | no-broken-mirror | legs`, nothing changed. Then
  `vm-stop --force`, `mdadm --stop`, `mirror-assemble --drop-bbl` from the sidecar's
  legs, `vm-start` with the guest's priority. The guest is powered off and started,
  not resumed: QEMU holds the md device open while its process exists.
- **New** `mirror-assemble --drop-bbl`: when the plain assemble fails, one retry with
  `mdadm --assemble --update=force-no-bbl` (the bad-block-log case of the lab: "not a
  valid v1.2 superblock"), logged as a WARNING and as `BBL-DROPPED <name>`. Never the
  default; a plain `start` is unchanged.
- **Changed** `vm-resume` refuses a broken mirror with the code `broken-mirror` (was
  `disk`) and names `vm-reassemble`. `HPS::GuestHeal` runs `vm-reassemble` in the
  same attempt on that refusal: exit 0 is `healing`, exit 3 a failed attempt, any
  other exit needs-human at once (the guest may be off).
- **To prove live**: the sequence in `docs/STORAGE-FAULTS.md` (nothing was run on a
  node). Keeping the guest's memory (`virsh save` and `restore` around the
  reassembly) is not built.

## Alpine on the stock starter (2026-11-16)

- **Fixed** `vm-reassemble` powering a guest off before it knew a leg could not be read: a leg whose iSCSI session is still listed after its far end went keeps its device name (`transport-offline`), so the legs check now also reads the disk's kernel state and refuses (`REFUSED legs leg(s) present but not readable`), the guest untouched.
- **Fixed** the ACPI power button on Alpine: the `button` and `evdev` modules are loaded before `acpid` starts, so a graceful stop runs the power-off storage quiesce; `host-resources` no longer dies of SIGPIPE under pipefail (virsh dominfo piped into an awk that exits) and reads `/machine` when there is no `machine.slice`.
- **Fixed** the Alpine host reserve skips a cgroup property the kernel does not offer (`io.weight` without bfq or iocost) instead of failing before `memory.max`. libvirt puts the guests under `/machine`, the group the reserve writes.
- **Fixed** on the full Alpine trial: the mirror monitor ran `mdadm --monitor --scan --foreground`, an option mdadm does not have (no leg event reached the IPS); syslog is restarted when pairing set the host name (lines said "localhost"); `acpid` runs so a graceful stop (the ACPI power button) shuts a node down.
- **Fixed** the first confined guest on Alpine: /dev/md is made 0755 (QEMU runs as an unprivileged user), the guest profile reads /usr/lib, /usr/share and /lib where the nix text reads the store, the daemon may start programs from /sbin and /bin, and `vm-confinement-report` knows the Alpine daemon profile name and qemu.conf place.
- **Fixed** the Alpine compute role lacked `partx`, util-linux's `mount`/`umount`/`losetup`, `e2fsprogs` and `wipefs`: `vm-seed-write` said "has no partition 1 (partx found none)".
- **Fixed** on the full Alpine trial's compute node: the by-path names of iSCSI disks (an mdev hook; `leg-resolve` waited for them), the programs the libvirtd profile lets the daemon start (/usr/bin, /usr/sbin, /usr/local/bin in place of the nix store), no `hps-zfs-mount` on a node without ZFS, libvirt's default network not autostarted.
- **Fixed** a workload VM that is also a registered host (a nested node) no longer gets a DHCP reservation published for its MAC: the registry's address wins. A reservation recorded from the dynamic lease the VM held before it was assigned gave dnsmasq a second address for the MAC and the node was refused pairing ("request source address does not match the allocation": sch-003 on the full Alpine trial, 10.100.1.151 against 10.100.1.14).
- **Fixed** init's lock (fd 9) was inherited by the services rc-service starts and held for as long as they live, so a refresh through `hps-refresh-watch` said "another init is running"; the adapter closes it for them.
- **Fixed** `bundle-refresh` on Alpine: nsenter into the namespace of PID 1 is refused (CAP_SYS_CHROOT), so a service `hps-refresh-watch` in the init namespace runs the bootstrap on a request file the action makes.
- **Fixed** zvols had no /dev/zvol links on Alpine (no udev): `zfs-udev`'s `zvol_id` with an mdev rule and hook.
- **Fixed** the OpenRC scripts the Alpine adapter writes kept a `PATH` without OpenRC's own helpers (`ebegin: not found`; three role steps failed on the first paired node).
- **Changed** `sync alpine` no longer rewrites the assembled starter when its inputs are unchanged (recorded in the manifest) and replaces a file only if its bytes differ, by rename.
- **New** a `timedatectl show` for `node-facts` on Alpine.
- **Fixed** the local repository index: a package that says noarch is listed with the repository architecture, as Alpine's own indexes do (abuild --rewrite-arch). apk-tools 3 fetched `nagios-check` (noarch) from `<repo>/noarch/`, which does not exist: "nagios-check-0.3.12-r0: HTTP 404: Not Found" (lab, 2026-11-17).
- **Changed** when the IPS refuses a node its package list (a role names a package the repository lacks, today `libvirt-apparmor`), the answer carries the IPS's reason and the node prints it.
- **Fixed** `HPS::Apk::pack_apk` (the packer the builder uses for the Alpine local packages): apk-tools 3 refused every file of a package ("failed to extract usr/lib/ctrl-exec/Exec/APIClient.pm: file format is obsolete (e.g. missing embedded checksum)", the first lab install). The data stream now carries apk's per-file `APK-TOOLS.checksum.SHA1` pax header, as abuild-tar does. Packages built before this must be built again. Tested by installing a packed file on an Alpine node.
- **New** `hps-starter sync` writes the OS registry entry of the release it synced
  (`x86_64:nixos:26.05`, `x86_64:alpine:3.24`) in the shape `os_seed_nixos` gives the NixOS one, over
  any hand-made entry, so `hps-onboard assign --os x86_64:alpine:3.24` works after a sync (found in
  the reduced lab trial: the entry had to be made by hand).

Step 4 of `plans/PLAN.md` (`docs/STARTER.md` "Alpine", `docs/BUNDLE.md` "Alpine"). The NixOS
starter nodes behave as before; the only changes to files they use are small questions that
`init` and `role` now ask the adapter instead of naming the OS.

- **New** `hps-starter sync alpine` (release 3.24): Alpine's indexes read once, the package
  list resolved in that one snapshot, every package proved against its index line, Alpine's
  signatures kept. The starter is matched to the repository's kernel: stock files when the
  netboot kernel is the repository's, else the repository's `linux-lts` kernel with the stock
  initramfs keeping everything but its module directory (6.18.60 against 6.18.63 today). No modloop
  (`modloop=none`, `linux-firmware-none`): the node installs `linux-lts` and `zfs-lts` by `apk`.
  Scratch sync against upstream: 23 s, starter 41.4 MiB, repository 276.8 MiB in 275 packages (the
  feasibility check measured 1,020 MiB with firmware). `list`, `verify` and `add-local alpine` cover it.
- **New** `HPS::Apk`: apk files and indexes read and written in plain Perl; the local repository's
  unsigned index.
- **New** the boot: `alpine_starter_boot_lines`, the stock `apkovl=` hook (`cmd=node_apkovl`,
  `node-manager/apkovl-alpine/`), `node_role_packages` for Alpine (names, local ones marked),
- **New** `node-manager/bundle/adapter/alpine.sh`: apk, OpenRC services, a systemctl and a udevadm
  for the node scripts, setpriv for the agent, syslog forwarding, the ZFS hostid, sudo.
- **New** the four Alpine gaps closed in the adapter: time kept in step with the IPS (busybox ntpd), the DHCP lease renewed (udhcpc), the host reserve of CPU, memory and IO against guests (cgroup v2 under `machine`, the figures of `host-reserve-apply`), and `node-journal` over syslog (`journalctl` of `os_compat`).
- **Changed** `init` and `role` ask the adapter (`pkg_kind`, `user_unlock`, `log_forward`, ...) where
  they named NixOS paths or units; the NixOS adapter has the same functions and its tests are unchanged
  but three that said "Alpine has no code". `bundle-refresh` uses `nsenter` where there is no `systemd-run`.
- **New** guests on Alpine are confined by AppArmor as on NixOS: `lsm=` on the kernel line, the same profile texts with Alpine's paths. Alpine's libvirt 12.3.0 has no AppArmor driver, so the compute role needs the local package `libvirt-apparmor` (plan step 5) and refuses loudly without it; no setting accepts an unconfined guest.
- **Missing** the Alpine builds of the agent with its executor, om3, nagios-check,
  hps-nagios-plugins and libvirt-apparmor (plan step 5); an Alpine node cannot pair until they are added.

## AppArmor and the monitoring checks on the stock starter (2026-11-16)

Step 3 of `plans/PLAN.md` continued (`docs/BUNDLE.md` "AppArmor", "Monitoring"). The
pinned images are unchanged in what they do; the profile text moved (below).

- **New** AppArmor for guests on a `STARTER` compute node, equal to the pinned
  images. The kernel line gains `apparmor` in `lsm=` and `apparmor=1`
  (`nixos_starter_boot_lines`; the stock starter kernel has AppArmor built in). The
  role step `role_apparmor` loads the `libvirtd` and `virt-aa-helper` profiles
  before `libvirtd` starts and `qemu.conf` has `security_driver = "apparmor"`. A
  kernel without an active AppArmor fails the compute step loudly and `libvirtd` is
  not started; there is no fall back to the DAC model. Packages `apparmor-parser`
  and `apparmor-profiles` 4.1.7 (upstream, signed) on `TCH`. Reaching a node that
  is already up needs a reboot for the kernel line (the one legitimate reboot).
- **Changed** the four AppArmor profile texts (libvirtd, virt-aa-helper, the
  libvirt-qemu abstraction, TEMPLATE.qemu) moved from
  `nix/modules/profiles/compute-apparmor.nix` to plain files in
  `node-manager/apparmor/`, one copy that the nix module and the node bundle both
  read (`@@NAME@@` marks a store path). The nix change is mechanical and has **not
  been evaluated** (no Nix on the host that made it): run
  `checks.<system>.apparmor-profiles` and evaluate `node-converged` before the next
  image build.
- **New** the monitoring checks on `STARTER` storage and compute nodes: the action
  `nagios-check` joins the bundle allowlist with the pinned images' profile, the
  bundle carries the plugins (`node-manager/nixos-26/plugins/`, as they are), the
  role step `role_monitor` builds the plugin directory and writes
  `/etc/nagios-checks/checks.conf` (the checks of `hps-monitor.nix`, line for line).
  `hps-monitor` on the IPS treats the node as any other, and a guest paused on an I/O
  error on a starter node now opens the `guest-paused` issue the healer resumes.
  Nothing is started on the node: the pinned images run no unit for monitoring.
  Local packages `nagios-check` and `hps-nagios-plugins` (the pinned images'
  builds, put on the IPS with `hps-starter add-local`) on `SCH` and `TCH`.

## Storage and compute on the stock starter (2026-11-16)

Step 3 of `plans/PLAN.md` (`docs/BUNDLE.md` "Storage and compute"). The pinned
images are unchanged.

- **New** the role step of the node bundle (`node-manager/bundle/role`): a
  `STARTER` node whose registry `TYPE` is `SCH` or `TCH` sets up what the pinned
  storage and compute profiles set up at build time, at boot: clock, log
  forwarding, host reserve, the storage services (target directory, portal port,
  modules) or the compute services (KVM, `libvirtd` with the profile's
  `qemu.conf`, the UEFI firmware links, md with `AUTO -all` and the
  `hps-md-event` monitor, `iscsid` with the 15 s timeouts), bridges, om3, and the
  power-off unit; the iSCSI initiator follows pairing. The node scripts are the
  same files; the boot scripts the pinned images run as units travel in the bundle
  as `lib/*`. A failed role step is said and does not stop the pairing; `init`
  then ends with 1.
- **New** `lib/hps-log-journal`: the journal to the IPS on TCP 514 with the
  journal's facility and priority, from jq and the shell (rsyslog would cost 335
  MiB of node RAM).
- **New** om3 `3.0.0-rc62` as a local package (`hps-starter add-local`), on the
  `SCH` and `TCH` role lines; `jq`, `smartmontools`, `tcpdump` and `xxd` by the
  store path the pinned images use.
- **New** the adapter's `fw_open` and `svc_mask`, and `svc_start --unit-opt`.
- **Changed** the boot line of a `STARTER` host carries the node's own
  `spl.spl_hostid`, as a pinned host's does.
- **Changed** the three waiting fixes are bundle content: `suspend-state` and
  `guest-resume` ported whole (`vm-save`, `vm-restore`, `vm-resume`, `vm-status`,
  `vm-stop`, `check_vms`, the healer and their tests; `vm-resume` joins the bundle
  allowlist), `iscsi-failfast` already on `main` through `storage-faults`, its
  settings now written by `role` for starter nodes.
- **Not carried** AppArmor (the starter's kernel does not have it in its security
  modules: guests are confined by DAC, seccomp and cleared capabilities),
  `nagios-check` and the usage checks, `hps-net`.

## The node bundle: a stock starter becomes a paired node (2026-11-16)

Step 2 of `plans/PLAN.md` (`docs/BUNDLE.md`). The pinned images are unchanged.

- **New** the node bundle: one archive the IPS builds from the tree's node
  scripts on each request (`cmd=node_bundle`) and a bootstrap script
  (`cmd=node_bootstrap`). A node keeps them in RAM under `/run/hps`; a script
  changed on the IPS is live after the allowlisted `bundle-refresh` action.
- **New** the hook: the kernel line of a `STARTER` host makes the unmodified
  starter run the bootstrap script as root at boot (systemd's `systemd.run=`,
  with `systemd.wants=`; no `&&`, `||` or `;`, which iPXE would read as its own
  operators).
- **New** at boot the bundle creates the `sysadmin` user with the installation's
  SSH key (`<config>/sysadmin_authorized_keys`, served as
  `cmd=node_sysadmin_keys`) and sudo, makes sshd refuse root, adds the role's
  packages from the IPS repository (`lib/starter/nixos.roles`,
  `cmd=node_packages`), installs the ctrl-exec agent and its executor with the
  preset allowlist (`node-manager/bundle/allowlist`) and pairs with the existing
  flow. The agent runs as its own unprivileged user with no capabilities; the
  executor applies the pinned images' profiles and capability list.
- **New** local packages: `hps-starter add-local` puts a store path built
  elsewhere (the ctrl-exec agent, with its executor, from the builder's cache)
  into `<resources>/local/<os>/<release>/`; `sync` takes it into the repository
  beside the upstream ones when `nixos.packages` names it (`NAME /nix/store/...`).
  It has no upstream signature and a node installs it knowing so.
- **New** no reboot for a new agent, script or role package: `bundle-refresh`
  fetches the bundle again, installs what the role gained, takes a new agent
  version beside the old one and restarts the agent and the executor from a
  timer after the action has answered. Guests and storage services are not touched.
- **New** the NixOS adapter (`node-manager/bundle/adapter/nixos.sh`): how to add
  a package and how to start a service; the place for Alpine is marked.
- **Changed** a boot of a `STARTER` host opens the pairing window, as a pinned
  boot does.
- **Changed** the package list takes `NAME /nix/store/<path>` lines (a root named
  as it stands); the agent is named that way.
- **Changed** `hps-pair` sets the kernel hostname with `hostname(1)` when
  `hostnamectl --transient` changed nothing (the stock starter has a static
  hostname).

## The IPS holds a stock starter and a package repository (2026-11-16)

Step 1 of `plans/PLAN.md` (`docs/STARTER.md`).

- **New** `hps-starter sync|list|verify`: fills `<resources>/starter/<os>/<release>/`
  (the distribution's own netboot kernel and initramfs) and
  `<resources>/packages/<os>/<release>/` (a plain HTTP package repository) from
  upstream through the egress proxy, safe to repeat, with a manifest of size and
  sha256 per file. NixOS only; `sync alpine` says it is not yet implemented
  (plan step 4).
- **New** `hps-onboard assign --profile STARTER` (no pin): the host boots the
  stock starter over iPXE, with nothing of HPS on it. Pinned profiles are
  unchanged.
- **Changed** the IPS web server serves `/starter/`, and a package repository's
  `nix-cache-info` as text/plain.

## Deploy fixes: the boot watch, the log reads, foreign lines (2026-11-15)

First deploy of `2f84242` on the lab; four defects.

- **Fixed** The boot-stalled watch reset healthy VMs: the VMs of the lab's
  nested clusters netboot from their own IPS, so the lab IPS never records a
  `last_boot_at` for them. The watch now acts only on a node this IPS can expect
  to see boot (a NIC on a network of purpose `provisioning`, its MAC on record;
  metal this IPS powered on), reports what it cannot tell (`boot-watch-blind`),
  and never judges a node that was already running when it was enabled. The
  readiness gate and the status note use the same scope. See
  `docs/BOOT-RELIABILITY.md`.
- **Changed** `boot_stall_window_seconds` now defaults to 0: **the watch ships
  switched off** and is enabled per cluster after a trial on one disposable VM.
  A bad value gives 0 (off), not a guessed window.
- **Fixed** Setting the window to 0 stopped nothing in a running scan. The
  settings are read at the start of every scan and before every action; at most
  one reset per scan.
- **New** `boot_stall_max_nodes` (default 1), a circuit breaker: more nodes than
  this judged stalled in one scan and none is reset; one `boot-watch-many` issue
  says so.
- **Changed** Leftover `boot_watch` state of an older rule set, of a node out of
  scope, or of a watch that is off is cleared, with a `cleared` event line, so a
  standing boot line in `hps-log attention` ends with its cause. New event
  states: standing `tripped`, clearing `cleared`.
- **Fixed** `hps-log ips --lines N --grep WORD` without `--since` returned old
  lines and "stopped early": one 64 MiB budget was shared by all sources of the
  call. Each source now has its own, is read newest file first and from the end,
  stops at N lines, skips blocks without the word, and says how far back it got
  (`scanned_back_to`).
- **Fixed** Lines forwarded from the nested clusters' IPSs (host names
  `<prefix>.<hostname>`) flooded this cluster's `events.log` and `attention`.
  `audit.log`, `metrics.log` and `events.log` now take this IPS and hosts named as
  the cluster names them only; the reader also leaves older foreign lines out.
- **Changed** The derived "err-level line" event is a warning only for programs
  HPS runs; any other program's err line is derived at `info` (`events`, not
  `attention`).

## Suspend saves into a mounted dataset (2026-11-15)

- **Fixed** `hps-workload suspend` failed on the lab's first live run with
  `df: /lab/enc/state: No such file or directory`. A pool is created with
  `mountpoint=none`, so `<pool>/enc/state` made by `vm-save` without a
  mountpoint was never mounted and its directory did not exist. `vm-save` now
  creates it with `mountpoint=/<pool>/enc/state` and `recordsize=1M` (under
  `<pool>/enc`, so the saved memory is encrypted), and sets the mountpoint and
  mounts an existing dataset that is not mounted (as `image-fetch` does for
  `<pool>/enc/images`). The change is in a node script: it takes effect on a
  node's next boot of an image that carries it.
- **Changed** `vm-save` refuses, before touching the guest, when the pool is not
  imported, `<pool>/enc` is absent or its key is not loaded, naming the dataset
  and `hps-storage <host> up`; the free-space refusal says the guest keeps
  running. `vm-restore` with no state file says whether the dataset is missing,
  not mounted or mounted and empty of it.

## A paused guest is seen and resumed (2026-11-15)

- **New** `vm-resume <vm> [--any-reason]` (node script, allowlisted): resumes a
  guest the hypervisor paused on a disk I/O error (`vm_disk_error_policy`
  `stop`), once every disk it has is healthy (a mirror assembled with a leg in
  sync, a pool ONLINE); refuses (3) naming why otherwise, and refuses a guest an
  operator paused unless `--any-reason`. `hps-workload resume-paused <name>
  [--vm <vm>] [--any-reason]` runs it (not `resume`, which restores a suspended
  guest from its state file).
- **New** `check_vms` also reports paused guests, with the reason libvirt gives,
  from the one `domstats` call: `paused=<n>` on every run and
  `<vm>_paused_<reason>=1` per guest; a guest paused by an I/O error makes the
  check WARNING. Figures of running guests are unchanged. A node without the
  figure is "cannot tell", never "none paused". `vm-status` prints
  `PAUSED <vm> reason=<token>`; `hps-workload status` shows it.
- **New** issue kind `guest-paused` (one per paused guest, from the monitor line
  through the new rule option `each=1`), healed by `HPS::GuestHeal`: `vm-resume`
  with the backoff and a bound of 6 attempts, then needs-human with the last
  refusal; it waits while the host's mirror-leg and storage-path issues heal or
  the host drains, and never resumes an operator's pause, a VM recorded
  `stopped` or `suspended`, or state it cannot read (reported as `unreadable`).
- **New** event states `paused` (standing) and `resumed` (clearing) for kind
  `workload`, subject `<workload>/<vm>`; `hps-log attention` shows a paused guest
  and drops it when resumed.
- **Changed** `vm-stop` of a paused guest refuses (3) without `--force`, naming
  `resume-paused`; with `--force` it destroys it without the graceful wait.
- Node side: `check_vms`, `vm-resume`, `vm-status`, `vm-stop` and one line in
  `nix/modules/hps-ctrl-exec.nix` take effect at a node's next boot of a new image
  (the `.nix` line is unchecked on the host that wrote it). `docs/STORAGE-FAULTS.md`
  is the design as built.

## Boot reliability joins the log split and the drain (2026-11-15)

- **Changed** The boot-stalled watch (`HPS::BootWatch`) writes event lines
  (`HPS::Event`, `docs/LOGGING.md`): kind `boot`, subject the workload/VM or the
  host. `reset` and `booted` are notices; `boot-stalled`, `reset-failed`,
  `gave-up`, `unreadable`, `failed` and `bad-setting` are warnings. The standing
  ones repeat every 50 minutes, so `hps-log attention` shows a stalled node and
  drops it when a `booted` line follows (a stall that was only deferred, with the
  boot services down, is remembered in the watch state as `stalled` for that).
  The readiness gate's refusals in `hps-workload start` and `hps-bmc on` and
  `pxe-once` are notice lines, state `refused`.
- **New** states in the event vocabulary: standing `boot-stalled`, `gave-up`,
  `unreadable`, `reset-failed`; clearing `booted`; point `reset`, `bad-setting`.
- **Changed** The watch never resets a VM whose compute host carries the host
  key `drain`: its guests were stopped on purpose, and a reset would fight the
  drain. A drain key that cannot be read is reported (`boot-watch-blind`), not
  acted on.
- `docs/QUICKREF.md` lists `--no-boot-wait` and `hps-ips-check --boot-ready`.

## Drain and class events join the log split (2026-11-15)

- **Changed** `hps-workload drain`, `undrain` and `set-class` write their log
  lines as event lines (`HPS::Event`, `docs/LOGGING.md`): the host operations
  as kind `node` (subject the host), each guest action and `set-class` as kind
  `workload` (subject the workload). A drain that leaves guests running is a
  warning, so `hps-log attention` shows it until an undrain; a refusal is a
  notice. The terminal output is unchanged. `docs/QUICKREF.md` and
  `docs/WORKLOADS.md` list the new lines; `docs/STORAGE-FAULTS.md` is in the
  further reading.

## Workload classes and the drain verb (2026-11-15)

- **Added** A workload definition may carry `class`: a whole
  number 1 to 4, default 3 (1 core, 2 customer-facing, 3 ordinary, 4 batch and
  test). `define` and `create` refuse anything else. `create` records it;
  `hps-workload list` shows it in a `CLASS` column, `status` in its first line,
  both in `--json`. A record without the key reads as 3 and is not rewritten.
  It is another field than a VM's `priority` (start order), hence the name.
- **Added** `hps-workload set-class <name> <1-4>` changes the class in the
  stored definition and the record, with no node call; logged as an event.
- **Added** `hps-workload drain <host> [--include-nodes] [--dry-run] [--json]`:
  marks the host not placeable (host key `drain`) and handles each running
  guest, class 4 first: class 4 stopped, class 3 suspended, class 1 and 2
  suspended with a line saying they would be live-migrated when migration
  exists. A guest that is a cluster node (a registered host, or a network-boot
  VM) is never suspended: refused by default, stopped last with
  `--include-nodes`. A guest that cannot be handled is left running and
  reported. Exit 0 drained (also when no guest was running: `--json` `outcome` is
  `nothing-to-do`), 5 guests left (not ready for reboot), 3 refused. A workload record that cannot be read is a refusal, never
  "nothing running".
- **Added** `hps-workload undrain <host> [--dry-run] [--json]`: reverses what
  the drain record says drain did (resume, start; class 1 first), leaves what
  was already stopped or suspended, clears the mark; a partial failure keeps
  the failures in the record for a second run.
- **Changed** `hps-workload create`, `start` and `resume` refuse (3) a compute
  host that carries the host key `drain`, naming the key and `undrain`.
- New module `HPS::Workload::Drain`; host key `drain` in the key catalogue.
  IPS side only: no node script and no `.nix` file changed. Plan items U1 and U2
  of the upgradability design.

## The log split: events, audit, metrics, rotation (2026-11-15)

IPS-36 and IPS-20, extended by the owner on 2026-11-15 ("follow a log of
actions and issues, but not the full audit trails"; "daily log rotation").
`docs/LOGGING.md` is the home.

- **Added** event lines: `HPS-EVENT pri=<info|notice> kind= subject= state=
  <text>` and `HPS-ALERT pri=<warning|urgent> ...`, a fixed vocabulary
  (`HPS::Event`). `grep -F HPS-ALERT events.log` is the attention filter. Written
  by the issue register (opened, resolved, escalated, needs-human, and a
  reminder of every unresolved issue every 50 minutes), hps-monitor (host
  states, a check changing state, started, stopped, a heartbeat), hps-workload
  (the result of each operation), hps-jobs (end and refusal), pairing (approved,
  refused) and hps-log-rotate. A shell tool uses `hps_event`.
- **Added** rsyslog routing on the IPS: `audit.log` (ctrl-exec-api, -agent,
  -dispatcher, hps-auth-hook, ips-admin; no longer in the day files),
  `metrics.log` (hps-monitor lines, the form `hps-metrics` reads) and
  `events.log` (marker lines of local programs, and a table of derived lines for
  what cannot carry a marker yet: iPXE, node up and off, held, BMC actions,
  hps-node, hps-storage, hps-ips-check, local errors).
- **Added** `hps-log attention [--since 1h]` (the open problems in a screenful;
  exit 0 nothing, 10 attention, 11 the events could not be read: absent, empty,
  unreadable or silent), `hps-log events` and `hps-log audit`; the ips-admin
  gate, the wiring test and `docs/OPERATOR.md` list them. `--since` takes
  `30m`, `1h`, `2d`.
- **Changed** `hps-log` and `hps-metrics` read rotated and gzipped files.
  `hps-log ips` reads `ips/dnsmasq-dhcp/` (`--grep DHCPACK` kept working) and no
  longer reads the lab collector's events. `hps-log` level of an event line is
  its own priority.
- **Added** `hps-log-rotate` (supervisor program): renames the three views daily
  and sends rsyslogd HUP, gzips files untouched for 10 minutes, deletes by
  date. Cluster keys `log_events_retention_days` (365), `log_metrics_retention_days`
  (30), `log_audit_retention_days` (14), `log_retention_days` (7, the day files).
  Not included: a size cap.
- **Changed** the hps-monitor host-state lines (UNREACHABLE, REACHABLE,
  PAIR_FAILED, STOPPED) start with the marker and are at `warning`, `notice`,
  `err` and `info`; `hps-metrics` reads them as before. The `hps-issue` open,
  resolved and escalated lines, the hps-workload result lines and the hps-jobs
  end lines carry the marker in front of their old text. In `hps-workload` the
  marker is for syslog only: stderr is unchanged.
- **Deploy** see `docs/LOGGING.md` "Deploy on an existing IPS": the IPS
  restarts; the lab collector block of `lab/syslog-lab.pl` must shrink to
  `all.log` or lines are written twice.

## A stalled storage target no longer becomes guest EIO (2026-11-15)

Prompted by the dev host's iSCSI project disk failing on 2026-11-15 (the
target's order-4 allocations failed on 1 MB writes, the guest saw EIO and went
read-only). Design and measurement plan: `docs/STORAGE-FAULTS.md`. All of it
needs a node image build and takes effect at a node's next boot or next run of
the script.

- **New** `vm_disk_error_policy` (default `stop`): `vm-define` writes
  `error_policy` and `rerror_policy` on every disk, so a disk error pauses the
  guest instead of reaching it as EIO. `--disk-error-policy stop|report` on
  `vm-define`; `hps-workload` passes it only for `report`. A guest defined
  earlier is not refused; `--replace` applies the policy.
- **New** `iscsi_max_sectors_kb` (default 256): `leg-resolve` lowers the leg
  device's `max_sectors_kb` after login.
- **New** `iscsi_replacement_timeout` (default 15, the 2026-11-12 ruling):
  `leg-resolve` writes it to the node record, so the lab can measure other
  values without an image build. The default is unchanged.
- **New** `storage_min_free_pct` (default 2): `host-reserve-apply` raises
  `vm.min_free_kbytes` on storage hosts (128 to 2048 MiB, never lowered); the
  record `/run/hps/host-reserve` gains `min_free_mib=`.
- **Not done** A monitor check and issue rule for paused guests, and `vm-resume`:
  specified in the note.

## A netboot node that misses its one PXE pass is noticed and reset (IPS-40, 2026-11-15)

A VM started 20 seconds after the lab IPS came up sat in the OVMF shell for 28
minutes while its workload said `running`. Layers 3 and 2 of `docs/BOOT-RELIABILITY.md`
close that on the IPS; layer 1 (an iPXE that retries for ever) is a design there,
not built.

- **Added** Readiness gate. `HPS::BootReady` checks that dnsmasq runs, DHCP (UDP
  67) is bound on the provisioning address, TFTP (UDP 69) is bound with
  `snponly.efi` and `undionly.kpxe` in place, and the HTTP boot path answers.
  `hps-ips-check --boot-ready [--wait S] [--json]` (also `bin/hps-boot-ready`)
  exits 0 ready, 1 not ready, 3 cannot tell, 2 usage.
- **Changed** `hps-workload start` of a workload with a network-boot VM, and
  `hps-bmc on` and `pxe-once`, first wait up to cluster key
  `boot_ready_wait_seconds` (default 60) and refuse with exit 3, naming what does
  not answer. `--no-boot-wait` skips it. A verdict of cannot tell goes ahead with a
  warning.
- **Added** Boot-stalled watch. `HPS::BootWatch`, a tick of `hps-issue-watch`: a
  network-boot VM recorded `running`, or a node powered on through its BMC, with
  no iPXE init (`last_boot_at`) within `boot_stall_window_seconds` (default 180)
  is reset (a VM: `stop --force` then `start`; metal: BMC reset, only with
  `boot_stall_metal_reset` true), at most `boot_stall_max_resets` times (default 3),
  one window apart, then a `boot-stalled` issue names it, the tries and the
  console command. A stopped, suspended or otherwise not running VM is never
  reset; a missing or unreadable record, start time, MAC or `last_boot_at` opens
  a `boot-watch-blind` issue and never a reset; no reset is made while the boot
  services do not answer. The state is `vms.<vm>.boot_watch` in the workload
  record and the host key `boot_watch`.
- **Added** `hps-workload status` shows `no netboot seen since start (N s)` for a
  running network-boot VM that has not reached iPXE since its start.
- **Added** Host key `bmc_power_on_at`, set by `hps-bmc on` and `reset`, removed by
  `off` and `force-off`. Cluster keys `boot_ready_wait_seconds`,
  `boot_stall_window_seconds`, `boot_stall_max_resets`, `boot_stall_metal_reset`.
- **Added** `docs/BOOT-RELIABILITY.md`, with the firmware retry setting for metal.

## A node of a stopped workload is stopped, not down (2026-11-15)

- **Changed** `hps-monitor` does not call a node that is a VM of a workload
  whose record says the VM is `stopped` or `suspended` (the builder after
  `hps-workload stop builder`): no ctrl-exec error per call and no
  `UNREACHABLE`. It logs `hps-monitor: host=<fqdn> state=STOPPED
  workload=<name> vm=<vm> ...` at `info` when it first sees it and then every 10
  minutes. After `start` or `resume` the node is a target again. Any other
  recorded state, a missing or unreadable record, or a VM with no MACs
  recorded leaves the node checked as before. New pure functions
  `HPS::Monitor::stopped_hosts`, `workload_records` and `stopped_lines`.
- **Changed** `hps-metrics last` gives such a host `worst` `STOPPED` with
  `stopped` and `stopped_at`; `series` gives `STOPPED` in `_host`.
- **Added** `hps-workload stop` records `stopped_at` for each VM it stops.

## Workload list, images, addresses (2026-11-13)

- **Added** `hps-workload list [--project P] [--json]` (every recorded workload:
  name, project, state, hosts, VM count, first address, created_at), `hps-workload
  images [--json]` (the image catalogue with sizes and sha256), per-VM
  `addresses` in `status` (DHCP leases of the IPS by MAC; empty when none), and a
  `COMMITTED` line in `hps-node resources <host>` (defined guests' vcpus and
  memory on that host, and the free guest memory). New module
  `HPS::Workload::List`. IPS-35 items 2, 3 and 14.
- **Changed** `hps-workload define` refuses a VM image that is not in the
  catalogue, naming `hps-workload images`.
## Destroy removes iSCSI legs; resume after an interrupted create (2026-11-13)

- **Changed** `hps-workload destroy` removes, for every iSCSI leg, the export
  (`iscsi-unexport <iqn>`) and the zvol (`storage-zvol-destroy`) on the leg's
  storage host; `create` records each leg (`host`, `iqn`, `dataset`) in the
  workload record. A storage host that is down leaves its leg pending: destroy
  says `INCOMPLETE`, exits 1 and keeps the record until a later `destroy`
  completes it. Hosts outside the registry are left alone with a note.
- **Added** `hps-workload create --resume --image-written`: the operator asserts
  the image on the root disk is complete; the resume skips `vm-image-write` and
  records it as done (`image_written_by: operator`). The image step is now
  recorded as soon as `vm-image-write` returns.

## Suspend and resume (2026-11-13)

- **Added** `hps-workload suspend <name> [--vm <vm>]` and `resume <name> [--vm
  <vm>]` (both with `--dry-run`, `--json`): a long CPU job in a VM survives a
  planned host reboot. Node scripts `vm-save <vm> --state <path>` (`virsh save
  --running`; refuses a guest that is not running, an existing state file and
  too little free space on the state dataset) and `vm-restore <vm> --state
  <path>` (`virsh restore`, then removes the file; refuses no state file and a
  running guest), both on the ctrl-exec allowlist (needs a node image
  rebuild). The state file is `/<pool>/enc/state/<vm>.save` on the compute
  host's pool (the dataset is created on first use and inherits the
  encryption); a host with no pool refuses. A 40 GB guest takes about 10
  minutes each way on the lab pool.
- **Added** the recorded and reported VM state `suspended` (with `state_file`,
  `saved_at`, `size_bytes`; `status --json` fields otherwise unchanged).
  `start` and `stop` of a suspended VM refuse and point to `resume`; a mirror
  stays assembled while suspended; `resume` runs the VXLAN, mirror-assemble
  and re-define steps `start` runs; `destroy` removes the state file too.

## Per-guest utilisation (2026-11-13)

- **Added** `hps-metrics series <host> --guest <vm>`: per-guest history
  (`cpu_pct`, `rss`, `mem`, `vcpus`, `rd_Bps`, `wr_Bps`, `rx_Bps`, `tx_Bps`) from
  the compute host's `vms` check, bucketed like the host labels; at most 64
  guests per host. `series <host>` lists the guests it has samples for
  (`guests`).
- **Added** `hps-workload status --json`: per VM `utilisation` (latest
  `cpu_pct`, `rss_mib`, `mem_mib`, `vcpus`, `rd_bps`, `wr_bps`, `rx_bps`,
  `tx_bps`, `sampled_at`) from the compute host's newest `vms` sample, or
  `null` with `utilisation_reason` (IPS-35 #13).

## Operator-set boot_bridge (2026-11-13)

- **Added** `hps-onboard assign --host-key NAME=VALUE` (repeatable) and
  `hps-onboard set-key <mac> --host-key NAME=VALUE`: an operator sets an
  allowlisted host key through the operator API. The allowlist is `boot_bridge`
  (`^br-[a-z0-9-]{1,12}$`); other keys are refused with a message naming the
  allowed ones. `assign` writes the key before the node's first converged boot
  (no reboot); `set-key` on an assigned host prints that boot_bridge needs a
  reboot. This lets a nested test cluster host guests on its provisioning
  network (`docs/CLUSTER-CONFIG.md`).

## om3-hb resolves by state; issue text through the input (2026-11-13)

IPS-34 items 16 and 17 (s2 scale test).

- **Changed** `om3-hb` issues also resolve by state. om3 logs "end a send error
  period" only while its daemon runs, so a restarted daemon left the issue open
  and urgent while the peer beat (s2: six issues, about 4 hours). The healer
  (`HPS::IssueHeal`, every watcher poll) runs the node script `osvc-status` on
  the issue's host once 30 s after its last report, then every 60 s, and
  resolves it `by osvc_hb: peer <peer> beating` (resolution by `healer`, action
  `osvc_hb check: osvc-status on <host>`, result the OSVC summary line) when the
  peer is not stale. A stale peer or a silent daemon leaves it open with a
  `check` entry in the trail. The end line still resolves it. The other
  begin/end rule, `storage-path`, has no node-side state reader and keeps the
  end line.
- **New** free text through the operator API: `hps-issues resolve --by -`,
  `note <id> -` and `open --summary -` read the text from standard input (a
  whole sentence, any characters, 4096 bytes at most); the text left out of
  `resolve` and `note` does the same. The ips-admin script `hps-issues-input`
  (`input=raw`: `hps-op --input`) carries it; the token form is unchanged.
  docs/ISSUES.md, docs/OPERATOR.md.
## I/O discovery: the write caps come from measurement (2026-11-13)

IPS-34 items 18 and 18a (owner: caps from discovery, never fixed numbers).

- **New** `hps-storage <host> create` measures each pool disk before it is
  wiped into the pool (node script `storage-pool-create --measure`: 256 MiB
  read, 256 MiB incompressible write with `oflag=direct`, 20 x 4 KiB
  `oflag=direct,dsync` writes) and the new pool (`storage-io-measure`: a
  temporary zvol `<pool>/enc/hps-measure`, 256 MiB write, the same fsync
  probe). `--no-measure` skips it; a failed measurement never fails the create.
- **New** `hps-storage <host> measure` (node script `storage-io-measure`,
  allowlisted, profile node): the pool test and a read test of the pool's disks
  on a host whose pool exists; `--dry-run` says what it would do.
- **New** host registry keys `storage_read_mbps`, `storage_write_mbps`,
  `storage_fsync_ms`, `storage_fsync_max_ms`, `storage_pool_write_mbps`,
  `storage_measured_at` (new type `number`); `hps-storage <host> status` prints
  them, `hps-node resources <host>` prints an `IOBUDGET` line.
- **New** cluster keys `image_write_fraction` (default 0.5) and
  `tenant_write_fraction` (default 0.25): fractions of the lowest
  `storage_pool_write_mbps` of a disk's leg hosts. `hps-workload create` passes
  `vm-image-write --mbps-max N` (no measurement: no pacing and a log line);
  `hps-workload define` fills a disk's missing `mbps_max` and prints it with its
  source (`mbps_max_derived` in the stored definition; an explicit `mbps_max`
  wins).
- **New** `vm-image-write --mbps-max N`: `qemu-img convert -r N*1048576`
  (qemu-img's own rate limit). The first form, convert to `/dev/stdout` into
  a loop of `dd`, wrote 0 bytes on a node (qemu-img cannot write raw to a
  pipe) and failed s1's probe creates on 2026-11-13; replaced the same hour.
- The audit image stays read-only and runs no read test (see
  `docs/CLUSTER-CONFIG.md` "I/O budget").

## Zvol write properties, one-disk pools, host reserve by TYPE, link-speed floor (2026-11-12)

Owner-approved zvol sync/logbias verb; IPS-34 items 12 and 13; the one-disk
storage host.

- **New** `hps-storage <host> zfs-set <dataset> <prop>=<value>...` (node script
  `storage-zfs-set`, allowlisted, profile node): `sync`
  (standard|always|disabled) and `logbias` (latency|throughput) on `<pool>/enc`,
  `<pool>/enc/vm` or a zvol under them, nothing else; a pool root or any other
  dataset is refused (exit 3). Idempotent; the resulting `zfs get -H
  sync,logbias` are the last stdout lines. Through the operator API
  (`hps-op ... hps-storage sch-001 zfs-set c1/enc/vm/x sync=disabled
  logbias=throughput`); the `ips-admin` gate takes the tokens as plain tokens.
- **New** cluster keys `storage_zvol_sync` (standard|disabled, default
  standard) and `storage_zvol_logbias` (latency|throughput, default latency):
  `hps-storage zvol-create` passes them to `storage-zvol-create` as
  `--sync`/`--logbias` (`-o` on the create) and `create` to
  `storage-pool-create` (on `<pool>/enc`), only when not the ZFS default;
  `hps-workload create` goes through `zvol-create`, so there is one path. A key
  outside its enum refuses the op. `disabled` + `throughput` is for a cluster
  whose durability is the cross-host md mirror (the lab DL360: two QLC SSDs,
  every nested write journalled twice): the storage host acknowledges at once
  and flushes per transaction group; a storage host crash loses its last
  transaction group on that leg, the other leg has it and the bitmap resync
  restores it. `docs/CLUSTER-CONFIG.md` "Zvol write properties".
- **New** `hps-storage create` with one `--disk`: a plain single-vdev pool,
  the normal storage-host shape (owner: each SCH gets one disk, the mirror
  runs across the two SCHs, one md leg per SCH). Two to four disks are still
  one mirror. `storage-pool-create` puts `mirror` in only with two or more.
- IPS-34 item 13: `host-reserve-apply` takes its roles from the node's
  registry `TYPE` through the boot channel (`cmd=host_variable`), the image's
  `/etc/hps/roles` only when the host has no `TYPE`; `roles_from=
  registry|image|none` in the record and the `HOST-RESERVE` line. A TCH-only
  node on the converged image keeps the ZFS default ARC and the full guest
  budget (a 6 GiB nested TCH: 4096 MiB to guests, was 2394); an SCH or SCH,TCH
  host is unchanged.
- IPS-34 item 12: `hps-node net-up` refuses every storage and transit network
  of a host whose boot NIC the audit read below the **new** cluster key
  `network_min_link_mbps` (default 1000; 0 disables; an unknown speed
  passes), exit 3, the line naming the NIC, its speed and the key: `the boot
  NIC enp1s0 (rtl8139) is 100 Mb/s, below the cluster's network_min_link_mbps
  1000 (hps-cluster-config set network_min_link_mbps 100 allows it)`. s3's
  tch-004 is the documented case; the lab sets the key to 100 on s3.
- Tests: `test_p2_75_storage_zfs_set.bats` (new), `test_p2_70`, `test_p2_31`
  (options, the one-disk pool), `test_p3_200` (the gate), `test_p3_251` (TYPE
  through the CGI shim); `t/51-storage-zfs-set.t` (new), `t/40`, `t/42`,
  `t/199-net-up.t`.
- roll-out: node image (`storage-zfs-set`, `storage-zvol-create`,
  `storage-pool-create`, `host-reserve-apply`); IPS tree (`HPS::Storage`,
  `HPS::Node`, `HPS::ClusterConfig`, `hps-storage`, the gate).

## IPS-34 drill findings, second pass: vms in one call, CNH mounts through the unit (2026-11-12)

Items 6 (again) and 11 of IPS-34, from s2 and s3 on 2026-11-12.

- `check_vms` runs `virsh domstats --nowait` once per run, with 8 s of
  `nagios-check`'s 10 s, and takes its rates from the sample the previous run
  saved in `/run/hps/check_vms.prev` (the time and one line per guest, written
  atomically). After 601b5b7 each of its two calls had 4 s, which a nested
  libvirtd under I/O load could not meet: "VMS UNKNOWN - virsh domstats timed
  out after 4s" on tch-001/002/003 of s2 (18:28-18:37 UTC) with one running
  guest each while other guests were being created on the same hosts. The
  first run, a saved sample older than 15 minutes or one with no running guest
  in it gives the counts and levels only, with `rates: no previous sample` /
  `previous sample too old` / `no guest in the previous sample` in the text,
  OK; a guest started since the previous run gets levels only; a counter that
  went backwards counts as 0. A slow call is still UNKNOWN, "timed out after
  8s". Labels and the output format are unchanged; the `-i` option is gone (no
  interval). Tests: `test_p3_181_usage_checks.bats` (first run, second run,
  stale, empty, timeout, unwritable state).
- the mounts `cnh-disk-prepare` makes survive it: cause found in ctrl-exec's
  executor (`src/ctrl-exec-executor.c`: every action runs after
  `unshare(CLONE_NEWNS)` and `mount(/, MS_REC | MS_PRIVATE)`, a private copy
  of the host's mount table that ends with the script), so on s2 and s3 stage A
  the prepare reported both mounts and `cnh-ips-bootstrap`, a second later,
  refused "/var/lib/hps-ips is not mounted", until a reboot let
  `hps-cnh-mount.service` mount the disk. Now `cnh-disk-prepare` formats (or
  finds the labelled filesystem) and restarts `hps-cnh-mount.service`
  (synchronous; `restart`, as the unit ran at boot and stays active with no
  disk), then checks `systemctl is-active` and both mounts in PID 1's mount
  table (`findmnt -N 1`), exit 1 with the unit named when either is missing;
  a prepared and mounted disk leaves the unit alone. Every CNH script that
  needs the disk (`cnh-ips-bootstrap`, `cnh-image-load`, `cnh-disk-grow`,
  `cnh-ips-cleanup`, `cnh-ips-run`, `cnh-ips-cluster-bootstrap`) reads PID 1's
  table for the same reason. The script headers and `docs/CONTAINER-HOST.md`
  say why. Tests: `test_p3_171_cnh_disk_prepare.bats` (the unit's mounts, the
  table read, the unit failing or mounting nothing, idempotent),
  `test_p3_174_cnh_ips_bootstrap.bats`.
- roll-out: node image (both items: `node-converged`/TCH for `check_vms`,
  `node-cnh` for the CNH scripts); nothing on the IPS. To check on a CNH: a
  prepare followed by a bootstrap without a reboot.

## IPS-34 drill findings: storage back, om3 after a reboot, vms, net-up race, start noise (2026-11-12)

Scale test phase 4 drills on s1 (IPS stop, pulled SCH disk, SCH power-off);
items 1, 2, 6, 7 and 8 of IPS-34.

- the healer tries at once when storage returns: a `storage-path` issue that
  names a portal resolving (hps-issue-watch), or `hps-storage <host> up`
  finishing (the `storage-up` job after a storage host pairs), sets
  `heal.next_at` = now on the open or healing mirror-leg issues with a leg on
  that portal (marker `leg=` or workload leg spec), trail `retry storage <ip>
  back`. Before, sch-002 was back about 16:37 and the 5-minute backoff step
  held the rejoin until 16:41:31 (issue 20261112-039). Tests: `t/228`, `t/42`.
- new: om3 comes back on a rebooted node. `hps-osvc deliver` records the host
  key `osvc_delivered_at` (an om3 cluster member); after every pairing the API
  queues the new job kind `osvc-deliver <mac>` (work lane, after `net-up` and
  `storage-up`) for a member. A host never delivered to gets nothing; pairing
  never fails on it. Before, sch-002's `osvc_hb` stayed UNKNOWN and its om3-hb
  issues went urgent until a hand `hps-osvc deliver`. Tests: `t/90`, `t/45`,
  `t/207`, `test_p3_199_net_up_hook.bats`.
- `check_vms` asks `virsh domstats --nowait` (libvirtd does not wait for a
  guest's state-change lock, held by an earlier domstats a killed virsh left
  behind: "cannot acquire state change lock (held by
  monitor=remoteDispatchConnectGetAllDomainStats)" on every TCH) and leaves out
  the labels whose values a sample lacks. Each call gets (9 - interval) / 2 s
  (4 s), so both and the interval fit nagios-check's 10 s; a slower one is
  "virsh domstats timed out after 4s" instead of "failed:" with nothing after
  it. Tests: `test_p3_181_usage_checks.bats`.
- one net-up at a time per host: `hps-node net-up` holds an flock on
  `jobs/run/net-up-<mac>.lock` (then each refreshed host's, one at a time).
  tch-004, 13:24: the pairing job and an operator net-up raced, "could not
  create enp1s0.114 / vxlan1100". A second waits up to 300 s, then fails
  saying so. Tests: `t/227`.
- the IPS start logs "OpenSVC (om) not installed" once, at info (it was four
  times at warning): the post-start event listener exited at once, which
  supervisord counted as a failed start and retried three times;
  `startsecs=0`, `startretries=0`, `autorestart=false`. Tests:
  `test_p1_81_start_without_opensvc.bats`.
- roll-out: IPS restart (items 1, 2, 7, 8); node image (item 6). Existing om3
  members need one hand `hps-osvc deliver` each to record `osvc_delivered_at`.

## Issues say how they were resolved (2026-11-12)

Owner: "on the issues, include the resolution action in the resolved log, so
it has issue, then resolved."

- new: every resolved issue carries `resolution` `{at, by, action, result}`:
  by `healer`, `operator <who>`, `log` or `monitor`; the action that fixed it
  (the healer's `mirror-rejoin ... (re-add from bitmap)` or `zpool online ...;
  zpool clear`, an operator's `--by` text, `-` when nothing was done); the
  evidence (`mirror-status clean`, `<vdev> ONLINE, resilver finished`, the
  resolving log line). The healer keeps its last action that worked
  (`heal.last_action`), so a resolve that comes later, from a check, a marker
  or the monitor, still names it.
- the `hps-issue: resolved` syslog line carries the issue (key and summary),
  then the resolution; `hps-issues list --all` shows a resolved row as
  `<summary> → resolved by <by>: <action>`; `show` prints the resolution right
  after the summary, before the trail; JSON has the object. Issues resolved
  before this have none (`-`). Tests: `t/222`, `t/223`, `t/224`, `t/226`.

## Pool disks, om3 heartbeat and swap in the issue register and monitor (2026-11-12)

s1 drill: a disk of s1-sch-001's three-way mirror was hot-unplugged for two
minutes and returned. The pool went DEGRADED and kept serving, but no issue was
opened, and the returned disk stayed REMOVED: storage hosts run no ZED, so
nothing onlines it.

- new: node script `storage-vdev-online <pool> <vdev>` (allowlisted, profile
  node): once `/dev/disk/by-id/<vdev>` exists again and the vdev is REMOVED,
  OFFLINE, FAULTED or UNAVAIL, `zpool online` then `zpool clear`; reports
  `POOL <pool> <health>` and `VDEV <pool> <vdev> <state> resilver=<yes|no>`.
  ONLINE is a no-op; the disk still away is exit 3 "not present"; never
  `zpool replace` or anything destructive. Operator verb
  `hps-storage <host> vdev-online <pool> <vdev>` (through ips-admin and
  `hps-op`). Tests: `test_p3_252_storage_vdev_online.bats`, `t/226-zfs-vdev.t`.
- new issue kinds: `zfs-vdev` from the kernel's `zio pool=<p>
  vdev=/dev/disk/by-id/<disk>-partN error=` lines (keyed host, pool, vdev; the
  flood adds to one issue), healed by `storage-vdev-online` (backoff while the
  disk is away, healing while it resilvers, resolved "by zpool status" when
  ONLINE with no resilver); `zfs-pool` from hps-monitor's zpool WARNING (warning)
  and CRITICAL (urgent) lines, resolved by its OK line or with the pool's last
  zfs-vdev issue once the pool is ONLINE. hps-issue-watch now also follows the
  IPS's own `ips/hps/<date>.log`, for rules marked `from=ips` only (no marker
  is read there).
- new issue kind `om3-hb` (owner: "should we have a status check on om3 hb as
  well?"): om3's `begin a send error period for node <peer>` opens it, keyed by
  host and peer; `end a send error period` resolves it after `settle=30` (an end
  followed at once by a begin, when only the error changed, does not); urgent
  when still open after 10 minutes (`urgent_after=600`). New rule options
  `settle=S`, `urgent_after=S`, `from=ips`.
- new node checks: `osvc_hb` (`check_osvc_hb`: `om daemon status`, read as
  `osvc-status` reads it; WARNING a stale peer, CRITICAL below quorum, UNKNOWN
  om absent or down) on nodes that run om3; `swap` (`check_swap_use`, every
  node, replacing monitoring-plugins' `check_swap`, which ran only where swap
  was configured): used %, totals and swap-in/out rates; no swap is OK
  `swap_total=0`; WARNING at 50% or on swap-in, CRITICAL at 80%. hps-metrics
  shows `util.swap` (used %) and `raw.swap_total_bytes`, `raw.swap_in_Bps`,
  `raw.swap_out_Bps` (the browser's names), outside the compound
  (text marks it `swap*`; JSON `in_compound`). Needs the node image rebuild.
  Tests: `test_p3_253_swap_osvc_hb_checks.bats`, `t/213-hps-metrics.t`.
- fix (s1 drill, sch-002 off): the healer treated every `mirror-rejoin` exit 3
  as needs-human; only a `DIVERGED` line is a human decision now, other
  refusals (`UNREADABLE ...` while the leg's target is down) are retried with
  the backoff.
- fix: the kernel `md/raid1:mdN: Disk failure` rule is gone: it opened a
  second issue (`mirror-leg:<host>:md127`) beside the mdadm marker's, whose
  healer "rejoined" the healthy leg and went to needs-human. The healer only
  rejoins legs that are not active members; none is a failed attempt, retried.
- fix: the watcher acts only on its own cluster's hosts: a line whose host is
  not a registry host sending from one of its own addresses (or the IPS)
  opens nothing. The lab IPS receives s1's forwarded syslog and had opened
  issues for `s1` and `tch-002`.
- fix: the `storage-path` resolve rule never matched a real line: iscsid repeats
  its name in the message, and the login line is `ConnectionN:M to [...] through
  [...] is operational now`. Tests: `t/223-issue-watch.t`, `t/224-issue-heal.t`.
- new: `hps-issues retry <id>` (through ips-admin and `hps-op`): an issue that needs
  a human (or is open or healing) back to open with its heal backoff reset, the
  trail saying `retry by operator <who>`; refused for a resolved issue. Test:
  `t/222-issues.t`.

## Resource isolation: the host first, then limits per VM (2026-11-12)

Owner: "can we set some limits inside the vm's so that they dont interfere
with the base and neighbours. these can be declared in the config. vm host
must be protected primarily so it has enough resource to manage the raid, on
storage so they can run the zfs, and on vm host so it can manage its vm's."
In the lab a builder VM compiling a NixOS image drove the nested storage VMs
to LOAD CRITICAL and the DL360 to 7-9 % memory available.

- new: the host reserve. `host-reserve-apply` (allowlisted node script, run
  at every boot by `hps-host-reserve.service`) keeps the first
  `host_reserve_cpus` CPUs (default 1, 2 on 16+ CPUs) and
  `host_reserve_mem_mib` of RAM (default 10 %, at least 2048) for the host;
  on a storage host it caps the ZFS ARC at `zfs_arc_max_pct` of RAM
  (default 25 %, at least 1024 MiB). `machine.slice` (every guest) gets the
  other CPUs, `CPUWeight=50`, `IOWeight=50` and `MemoryMax` = RAM - reserve -
  ARC cap. On by default; three new cluster keys.
- new: per-VM limits in the workload definition: `cpu_weight`,
  `cpu_max_pct`, `mem_hard_limit_mib`, `io_weight`, and per disk `iops_max`,
  `mbps_max`, passed to `vm-define` as `<cputune>`, `<memtune>`,
  `<blkiotune>`, `<iotune>`. Every guest now gets a memory hard limit
  (RAM + 256 + RAM/16 MiB) and a CPU weight of 100 per vCPU by default.
  Definitions without the fields are unchanged (no new `vm-define`
  arguments, so their recorded create arguments still match).
- new: `vm-start` refuses (3) a guest that would put the running guests'
  memory over `machine.slice`'s limit.
- new: `hps-node resources <host>` (node script `host-resources`,
  read-only) shows the reserve as applied and what the guests hold.
- needs a node image rebuild (two new allowlisted scripts, the boot unit,
  the changed `vm-define` and `vm-start`) on every node. Tests:
  `test_p3_250_resource_limits.bats`, `test_p3_251_host_reserve.bats`,
  `t/225-resource-limits.t`.

## hps-workload stop --force (2026-11-13)

- new: `hps-workload stop <name> [--vm <vm>] --force` passes `vm-stop --force`,
  so a guest that cannot shut down (its root filesystem gone read-only after
  the 06:22 UTC storage stall; `vm-stop` waited 60 s and exited 1) is forced
  off after the graceful wait. Without `--force`, stop still never forces;
  `destroy` forces as before. Test: `t/71-workload-driver.t`.

## storage-zvol-destroy: a guest disk's partition nodes are not "in use" (2026-11-13)

- fix: `storage-zvol-destroy` refused any zvol with rows after the device in
  `lsblk`, so a stopped guest's disk (a partition table, hence partition
  nodes on the host) could never be destroyed: `cluster-down s2` stopped at
  `s2-sch-001`'s first disk, "in use (holders or partitions on the device)".
  Partition nodes alone are now fine; a mounted device or partition, or a
  holder of another type (md, dm, loop) stacked on them, still refuses.
  Needs the node image. Test: `test_p2_71_storage_zvol_destroy.bats`.

## image-fetch: the first create on a host no longer fails at the images dataset (2026-11-13)

- fix: `image-fetch` set the mountpoint of an unmounted `<pool>/enc/images`
  (which mounts it) and then ran `zfs mount`, which failed "filesystem
  already mounted", so the first `hps-workload create` on every host failed
  at step 2/5 and needed `create --resume` (the demo rehearsal on the lab,
  2026-11-12 21:02 UTC). It now mounts only when the dataset is still
  unmounted after the set. Test: `test_p3_22_image_fetch.bats` (the zfs shim
  now mounts on set and refuses a second mount, as ZFS does).

## hps-op prints the reply's text as UTF-8 (2026-11-12)

- fix: `hps-op` decoded the API's JSON reply to characters and printed the
  tool's stdout and stderr bare, so a non-ASCII character (the `→` of
  `hps-issues list --all`) warned "Wide character in print". Both are now
  encoded as UTF-8 on output; `--json` still prints the raw reply.

## A transit network may set its own MTU (2026-11-12)

- new: a purpose-transit layout network takes `mtu` (576-9000, default
  9000). net-up gives the TCHs their transit address at that MTU, and a VXLAN
  over it defaults to it less 50; a VXLAN `mtu` above that is refused at
  validation. Scale test s3 has a compute host with an emulated rtl8139, which
  cannot do jumbo frames; with transit fixed at 9000 its net-up failed and the
  cluster's client network could never be whole. Tests: `t/202-vxlan.t`.

## Two noise fixes from the limits rollout (2026-11-12)

- fix: a node asking the boot channel for an unset cluster key (the optional
  `host_reserve_cpus`, `host_reserve_mem_mib`, `zfs_arc_max_pct`, which fall
  back to defaults) logged an ERROR on the IPS at every boot. A missing
  cluster key is an expected absence: still 404, now logged at info. Test:
  `test_p1_120_cgi_status.bats`.
- fix: `osvc_hb` was UNKNOWN every cycle on a node that has om3 installed but
  was never joined to an om3 cluster (the lab DL360). With no cluster CA
  (`/etc/opensvc/namespaces/system/sec/ca.conf`) and no daemon answer it is now
  OK "om3 not configured on this node"; a joined node whose daemon does not
  answer stays UNKNOWN. Needs the node image. Test:
  `test_p3_253_swap_osvc_hb_checks.bats`.

## mirror-rejoin heals a leg md still lists as faulty (2026-11-12)

- fix: with `--failfast` md keeps a lost leg listed as `faulty`, and when its
  target returns iscsid revives the same device. `mirror-rejoin` matched that
  entry as "already a member" and did nothing, so the IPS healer would retry
  for ever. A faulty entry is now not a member: after the divergence check it
  is removed (`mdadm --remove`), then re-added from the bitmap. Test:
  `test_p3_13_mirror_ops.bats`.

## Mirror legs fail fast: an outage, not a stall (2026-11-12)

Owner ruling: "i dont expect network timeouts of 15s - that then should
justify outage, rather than stall ... because apps can handle outage, not a
blocking delay". HPS ran open-iscsi's defaults, so I/O to a lost iSCSI leg
was queued for 120 s (`replacement_timeout`) before md failed the leg, and
every guest on the mirror blocked that long. And `mirror-stop` never logged
out, so after a workload destroy the initiator retried the gone targets
forever (about 70 failed logins per storage host).

- `leg-resolve` writes the session timeouts into the node record before every
  login (`ISCSI_TIMEOUTS`, one place): `replacement_timeout=15`,
  `noop_out_interval=5`, `noop_out_timeout=5`, `login_timeout=15`. The
  compute profile appends the same to `iscsid.conf`
  (`services.openiscsi.extraConfig`).
- md failfast: `mirror-create --failfast` on both legs, `mirror-assemble` sets
  it per member through sysfs after assembly (older mirrors too),
  `mirror-rejoin --re-add --failfast`. `--write-mostly` unchanged.
- `mirror-stop` logs out each `iscsi:` leg of the mirror and deletes its node
  record (also when the mirror is not assembled); `mirror-detach-leg` does the
  same for the detached leg. A local leg is untouched; no session is fine.
- new: `hps-md-event`, the mdadm monitor's `PROGRAM` on compute nodes (was
  coreutils `true`): one `logger -t hps-issue` line, `HPS-ISSUE open
  kind=mirror-leg ...` on Fail / FailSpare / DegradedArray and `HPS-ISSUE
  resolve kind=mirror-leg ...` when the mirror is clean again, for the IPS
  issue watcher (`docs/WORKLOADS.md` "Losing a leg").
- Needs a compute (TCH) node image rebuild and a reboot of the compute nodes.

## Issue register, log triggers and mirror-leg self-healing (2026-11-12)

A lost mirror leg was only a line in a node's log: nothing on the IPS recorded
it as a problem still to be addressed, and nothing brought the leg back. The
owner asked for a register of issues that may be fixed automatically but
leave a trail, fed by urgent markers caught in the logs.

- new: the issue register, `HPS::Issues`: one JSON record per issue in
  `clusters/<cluster>/issues/<id>.json` (id `<YYYYMMDD>-<seq>`), keyed by kind
  and key fields; a second report of an unresolved key adds to its trail (a
  count, not a line per repeat), a report after resolve is a new issue naming
  the previous one; resolved issues are kept. States open, healing,
  needs-human, resolved; severity warning or urgent; an append-only trail.
  Secret-looking texts are refused or stored as `[redacted]`.
- new: `bin/hps-issues` (`list [--all] [--json]`, `show`, `open`, `resolve`,
  `note`), an ips-admin tool open for all five verbs through `hps-op`.
- new: `lib/hps-issue-rules.conf`, the triggers: the generic
  `HPS-ISSUE open|resolve kind=<kind> k=v...` marker (mirror-leg keyed by host
  and mirror), the kernel `md/raid1 ... Disk failure` line, and repeated iscsid
  connect failures (storage-path) with their recovery line.
- new: `bin/hps-issue-watch`, supervisor program `hps-issue-watch` (root):
  follows every node's syslog file from its end (offsets kept in
  `issues/.watch-state.json`, resumed when at most 300 s old; no replay of
  older lines), applies the rules, and heals mirror-leg issues through the
  runner: `mirror-status`, then `mirror-rejoin <mirror> --leg <spec>` of the
  missing leg (specs from the workload record), first after 30 s, then 60 s,
  2 min, 5 min, every 15 min (urgent at the cap); exit 3 (DIVERGED) is
  needs-human and never retried; resolved by the node's resolve marker or by
  `mirror-status clean`. rsyslog files its output under
  `ips/hps-issue-watch/`. docs/ISSUES.md.

## Guest seed: cloud-init NoCloud for workload VMs (2026-11-12)

The scale test's probe guests (Debian generic cloud image) booted with no
configuration: no address on the client network and no probe program. There
was no way to hand a guest its first-boot configuration.

- new: a VM in a workload definition may carry `"seed": {"user_data",
  "network_config", "meta_data"}`. The loader checks it: strings only (a
  number, boolean, null, list or object is refused), no NUL, `user_data`
  required, at most 64 KiB / 16 KiB / 4 KiB (UTF-8 bytes); a `boot: network`
  VM may not have one.
- new node script `vm-seed-write <vm> --disk <dev> [--partition 1]`,
  allowlisted under profile node with `input = raw`: the seed as JSON on
  stdin, partition found read-only (`partx -g`), ext4 checked (`blkid -p`),
  mounted through a loop device at its offset, `/var/lib/cloud/seed/nocloud/`
  `user-data`, `meta-data` (default instance-id and local-hostname from the VM
  name), `network-config` written mode 0600, unmounted. Refuses (3) a guest
  that is not shut off, no such partition, not ext4, no `/etc`, and a symlink
  anywhere on the seed path. No new node package: util-linux and jq are
  already in the image.
- `create` runs it right after `vm-image-write` (resume key `seed:<vm>`), the
  seed as the run's input (never an argument, never logged; `--dry-run` shows
  sizes and sha256 only), and records `seed_sha256`; `status` prints `seed:
  changed since create` when the definition's seed differs. A changed seed
  needs destroy, define `--replace` and create (cloud-init reads it once).
- `HPS::Workload` passes a step's input to the runner (it always sent none).
- needs a node image rebuild (the new allowlisted script) on every compute
  host that runs a seeded VM.

## vm-disk-hotplug: the pulled drive of a failure drill (2026-11-12)

- new: node script `vm-disk-hotplug <vm> detach|attach <target>`. `detach`
  saves the running guest's `<disk>` element for that target (`virsh dumpxml
  --xpath`: source, driver, serial, so `/dev/disk/by-id` in the guest is the
  same afterwards) and unplugs it live; `attach` plugs back only that saved
  element. Live only; the boot disk is refused. For the scale test's
  "detach one of s1-sch-001's three disks" drill. Tests:
  `test_p3_222_vm_disk_hotplug.bats`, `test_p3_26_vm_wiring.bats`.

## VXLAN passes the node firewall (2026-11-12)

- fix: the NixOS firewall (on by default) dropped VXLAN's udp 4789, so
  guests on a client VXLAN reached no peer (s1's probes: `peers=0/3`, while
  bridges, VXLAN links, FDB and transit addresses were all in place).
  `net-vxlan-ensure` now keeps a chain `hps-vxlan`, jumped to from `nixos-fw`
  for udp 4789, with one accept per peer (`-s <peer> -d <local>`). Rules are
  added, never removed; without `nixos-fw` nothing is done. Needs the new node
  image on every TCH. Test: `test_p3_201_net_vxlan_ensure.bats`.

## hps-node net-status: a host's bridges and VLANs through the operator API (2026-11-12)

- new: `hps-node net-status <host>` runs the node script `net-status`
  (read-only: bridges, VLAN sub-interfaces, members, addresses) and prints
  its output. s1, probes on the client VXLAN reporting `peers=0/3`: the
  operator had no way to see a node's network state. Test:
  `t/199-net-up.t`.

## hps-workload console: a guest's serial console through the operator API (2026-11-12)

The scale board must read each probe's line without a tenant network touching
the platform; `vm-console-log` existed on the nodes but nothing on the IPS
called it.

- new: `hps-workload console <name> [--vm <vm>] [--lines N] [--json]`:
  `vm-console-log` on each VM's compute host, read-only, in every recorded
  state. Control characters and escape sequences are removed. Exit 0; 4 when
  the one VM asked for has no log; 1 when any VM's log could not be read.
- open through the `ips-admin` gate and `hps-op` as `hps-workload status`
  is (plain tokens); the wiring test proves it. Needs only the IPS's
  hps-system tree (no node change).

## hps-log --min-level: warnings and errors at the source (2026-11-12)

The owner asked for the browser's log to open on a filtered view (a host's
warnings and errors) with the full log one click away, and for the filtering
to happen on the IPS rather than in the page.

- new: `hps-log host|ips --min-level warning|error`: only lines of that level
  or worse (level as read from the text; a redacted line is info and never
  shown); `--lines` counts the lines that pass, so the newest 50 warnings
  reach back further than the newest 50 lines. The JSON names `min_level`.
- the ips-admin gate already passes the option (a plain token); the wiring
  test now proves it. An IPS without this change refuses the option (usage,
  exit 2): the browser then shows the full log with a note.

## hps-metrics: monitor results and utilisation per host (2026-11-12)

The owner asked for a low-resolution utilisation indicator per machine in the
browser, with the separate resources on a click. The monitor's results were
only in syslog; no read verb gave them, so the browser's health badge could not
read the monitor either.

- new: `hps-metrics last <mac|hostname|ips|all>`: each host's newest monitor
  result (checks, state, text, perfdata, unreachable) with its utilisation;
  `hps-metrics series <host|all> [--hours N] [--step S]`: utilisation per time
  bucket (max within a bucket, last state per check). Utilisation: cpu busy,
  mem 100 - available, load per core x 100 (capped), disk the worst used or
  inode %, pool the worst capacity; compound = their max. diskio busy is shown
  but not in the compound; net has no capacity and is throughput only
  (docs/MONITORING.md).
- new: an ips-admin tool; the gate opens `last` and `series` only.
- changed: `HPS::Log` takes a per-call scan budget (`max_scan`); its own stays
  64 MiB.

## Pairing survives a cluster booting at once; guests stop in storage order (2026-11-12)

Incident 2026-11-12 09:27 UTC, s1 after a host reboot: six nodes asked to pair
at once. The approval jobs waited behind sch-001's 30 s `storage-up` in the one
serial job runner, the approver gave up and answered a bare 403, the first
approval closed the pairing window under the other five, and their retries came
after their own 300 s windows. Each VM had to be rebooted by hand. In the same
shutdown, s1's SCH VMs stopped before its TCH VMs and the probes' md mirrors
lost both iSCSI legs.

- changed: `hps-jobs` runs the pairing kinds in their own lane beside the work
  lane (one job at a time in each); an approval never waits behind a storage,
  net or workload job. One approval waits at most
  `CTRL_EXEC_PAIR_REQUEST_TIMEOUT` (300 s, equal to the node's
  `HPS_PAIR_TIMEOUT`) for its jobs (ADR 0006).
- new: the pairing API says why: 200 `paired`; 503 `pending`,
  `unknown_request`, `no_request` (retry); 410 `outside_window` (reboot); 403
  `reboots_exhausted`, `refused` (stop). The body carries `reason`, `details`,
  `window_left`, `last_boot_at` (ADR 0002, amendment 2026-11-12).
- changed: the pairing listener stays open while another host is within its
  own window and unpaired; check 3 (the per-host window) is unchanged.
- new: `hps-pair` retries after 5, 10, 20, 40, 60, 60 ... s within the window,
  reboots into netboot on 410 (at most 3 times, host key `pair_reboots`), and
  on 403 exits 3, which `hps-node-init` and `hps-audit-pair` do not restart
  (`RestartPreventExitStatus = 3`). After the last reboot the IPS records
  `pair_failed_at`; `hps-monitor` logs `state=PAIR_FAILED` and
  `hps-ips-check` a WARN `pairing`. A pairing clears both keys.
- changed: a storage provider (a `boot: network` VM with disks: a nested SCH
  or IPS) defaults to workload priority 1 and, at one priority, starts first
  and stops last. `vm-start --priority N [--provides-storage]` records the
  order on the node, and `hps-shutdown-storage` (every poweroff and reboot,
  `node-poweroff` included) stops guests priority 5 first, consumers before
  providers (docs/WORKLOADS.md "Stop order on a node").
- tests: `t/207-jobs-pairing-lane.t`, `t/208-pair-failed-monitor.t`,
  `t/209-workload-stop-order.t`, `test_p3_210_pair_retry.bats`,
  `test_p3_211_pair_window.bats`, `test_p3_212_guest_stop_order.bats`; the
  hps-ips-check pairing case in `test_p3_90_ips_check.bats`.
- not done: the dispatcher listener is still one for the IPS and an open while
  it runs does not extend it (IPS-17): a host that boots late in another
  host's window can find it stopped early, and then gets its window back only
  through the reboot.

## A full CNH state disk can be recovered, and VM disks grown (2026-11-12)

Lab 2026-11-12: a bootstrap of a new pin filled cnh-001's 20G disk (the s1 IPS
state); the inner IPS's tools could no longer run, so its `hps-pins prune` was
impossible and nothing in HPS could free space or grow the disk.

- new: `cnh-ips-cleanup [--dry-run]` (CNH node script): removes `*.part` files
  under `/var/lib/hps-ips` and incomplete pins (no `SHA256SUMS`, or a profile
  without `boot.json`), never the latest pin, nothing else; reports the bytes
  freed and the space free.
- new: `cnh-ips-bootstrap` checks the free space before the first download and
  refuses (3, nothing fetched) when it is less than the bytes still to fetch
  plus a margin of 10% of the disk or 1 GiB, whichever is larger; the refusal
  names both numbers.
- new: growing a VM's disk in three node scripts. `storage-zvol-grow
  <pool>/enc/[vm/]<name> <size>` (`zfs set volsize`; only grows, refuses a
  shrink or an unknown dataset), `vm-disk-resize <vm> <target|/dev/zvol path>`
  (`virsh blockresize` to the zvol's size, for the running guest) and, on a
  CNH, `cnh-disk-grow` (`resize2fs`, online). `hps-storage <host> zvol-grow`
  (`HPS::Storage`) and `hps-workload grow-disk <workload> <vm> <disk> <size>`
  (the first two, for a single-leg local disk) drive them from the IPS.
- docs: `docs/CONTAINER-HOST.md` "When the state disk fills",
  `docs/WORKLOADS.md` (grow-disk), `docs/VM-LIFECYCLE.md` (vm-disk-resize).
- tests: `test_p3_174_cnh_ips_bootstrap.bats` (space check),
  `test_p3_206_cnh_ips_cleanup.bats`, `test_p3_207_cnh_disk_grow.bats`,
  `test_p3_208_storage_zvol_grow.bats`, `test_p3_209_vm_disk_resize.bats`,
  `test_p3_200_ips_admin_datasets_and_define.bats`, the wiring tests, and
  `t/206-disk-grow.t`.

## Disk checks: every persistent filesystem and pool, nodes and IPS (2026-11-12)

- new (node image): `check_fs`, space and inode use, WARNING at 80% used,
  CRITICAL at 90%. Checks `disk_var_lib_containers` and
  `disk_var_lib_hps_ips` (container hosts: the CNH state disk),
  `disk_var_lib_hps_builder` (builders) and `disk_other` (every other
  persistent local filesystem, every node); `zpool_cap`
  (`check_zpool -m cap`, pool capacity) on storage nodes. Takes effect with a
  new node image.
- new (IPS): hps-monitor also checks the IPS's own resources and log
  filesystems each tick (host `ips.<domain>`, checks `disk_resources`,
  `disk_log`), and grades the nodes' disk checks again with the new cluster
  keys `monitor_disk_warn_pct` (default 80) and `monitor_disk_crit_pct`
  (default 90), so a threshold change needs no image.
- change: hps-ips-check `disk resources` and `disk log` WARN at
  `monitor_disk_warn_pct` used and FAIL at `monitor_disk_crit_pct` (was: below
  15% and 5% free), inodes included.
- tests: `test_p3_207_disk_checks.bats`, `t/207-monitor-disk.t`; p3_90 and
  `t/101-hps-monitor.t` updated.

## hps-log: read a host's or the IPS's recent syslog (2026-11-12)

- new: `hps-log host <mac|hostname>` and `hps-log ips` (`--lines N` up to
  500, `--since MINUTES`, `--grep WORD`, `--json`), an ips-admin tool, so it
  works through `hps-op`. A host's lines come from every address the registry
  knows for it (its `IP` and the addresses its stored audit recorded), merged
  by time, newest last; each line has a level (error, warning, info) read from
  its text. Read-only.
- security: a line that may carry a secret is printed as `[redacted]`: any
  word matching the cluster-config secret-name rule, a PEM marker, an operator
  token or 64 hex digits; `--grep` matches after redaction
  (`docs/LOGGING.md`).
- tests: `t/206-hps-log.t` (temp log tree and registry),
  `test_p3_206_hps_log_wiring.bats` (allowlist, wrapper, gate: `host` and
  `ips` only).

## Workload start works on nodes with an older vm-start (2026-11-12)

- fix: `hps-workload start` passes `vm-start <vm> --priority N
  [--provides-storage]`. A node on an older image does not know those options
  and exits 2 (usage), so every start on the lab's sch-001 failed after the
  stop-order change landed. On exit 2 the IPS now retries once with the plain
  `vm-start <vm>`, logs a notice and adds a note. The guest starts with no
  stop-order record until the node's image is updated. Other failures are not
  retried.
- tests: `t/209-workload-stop-order.t`.

## Node script runs may take longer than a minute (2026-11-12)

- fix: the dispatcher waited 60 s (ctrl-exec's default `read_timeout`) for a
  node agent's reply, so `vm-image-write` of a 4G probe disk on s1 failed with
  "read timeout after 60s" while the write went on. IPS bring-up now appends
  `read_timeout = 900` (`CTRL_EXEC_AGENT_READ_TIMEOUT`) to ctrl-exec.conf once;
  a value already there is kept.
- tests: `test_p2_62_api_bring_up.bats`.
- fix: `hps-run.sh --json/--input` calls ctrl-exec-cli, whose own wait for the
  API is 120 s by default; s1's image writes finished one second after it gave
  up. hps-run now sets `CTRL_EXEC_TIMEOUT` to `CE_RUN_TIMEOUT` (900) unless
  the caller set it (an environment variable, so an older client is not
  broken by an unknown option). Test: `test_p2_64_hps_run_api_defaults.bats`.
- fix: `hps-workload destroy` passes `vm-stop <vm> --force`: a guest that does
  not shut down within the graceful wait is forced off instead of blocking the
  destroy (s1's probe-tch-003). `stop` still never forces. Test:
  `t/71-workload-driver.t`.

## repo update orders pre-release tags correctly (2026-11-12)

- fix: repo update's newest-release check ranked every pre-release kind the
  same and compared only the number, so om3 `v3.0.0-alpha111` was reported as
  NEWER than the pinned `v3.0.0-rc62`. Within one version the order is now
  alpha < beta < rc < final, then the number.
- tests: `test_p3_204_repo_scripts.bats` (alpha and beta tags among the rcs).

## om3 v3.0.0-rc62 (2026-11-12)

- change: om3 follows the newest release tag (ruling 2026-11-09): v3.0.0-rc62
  (e29c763) replaces rc60. The vendorHash is unchanged; the Go module set is
  the same.

## flake.lock committed: builds are reproducible from the repository (2026-11-12)

- new: `flake.lock`. nixpkgs is locked at `ac588ef1c914` (2026-11-08), the
  revision every pin so far was built from. om3-src is at v3.0.0-rc60
  (`4ff6def`), ctrl-exec-plugins at v0.3.11 (`b30aafe`), and ctrl-exec at
  github main `3d307e6` (the lab builds with its local checkout through
  `CTRL_EXEC_FLAKE`). A build from the site repository with no upstream no
  longer depends on whatever revision a fetcher cache resolved `nixos-26.05`
  to.
- change: `nix/build.sh` always passes `--no-write-lock-file`, so a build never
  rewrites the committed lock, even with an `--override-input`.
- tests: `test_p1_40_build_sh.bats`.

## Site repository, stage 1: on the builder's disk, signed (2026-11-12)

- new: the site repository (docs/REPOSITORY.md, plans/ips-repository.md),
  for now the builder's disk: a signed Nix binary cache in
  `/var/lib/hps-builder/repo/nix-cache` (zstd), served read-only on port 8091
  by `hps-repo-http` with its public key `repo.pub`; pins stay in `out/` on
  8090. The signing key is made on the node at first use and stays in
  `/var/lib/hps-builder/keys` (never served).
- new: node scripts `repo-seed <ips|url> <paths-sha256>` (import a binary
  cache: NARs checked against their narinfo hashes on import, re-hashed with
  `nix store verify --no-trust`, then signed; `--no-check-sigs` for this
  import only), `repo-update <source-sha256>` (through the egress proxy:
  substitute what the builds would fetch, build only the fixed-output inputs,
  name the hosts of a failed fetch, report pinned inputs with a newer release
  tag) and `repo-status` (key, cache counts, the packages HPS built with their
  signature, pins, last job, newer inputs).
- changed: `builder-build` builds from the repository and the local store
  alone, with no proxy, unless `--upstream`; whatever the build fetched or
  produced is signed into the repository, after a failed build too.
  `hps-builder-run` takes `--mode build|update|seed`; `nix/build.sh` appends
  `BUILD_CACHE_PARAMS` to its cache URL.
- new: IPS tool and ips-admin script `hps-repo status|seed|update|build`
  (`HPS::Repo`), on the host of the cluster key `repo_host` (refused when
  unset); status stores the repository key as `repo_nix_pubkey` when empty
  and refuses a different one; `repo_upstream` (default false) lets repo build
  use upstream.

## Image builder on a cluster node; published files proved on disk (2026-11-12)

- new: Nix profile `node-builder` (`nix/modules/profiles/builder.nix`, role
  `BLD`), booted for host profile `BUILDER`; built by default by
  `nix/build.sh`. The node base without om3; a build store of its own on a
  local disk (`/var/lib/hps-builder/root/nix`, used in a private mount
  namespace with the disk store at `/nix`); `hps-builder-http` (darkhttpd,
  read-only, port 8090) serves its outputs. docs/BUILDER.md.
- new: node scripts `builder-disk-prepare <device>` (ext4 labelled
  `hps-builder`, blank devices only, never reformats), `builder-build
  <source-sha256> [--profiles] [--input NAME=SHA256]` (fetches and checks the
  source tarball from the IPS, starts the transient unit `hps-builder-build`
  running `hps-builder-run`) and `builder-status`; boot unit
  `hps-builder-mount`.
- new: cluster key `egress_proxy` (`http://<host>:<port>`) becomes `hps.proxy=`
  on the `node-builder` command line only; the builder's one way out.
- new: role type `BLD` (`hps-onboard assign --type BLD`, OS seed
  `hps_types`).
- new: `hps-cnh-publish --source-only` writes the hps-system tarball alone and
  prints `SOURCE <sha256> <url>`; `hps-pin-fetch --from <builder> --pin <pin>
  [--latest]` (`HPS::PinFetch`) pulls a pin from a builder, checks that
  SHA256SUMS, boot.json and ipxe.json agree, reads every file back with
  O_DIRECT until it gives the listed hash, proves it again in place and
  requires `hps-pins verify`; a pin that never proves is moved aside, never
  published.
- changed: `nix/build.sh` reads every store original and every published copy
  with O_DIRECT, writes a copy again when they differ (3 tries), and records
  that proved hash in boot.json, ipxe.json and SHA256SUMS instead of hashing
  the copy once more (IPS-33 #3, #3b; the first build with it, 2026-11-12,
  re-copied an initrd whose first copy gave an I/O error on read-back).

## VXLAN workload networks over the transit VLAN (2026-11-12)

- new: layout kind `vxlan`, `{"kind": "vxlan", "vni": 1-16777215, "over":
  "<purpose-transit network>", "bridge": "br-...", "purpose": "workload",
  "mtu"?: 576-8950}`; VNIs unique, no `cidr`, `vlan`, `nic` or `uplink`;
  MTU by default the transit MTU less 50 (8950). VXLAN is the default for
  virtual networks between client hosts, on the cluster's transit VLAN (owner
  ruling 2026-11-10, `plans/networking.md`).
- new: node script `net-vxlan-ensure <vni> <bridge> --local <ip> [--peer
  <ip>]... --mtu <N>`, allowlisted on every node image. It builds
  `vxlan<vni>` (`local`, `dstport 4789`, `nolearning`) in the bridge, one
  all-zero MAC FDB entry per peer, the MTUs, links up; idempotent, a changed
  peer list replaces the entries exactly; refuses when the local address is
  not on the host or the transit link's MTU is too small.
- new: `HPS::Vxlan`: transit hosts (TYPE TCH, NixOS) at their transit address
  (the host-address rule of `net-up`), the peers of a host (every other one)
  and the node call.
- new: `hps-node net-up` on a TCH builds every vxlan network after the transit
  address and refreshes the other TCHs' peer lists (`refresh` lines; a failed
  refresh is reported and does not change the exit status). It runs after
  every pairing, so the networks survive reboots and follow TCHs joining.
- new: `hps-workload create` and `start` run `net-vxlan-ensure` on the compute
  host for each vxlan net of a VM (before `vm-define` / the VM's start steps);
  a compute host that is not a transit host refuses the plan.
- change: `net-bridge-ensure` lists and skips vxlan networks.
- docs: `docs/CLUSTER-CONFIG.md` (the kind, the script, net-up),
  `docs/WORKLOADS.md` (a VM on a vxlan network).
- tests: `t/202-vxlan.t`, `test_p3_201_net_vxlan_ensure.bats`, a vxlan case in
  `test_p3_166_fabric_bridge.bats`.

## Zvols and workload definitions through the operator API (2026-11-11)

- new: `ips-admin-exec` passes a `/` for `hps-storage` in exactly the dataset
  forms `hps-storage` validates (`<pool>/enc`, `<pool>/enc/<name>`,
  `<pool>/enc/vm/<name>`; `^[a-z][a-z0-9_.-]*/enc(/(vm/)?[A-Za-z0-9_-]+)?$`,
  `HPS::Storage` `$DS_RE`), so an operator can `zvol-create`, `export`,
  `unexport` and `zvol-destroy` through the operator API. No `..`, no leading
  `/`, no other slash; every other refusal unchanged, and no other tool takes
  a dataset.
- new: `hps-workload define <name> [--replace] [--dry-run] [--json]` writes
  `workloads/<name>.json` from the JSON on stdin, checked by the same code
  `create` loads a definition with; refuses an existing definition without
  `--replace` and `--replace` while the workload exists; temp file and rename,
  mode 0664 and the directory's group (a replaced file keeps its own).
  `hps-workload show-definition <name>` prints the stored JSON.
- new: ips-admin script `hps-workload-define` (`input=raw`), mapped to
  `hps-workload define <name>` like `hps-cluster-config-apply`; one name and
  only `--dry-run`, `--replace`, `--json`. In `IPS_ADMIN_SCRIPTS` and
  `IPS_ADMIN_RAW_SCRIPTS`, so the agent's `scripts.conf` and the auth hook's
  `hps-operator.conf` list it.
- docs: `docs/OPERATOR.md` (dataset arguments; defining and creating a
  two-leg workload through `hps-op`), `docs/WORKLOADS.md` (define,
  show-definition).
- tests: `t/200-workload-define.t`,
  `test_p3_200_ips_admin_datasets_and_define.bats`; script counts in
  `test_p3_190`, `test_p3_192`.

## Workload start after a compute host reboot (2026-11-11)

- fix: `hps-workload start` brings a workload back after its compute host
  rebooted. The node runs from RAM, so libvirt's VM definitions were gone and
  `start` failed (`vm-start exited 4: ... is not defined`) with no way out
  (`create --resume` had nothing to resume). `start` now runs `vm-status`
  before each `vm-start`; a VM that is not defined is re-defined with
  `vm-define`, built by create's own argument builder from the definition and
  the record, with the recorded MACs (`--mac` per NIC), the same disks and
  legs, NIC VLAN settings and SMBIOS, and no zvol create or image write. A
  definition edited since create refuses the re-define (3) and names the
  difference. The re-define is a plan step, listed in `--dry-run`.
- new: the workload record keeps each VM's `vm-define` arguments (`define`)
  from create, and the MACs of a `boot: disk` VM (`macs`, read with
  `vm-status`), so later re-defines keep the VM's identity.
- tests: `t/201-workload-start-redefine.t`; start call lists in
  `t/71-workload-driver.t`, `t/72-hps-workload-cli.t`,
  `t/76-workload-network-boot.t` include the `vm-status` step.

## Host addresses on storage and transit VLANs (2026-11-11)

- new: NixOS nodes get an address on each storage network and, for TCH hosts,
  on the transit network (scale test phase 2: until now only the boot NIC had
  one, so an SCH could not export iSCSI on its storage VLANs and TCHs could not
  reach each other on transit). Address rule, no new state: the host part of
  the provisioning address inside the target subnet, modulo its size
  (`HPS::ClusterConfig::vlan_host_address`); network, broadcast and gateway
  refused. s1: sch-001 10.11.0.153 gets 10.113.0.153 (storage A, VLAN 113),
  10.113.1.153 (storage B, VLAN 114) and, as a TCH, 10.11.2.153 (transit,
  VLAN 112).
- new: node script `net-vlan-address <parent-iface|boot> <vlan> <ip>/<prefix>
  [--mtu N]`, allowlisted on every node image (`hps-ctrl-exec.nix`). It makes
  `<nic>.<vlan>` and gives it the address and MTU through a systemd-networkd
  `.network` file (`05-hps-vlan-<link>.network`, ahead of hps-net's MAC
  match), raises the parent's MTU when lower, and is idempotent.
- new: `hps-node net-up <host> [--dry-run] [--json] [--wait SECONDS]`, one
  `net-vlan-address` call per network; also open to operators through the
  `hps-node` ips-admin script. New job kind `net-up <mac>`, queued by the API
  after every pairing of a NixOS SCH or TCH host, before `storage-up`, so a
  rebooted node gets its addresses back on its own.
- tests: `t/198-vlan-host-address.t`, `t/199-net-up.t`, `t/45-jobs.t`,
  `test_p3_198_net_vlan_address.bats`, `test_p3_199_net_up_hook.bats`.

## om3 membership through the operator API (2026-11-12)

- new: `hps-osvc status <host>` runs the read-only node script `osvc-status`
  and passes its output and exit through (0 healthy, 2 a peer stale, 1 om not
  answering). `hps-osvc` is an ips-admin tool, so an operator can now check a
  cluster's om3 membership through its own operator API. Before, only the IPS
  itself could run `osvc-status`.
- tests: `t/90-hps-osvc.t`.

## A thin compute host caches workload images in RAM (2026-11-12)

- fix: a VM whose legs are all remote, on a compute host with no pool of its
  own (a thin TCH), failed its first create step: "cannot create
  's1/enc/images': no such pool 's1'". Such a host now caches the base image in
  `/run/hps/images`, which `image-fetch` may create (mode 0700). Any other
  missing `--dest` is still refused. A host with a pool keeps
  `/<pool>/enc/images`.
- tests: `t/71-workload-driver.t`, `test_p3_22_image_fetch.bats`.

## Images and ctrl-exec-cli reach an inner IPS (2026-11-12)

- new: `hps-cnh-publish --image NAME` adds a catalogue image
  (`images/NAME.qcow2` and `NAME.sha256`) to the container host manifest, and
  `cnh-ips-bootstrap` accepts `srv/hps-resources/images/` paths. An inner IPS
  can then run disk-boot workloads (the scale test's probes). A symlinked or
  missing image is refused.
- change: the manifest's default packages are the ctrl-exec tarball and the
  ctrl-exec API plugins package (`ctrl-exec-cli`). `hps-run` sends every node
  call through that CLI, so an inner IPS without it ran no node script at all
  (IPS-31 #1).
- tests: `t/171-cnh-publish.t`, `test_p3_174_cnh_ips_bootstrap.bats`.

## Storage networks on any VLAN (2026-11-11)

- change: `network_storage_base_vlan` takes 2 to 4094 (was 31 to 99), in
  `hps-cluster-config`, the interactive menu and `050-set-storage-network.sh`.
  31 stays the default and the conventional range. A per-cluster VLAN plan,
  such as the scale test's storage A and B on 113 and 114, no longer has to
  fit under 100. A base VLAN above 255 has no `10.<vlan>` default subnet base,
  so `network_storage_subnet_base` must be given; it is an error, where it used
  to derive nothing without a word.
- tests: `t/81-cluster-config-validate.t`.

## workload-destroy is no longer a job kind (2026-11-11)

- removed: `workload-destroy` from the root job queue (`HPS::Jobs` and
  `hps_job_validate`). It was the one destructive kind that anything able to
  write the queue (group `hps`, the web user) could request, and the signed
  approval that guarded it is gone. Owner ruling 2026-11-11. Destroy runs
  only as `hps-workload destroy`: root on the IPS, or an operator through the
  operator API. ADR 0007, SECURITY.md and WORKLOADS.md updated.
- tests: `t/73-jobs-workload-kinds.t`, `t/45-jobs.t`,
  `test_p3_50_workload_jobs.bats`,
  `test_p3_96a_workload_destroy_keeps_definition.bats`.

## Authorisation is ctrl-exec's: signed approvals removed (2026-11-11)

- removed: HPS's own signed-approval layer (owner ruling 2026-11-11: "the
  approval isnt required in the lab. for any real use, ctrl-exec will control
  who does what"). ctrl-exec's script allowlists and the operator API's auth
  hook now decide who runs what (ADR 0007).
- removed: `bin/hps-approve` and `HPS::Approval`; the cluster `approval`
  secret (`keysafe/approval.hmac`); the approval checks of `hps-storage`
  create, destroy and zvol-destroy, `hps-workload destroy` and `hps-onboard
  forget`; the registry key `approval_<action>_<pool>` and `approved_by` in
  `workload_<name>_destroyed`.
- removed: the node-side HMAC verification (`--approval-file -`) of
  `storage-pool-create`, `storage-pool-destroy`, `storage-zvol-destroy` and
  `mirror-create`, and `mirror-assemble --declaration-file -`. The last four
  are no longer `input = raw`; `openssl` left the storage profile.
- changed: what the approval carried is now an argument. `hps-storage <host>
  create <pool> --disk <by-id> --disk <by-id> [--disk <by-id>]... [--wipe]`
  (2 to 4 disks, validated as before); `storage-pool-create ... [--wipe]`
  reads only `{"key_hex"}`; `mirror-create ... [--wipe]`; `mirror-assemble ...
  [--peer-gone]` for a degraded assembly. A pool still goes on an assigned host
  only; every disk, in-use and pool-name refusal stays.
- new: pools, zvols, workloads and host forgets run through an inner IPS's
  operator API (`hps-op ... hps-storage ...`; `docs/OPERATOR.md`).
- docs: ADR 0007; ADR 0005 and 0006 amended; `docs/SECURITY.md`,
  `docs/WORKLOADS.md`, `docs/VM-LIFECYCLE.md`, `docs/NAMING.md`,
  `docs/REGISTRY-KEYS.md`.
- tests: `t/31-approval.t`, `t/32-hps-approve.t`, `t/50-zvol-approval.t`,
  `t/61-approval-peer-gone.t`, `t/74-approval-workload-destroy.t` and the
  `t/fixtures/approval-*` files removed; the storage, workload, forget and
  node-script tests now prove each operation runs with no approval, the
  `--disk`/`--wipe`/`--peer-gone` arguments are validated, and the
  data-protecting refusals still fire.

## prune-agents keeps the IPS's own agent (2026-11-11)

- fix: `hps-onboard prune-agents` removed every agent with no registry host,
  including the IPS's own `ips.<domain>` (ips-admin). Every lab chain run cut
  the operator API off: "unknown agent: not a registered agent: ips.lab.hps",
  found by the cluster browser. Run through an inner IPS's operator API, it
  would have locked the operator out of that cluster. The IPS's own agent is
  now always kept; an `ips.` agent of another domain is still stale.
- tests: `t/95-hostname-forget.t`.

## An IPS with no builder gets a latest pin (2026-11-11)

- new: `hps-pins latest <pin>` points `nixos/latest` at a pin on disk that
  verifies. It refuses a pin that does not verify and leaves latest unchanged,
  and writes through a temporary file and a rename. A cluster's inner IPS gets
  its pins from `cnh-ips-bootstrap` but has no builder to write latest. With
  no latest and no cluster default it has no pin to audit or boot from. Seen
  in the scale test: s1's six nodes were held with no audit.
- docs: `docs/CONTAINER-HOST.md` bring-up step 9.
- tests: `t/94-pins.t`.

## The IPS no longer installs OpenSVC (2026-11-11)

- removed: `ensure_opensvc_installed` and `ips_install_opensvc`, the IPS-side
  OpenSVC install path (owner ruling 2026-11-11). No OpenSVC package exists
  to publish: om3 is built in the flake and runs on the nodes. With no `om`
  on the IPS, `osvc_prepare_cluster` logs that there is nothing to prepare
  and returns 0. With `om` present it prepares as before.
- tests: `test_p3_183_opensvc_offline_install.bats`, rewritten. The function
  reference pages for the two functions are removed.

## The IPS never reaches the internet for OpenSVC (2026-11-11)

- fix (IPS-30): `ips_install_opensvc` installs only a package published in
  the IPS's own repository (`packages/opensvc/*.deb`), with `dpkg -i`, and
  never calls `apt-get`. Its old check, `test -s $OSVC_DEB` unquoted, was true
  with no package, so every IPS start ran `apt-get update` against
  deb.debian.org (seen from the s1 IPS in the scale test). With no package
  the IPS warns and starts without OpenSVC, as before. Owner ruling
  2026-11-11: a cluster that needs packages gets them from the IPS repository
  or through a router VM.
- tests: `test_p3_183_opensvc_offline_install.bats`.

## An inner IPS's first operator credential, from its CNH (2026-11-11)

- new: CNH node script `cnh-ips-operator-init <address>:7445 <label>`. In the
  running `hps-ips` container it sets `operator_api_listen`, brings the
  operator API up on that address and issues the first operator credential
  (`hps-operator issue <label>`). The address must be on a non-loopback
  interface of the CNH (the container shares its network); the port is the
  IPS's fixed 7445. Refused (3): the container not running, a label that
  already holds a credential (checked before anything changes; revoke it
  first with `hps-operator revoke <label>`), the IPS not taking the address.
- The credential is the run's stdout and goes nowhere else: the script is
  allowlisted on the CNH image with `output=confidential`, so ctrl-exec
  returns it only in the synchronous response, never stores it, and refuses
  an async run. The last line, `OPERATOR-INIT done label=<label>
  url=https://<address>:7445`, carries no token.
- new: `bin/hps-operator-api-apply` (`ce_operator_api_apply`) applies
  `operator_api_listen` without an IPS restart: `ce_api_bring_up`, a check
  that it left `api_bind` on the address, then `supervisorctl restart
  ctrl-exec-api`. The rest of the IPS keeps running.
- tests: `test_p3_182_cnh_ips_operator_init.bats`; `test_p3_175_cnh_wiring.bats`
  covers the new script. Docs: `docs/CONTAINER-HOST.md` (step 8),
  `docs/OPERATOR.md`.

## Container host boots without an ordering cycle (2026-11-11)

- fix: `hps-cnh-mount` is no longer ordered before `podman.socket`. Sockets
  start before `basic.target`, which the mount unit follows, so systemd broke
  a cycle at boot (lab, scale test phase 2). It still runs before
  `podman.service` and `hps-ips.service`.
- tests: `test_p3_175_cnh_wiring.bats` (cycle regression); the usage-checks
  test is renumbered to 181 (172 was taken twice).
- fix: `cnh-disk-prepare` refused on every CNH: podman's tmpfiles rule makes
  `/var/lib/containers/storage/tmp` at boot, and the "already holds files"
  check counted that empty directory. Only non-directories count now, and the
  mount-point refusals run before any format, so a refused run writes nothing
  (it used to format, then refuse). Tests: `test_p3_171_cnh_disk_prepare.bats`.

## Audits start only when there is room for them (2026-11-11)

- new (IPS-16): cluster keys `audit_max_concurrent` (default 2, 0 = no limit)
  and `audit_timeout_seconds` (default 900) cap the audit images the IPS
  serves at once. A held host that needs an audit is admitted when fewer than
  the limit are auditing and no earlier-seen waiting host is ahead of it;
  otherwise it gets the hold script saying `waiting for an audit slot (<n>
  running, retry in <s> s)` and asks again every `hold_retry_seconds`. A host
  counts as auditing from the moment it is served the audit image (host key
  `audit_started_at`) until its audit is stored or the timeout passes.
  Assigned hosts are never limited: a role boot is served at once. Admissions
  are logged at info. Load-aware admission (step 4 of the filing) is not done.
- tests: `test_p3_179_audit_admission.bats`; rules in `docs/IPXE.md`.

## A ZFS hostid per node (2026-11-11)

- changed: every node had the image-wide ZFS hostid `48505331`, so with
  several storage nodes a pool looked owned by every one of them (ZFS uses the
  hostid to tell which host imported a pool, and for multihost protection).
  The IPS now passes `spl.spl_hostid=0x<id>` on the kernel command line of
  every NixOS boot, audit image included. The id is the first 8 hex digits of
  the sha256 of the host key MAC (12 lower-case hex digits), so it is stable
  across reboots, needs no storage, and a boot from another port of the same
  machine (IPS-15) gets the same id. spl takes a non-zero `spl_hostid` in
  preference to `/etc/hostid`, in the kernel and in `zpool import`; the
  image's fixed `networking.hostId` stays only to satisfy the NixOS build and
  as the fallback for a boot without the parameter.
- new: host key `zfs_hostid` (8 hex digits) records the id the IPS handed out
  (catalogued in `docs/REGISTRY-KEYS.md`).
- tests: `test_p3_178_zfs_hostid.bats`.

## ctrl-exec 0.14.7 for ips-admin (2026-11-11)

Requires ctrl-exec >= 0.14.7 (R-036 delivered). Bring-up reads
`ctrl-exec-dispatcher --version`; an older or unreadable version logs an error
naming the requirement and the operator API stays off.

- changed: the IPS's own agent writes `bind = 127.0.0.1` (with `allowed_ips`
  kept as defence in depth).
- changed: the auth hook decides CLI or API from `ENVEXEC_CALLER`, and requires
  an operator call to arrive on `ENVEXEC_LISTENER=tls`, in place of the
  parent-process check. Without `ENVEXEC_CALLER` (an older dispatcher) it
  refuses operators and keeps HPS's own callers (unix socket root, `ced`).
- new: cluster key `ips_admin_read_timeout` (60..3600 s, default 900) is set as
  the IPS agent's own read timeout at pairing and at every start, so long
  ips-admin jobs return their output; node agents keep the global default.
- changed: the dispatcher config the IPS writes has `api_forward_token = no`,
  so the operator's token never reaches an agent.

## Audit image: firmware as its own initrd layer (2026-11-11)

- The audit image no longer carries linux-firmware in its store
  (`hardware.firmware` forced to `[ ]`). Before this change,
  `enableAllHardware` also merged in the sound, TV-tuner and Wi-Fi firmware
  that IPS-03 was meant to drop. A normal audit build therefore no longer
  repacks about 825 MiB of firmware.
- new: `nix/pkgs/hps-firmware-layer.nix` (flake package `firmware-layer`). It
  is a cpio holding `/firmware.squashfs` (linux-firmware, zstd 6), published
  once per content as `nixos/firmware/<hash>-<name>.cpio` and shared by every
  pin. The audit `boot.json` names it in `extra_initrds` (sha256, size), and
  `SHA256SUMS` lists it as `../firmware/<file>`.
- The IPS emits one `initrd` line per `extra_initrds` entry, after the image's
  own. Pins without the key boot unchanged, and a missing or malformed layer
  refuses the boot. The audit initrd mounts the layer at `/run/hps-firmware`
  before udev, and `firmware_class.path` points at it.
- `hps-pins verify`, `prune` and `delete` cover layers: a layer is kept while
  a remaining pin names it, plus one hour of grace. `nixos-prune-pins.sh`
  skips `firmware/`, and `hps-cnh-publish` ships the layers with their pins.
- docs: `docs/IPXE.md` (Firmware layer). tests: `test_p3_197`,
  `t/197-firmware-layer.t`, `test_p3_92` updated.

## Storage pools: a mirror of two to four disks (2026-11-11)

- `storage-pool-create` takes 2 to 4 `--disk` by-id names and builds one
  mirror of them all (a three-way mirror survives two disk losses; owner
  ruling for the scale test's storage nodes). A disk given twice is refused.
  The approval document already lists the disks it was issued for.

## Operator access: every IPS manages itself (ips-admin, 2026-11-11)

- new: the IPS runs its own ctrl-exec agent, `ips.<cluster domain>`
  (`program:ctrl-exec-agent`, root, port 7446, 127.0.0.1 only), installed from
  the dispatcher tarball (`install.sh --agent`), state under
  `/srv/ctrl-exec/agent-{conf,state}`, and paired with the IPS's own
  dispatcher at IPS start by the IPS itself: verified pairing against its own
  CA, and only a request named `ips.<domain>` from 127.0.0.1 is approved
  (`ce_ips_agent_bring_up`, `lib/functions.d/ips-admin-functions.sh`; owner
  rulings 2026-11-11, "inside cluster should be fractal of outside").
- new: the `ips-admin` allowlist (`ips-admin/`, profile `ips-admin`):
  `hps-onboard`, `hps-cluster-config`, `hps-cluster-config-apply` (input),
  `hps-bmc` (status, list, set, select), `hps-bmc-credential` (confidential
  input), `hps-node`, `hps-storage`, `hps-workload`, `hps-pins`,
  `hps-ips-check`, `hps-osvc`, `hps-monitor` (run), `ips-syslog-forward`.
  Arguments pass through as plain tokens only; every call is logged
  (tag `ips-admin`).
- new: remote operators through the IPS's own ctrl-exec API. Cluster key
  `operator_api_listen` (default empty: no listener) turns on the API's TLS
  listener on that address, port 7445, with a self-signed certificate for the
  IP. `bin/hps-operator issue|list|revoke|export|ca` manages operator
  credentials (random tokens, SHA-256 in the keysafe, shown once). The auth
  hook lets a credential run only `ips-admin` scripts on `ips.<domain>`, logs
  each run, and tells `ced` from an API caller by its parent process; HPS's
  own callers are unchanged.
- new: `bin/hps-op`, the operator client (any machine with this tree and
  `ctrl-exec-cli`): `hps-op --cred FILE [--input] <tool> [args...]`.
- new: optional syslog forward to a collector, `ips-syslog-forward <ipv4>
  <prefix>|off|show` (`bin/hps-syslog-forward`), kept in the cluster keys
  `syslog_forward_host` / `syslog_forward_prefix` and written by the rsyslog
  generator; the product form of `lab/syslog-lab.pl --upstream`.
- `HPS::Keysafe::list_secrets`; rsyslog files `ctrl-exec-agent` and
  `ips-admin` under `ips/<program>/`.
- docs: `docs/OPERATOR.md`; `docs/SECURITY.md` (trust boundary 5, hardening
  items); `docs/CLUSTER-CONFIG.md`, `docs/REGISTRY-KEYS.md`.
- tests: `test_p3_190`..`194` (wrappers, auth hook, agent bring-up, operator
  API listener, syslog forward), `t/190-operator.t`, `t/191-hps-op.t`.

## Usage checks in node monitoring (2026-11-11)

- new: five usage checks collect trend and baseline data (owner request,
  2026-11-11), logged by `hps-monitor` like the others: `cpu` (CPU time by
  state), `net` (traffic and error/drop counters per interface), `diskio`
  (throughput, IOPS, busy per whole disk; "no disks" is OK on a RAM node) on
  every node; `zpool_io` (pool I/O, allocated and free bytes) on storage nodes;
  `vms` (CPU, memory, disk and network per running guest) on compute nodes.
  Plugins `check_cpu`, `check_net`, `check_diskio`, `check_zpool_io`,
  `check_vms` in `node-manager/nixos-26/plugins/`; each samples twice, one
  second apart (`-i`, 1 to 5), and reports rates as perfdata with the label
  suffixes `_Bps`, `_pps`, `_iops`. They are usage, not alarms: OK unless the
  source cannot be read (`check_cpu` has optional `-w`/`-c`).
- `hps-monitor.nix` installs them, gives each its tools and `isCompute`
  selects the guest check like `isStorage` the pool one. `docs/MONITORING.md`
  has the label scheme and the time budget (about 5 s more per node run).
- tests: `test_p3_181_usage_checks.bats`.

## Several disks per workload VM (2026-11-11)

- new: a workload VM may have 1 to 8 disks (`MAX_DISKS` 8 in `HPS::Workload`).
  Every disk gets its zvol (and mirror when it has two legs) and the driver
  passes one `--disk` per disk to `vm-define`, in definition order.
- new: `vm-define --disk` is repeatable (1..8, each path once): targets `vda`,
  `vdb`, ... (virtio) or `sda`, `sdb`, ... (scsi, sata); with `--boot network`
  the NIC boots first, then disk 1. `--image` and `vm-image-write` concern the
  first disk only. A single-disk domain renders byte-identically to before, so
  its spec hash is unchanged.
- new: every `vm-define` disk carries a `<serial>` `<vm>-d<N>` (last 20
  characters when longer) so guests can use `/dev/disk/by-id`. This changes the
  rendered XML and spec hash of existing single-disk domains; a redefine of one
  needs `--replace`.
- tests: `test_p3_170_multi_disk.bats`, `t/77-workload-multi-disk.t`. Needed by
  the scale test (storage VMs with 3 data disks, `lab/scale`).

## CS-3.11: the container host role (2026-11-11)

- new: role `CNH`, host profile `CONTAINER_HOST`, image profile `node-cnh`
  (`nix/modules/profiles/container-host.nix`, built by `nix/build.sh` by
  default): the node base, om3, root podman with netavark; no libvirt, no LIO,
  no pool. Not yet evaluated by `nix flake check`.
- new: node scripts on the CNH image only: `cnh-disk-prepare` (ext4 `hps-cnh`
  on a blank device only, mounted at `/var/lib/containers` and
  `/var/lib/hps-ips`), `cnh-image-load` (archive from this node's IPS only,
  verified, `podman load`), `cnh-ips-bootstrap` (IPS state by manifest, every
  file verified, resumable), `cnh-ips-cluster-bootstrap`, `cnh-ips-run`,
  `cnh-ips-stop`; boot units `hps-cnh-mount` (never formats) and `hps-ips` (the
  IPS container, host networking, the lab IPS shape).
- new: IPS tool `hps-cnh-publish` (`HPS::CnhPublish`): the hps-system tarball and
  the `hps-cnh-manifest/1` manifest under `hps-resources/packages/cnh/`.
- `hps-onboard`, the NixOS OS seed and `hps.roles` take `CNH`.
  `docs/CONTAINER-HOST.md`.

## Resource monitoring of the paired nodes (2026-11-11)

- new: `nagios-check` node script (ctrl-exec-plugins v0.3.11, new flake input
  `ctrl-exec-plugins`) with monitoring-plugins, `check_mem` and an HPS
  `check_zpool`; `/etc/nagios-checks/checks.conf` generated per node
  (`nix/modules/hps-monitor.nix`, in node-base and node-converged).
- new: `hps-monitor run|loop|interval` on the IPS (supervisor program
  `hps-monitor`): one syslog line per check and per host, a `tick` line per run;
  parallel, never overlapping; paired nodes only. `docs/MONITORING.md`.
- new: cluster key `monitor_interval_seconds` (0 disables, else 10..86400,
  default 60); catalogue rule `int0:MIN..MAX`.
- `nix/build.sh`: `CTRL_EXEC_PLUGINS_FLAKE` overrides the new input.

## Scale test phase 1: fabric bridge and emulated hardware (2026-11-11)

- new: network layout entry `kind: fabric` (`purpose: emulated-switch`, optional
  `mtu`, default 9000): `net-bridge-ensure` builds a VLAN-aware bridge with no
  uplink, no address and nothing in VLAN 1; `hps-cluster-config` validates it.
- new: `vm-define --vlan-pvid`, `--vlan-tagged`, `--nic-model`, `--disk-bus`,
  `--smbios`; `vm-start` applies recorded VLANs to the guest's tap ports with
  `bridge vlan` (a NIC on a VLAN-aware bridge without a pvid is refused).
- new: workload definitions: `nets` entries may be `{net, pvid, tagged, model}`
  and a VM may have `hardware: {disk_bus, smbios}`.

## IPS-14: a held node waits at iPXE and boots its role when one is set (2026-11-11)

- audit image: after the IPS accepts the audit (HTTP 200) it reboots
  (`systemctl reboot`); a failed post leaves it up. Cluster key
  `held_reboot_after_audit=false` keeps it up (`hps.audit_reboot=0`), for
  inspection of a held node over ctrl-exec, which the reboot otherwise ends.
- iPXE: a HELD host with its audit stored is served a hold script (message,
  `sleep`, chain back to `boot_manager.sh?cmd=init`) instead of the audit
  image; cluster key `hold_retry_seconds` (5..3600, default 30). Assign needs
  no power action: the next retry boots the role. Holds log at debug.
- new: `hps-onboard reaudit <mac>` (host key `audit_stale`, cleared when a new
  audit is stored); the audit schema version is not checked.

## IPS-15: every MAC of a machine identifies the same host (2026-11-11)

- new: the audit image records `net.nics` (interface, MAC, physical, driver,
  speed). Intake stores the physical NIC MACs as host key `macs` and refuses
  (409) a MAC another host holds. `host_resolve_mac` / `HPS::Registry->resolve_mac`
  turn any recorded MAC into its host; the iPXE init, the boot_manager CGI and
  `hps-onboard` (show, assign, repin, nets, forget), `hps-bmc` and `hps-storage`
  use it. `dhcp_addresses` has one line per host with all its MACs. Registry
  keys added: `macs`, `boot_mac_last`. The MAC index is computed on demand.

## IPS-08: modular out-of-band power control (2026-11-10)

- new: `hps-bmc status|on|off|force-off|reset|pxe-once|identify <host>`, `set`,
  `credential`, `device`, `select`, `list` (`HPS::BMC`, `docs/BMC.md`); drivers
  `hpe-ilo`, `redfish-generic`, `dell-idrac` (unproven), `ipmi`, `external`,
  `manual` under `lib/bmc/drivers`; the driver is chosen from the audit by
  `lib/bmc/drivers.map` and an operator choice is never replaced by an audit.
- audit: the audit records the BMC identity (`ipmitool lan print`, `mc info`,
  DMI types 38 and 42); the audit image carries `ipmitool` and the IPMI modules.
- keysafe: `put_secret`, `get_secret`, `has_secret`, `delete_secret` for
  operator-set credentials. Registry keys added: `bmc_driver`,
  `bmc_driver_source`, `bmc_addr`, `bmc_options`, `bmc_evidence`, `bmc_last`,
  `power_devices`.

## IPS-07: registry key catalogue, workload destroy keeps the definition (2026-11-10)

- registry: new `HPS::Registry::Keys` table and generated `docs/REGISTRY-KEYS.md`
  (name, scope, type, writer, meaning for every key the code writes; a test fails
  on an uncatalogued key); typed accessors `host_get_epoch` and `host_get_bool`
  refuse a wrong-typed value and name the key; `bin/hps-registry-keys`.
- compatibility: host key `ctrl_exec_paired_at` (epoch) is written at pairing and
  read first; `ctrl_exec_paired` keeps the same epoch value for one release and is
  then removed. Registry keys added: `ctrl_exec_paired_at`,
  `workload_<name>_destroyed`.
- workloads: `hps-workload destroy` keeps `workloads/<name>.json`; `destroy
  --forget` removes it too (job kind `workload-destroy <name> [--forget]`).
  Changed behaviour: destroy no longer deletes the definition.

## IPS-01 to IPS-12: IPS hardening (2026-11-10 to 2026-11-11)

IPS-07 and IPS-08 have their own spans above.

- IPS-01 (`79c2f69`, `9a97cb0`): added `hps-ips-check`, a read-only self-check run
  after every IPS start, one syslog line per check.
- IPS-02 (`f227180`): added: `n_init_run` reports each step's result (rc, seconds,
  own stderr tail) to the IPS (`cmd=host_init_result`); host keys `init_result`,
  `init_result_prev`, `init_ok`; `hps-onboard show` Init section and `list --all`;
  failed init steps log at `err`. Fixed: `n_remote_host_variable` and
  `n_remote_cluster_variable` reported the stale error of an earlier call.
- IPS-03 (`d35c912`): changed: the audit image carries `linux-firmware` and no
  other firmware.
- IPS-04 (`c01afb9`): added: graceful shutdown that the node honours, storage first.
- IPS-05 (`bc3d50a`): added: pin integrity and retention (`hps-pins`, content
  hashes in `boot.json`, verify before pin); job kind `pins-prune`.
- IPS-06 (`f19100b`): changed: one hostname rule, the FQDN everywhere; added
  `hps-onboard forget` and stale agent pruning. See `docs/NAMING.md`.
- IPS-09 (`87a844b`, `0d43454`): changed: a pinned, current iPXE is built in the
  flake and served by the IPS.
- IPS-10 (`234d670`, `2d17752`): changed: `dns_hosts` is generated from the
  registry through one `dns_regenerate` entry point; the storage allocator uses it.
- IPS-11 (`3edea8e`, `7884acb`): fixed: normal boots no longer log errors; the
  kernel hostname is the transient name only.
- IPS-12 (`29db772`): added: one om3 cluster CA, held by the IPS keysafe and
  delivered to the nodes. Needs ctrl-exec 0.14.6 (confidential input over 16 KB).
  `2efa9d6`: `osvc-status` reads the rc60 heartbeat path.

## Phase 3: compute, workloads and OpenSVC (2026-11-09 to 2026-11-10)

- CS-3.1 to CS-3.3 (`2f7ac06`, `d3f24c0`, `7e20c23`, `2f24f46`): added: the
  compute profile with libvirt guests, network layout keys and bridges; legs and
  md mirrors (`mirror-create`, `-assemble`, `-status`, `-rejoin`, `-stop`,
  `-detach-leg`); VM lifecycle node scripts, `image-fetch`, and
  `vm-confinement-report`. See `docs/CONFINEMENT.md`.
- CS-3.4a (`d89189c`, `0416780`, `9defece`): added: a per-guest AppArmor profile
  layer for libvirt guests; confirmed on a lab node.
- CS-3.5 (`3970ca8`, `4123bdb`): added: OpenSVC (om3) in the flake and on the
  nodes, and `osvc-status`. See `docs/OPENSVC.md`.
- CS-3.6 (`c17a73d`, `366abb4`, `50c3e48`): added: `HPS::Workload` and
  `bin/hps-workload` (definition, driver, job kinds `workload-create`,
  `-start`, `-stop`, `-destroy`, `-status`); guest zvols under `<pool>/enc/vm`.
- CS-3.9 (`78b051b`, `a18b7c0`): added: `hps-cluster-config`, declarative
  cluster configuration; `commit_changes` routes through `hps-cluster-config apply`.
- CS-3.12a (`a70a6c9`): added: a nested HPS node on the lab segment.
- tooling (`022b0e2`, `6a6c416`): `hps-run --json` and one JSON runner; parallel
  bats.

## Phase 2: storage and the privileged IPS (2026-11-09)

- CS-2.0a (`28381b3`): changed: lighttpd (mod_cgi) replaces nginx, spawn-fcgi and
  fcgiwrap on the IPS; removed: the nginx config generator and the nginx and
  fcgiwrap supervisor programs. See `docs/adr/0004-lighttpd.md`.
- CS-2.0b, CS-2.0d (`3ad1129`, `ebd69dd`): static allocations from a declared
  pool, repin and pin housekeeping; one group (`hps`) owns the IPS state.
- CS-2.1 to CS-2.3 (`46fe53e`, `841474a`, `a9887d9`): added: node storage scripts
  and the storage profile; `HPS::Keysafe` with HMAC approvals (the Bash keysafe
  is retired); `HPS::Storage` and `bin/hps-storage`.
- CS-2.4, CS-2.5 (`c3704e9`, `660ddb8`, `d62d5c9`): added: privileged IPS actions
  run by the root job runner `hps-jobs`; `ctrl-exec-api` for script input with
  the HPS auth hook; zvol lifecycle scripts and an iSCSI test from the IPS.
  See `docs/adr/0006-ips-privilege-split.md`.

## 3935261–dd1c254 — Phase 1: NixOS lab trial (2026-11-09)

Everything on `main` after `91c9272`: changesets CS-1.1 to CS-1.16 plus
supervisor follow-ups. Verified on one DL360 Gen9 (audit image six boots, node
image once) with shim-based tests elsewhere; see `.nonfunctional-report.md` for
what is hardware-tested and what is not. Plan: `plans/phase-1.md`.

- boot path (`2716814`, `42cfdf3`): fixed — `cluster_registry get` calls missing
  the cluster argument, `os_config_select` type case, the `STATUS` key typo,
  bundle init ordering (`base/` first), `HOST_PROFILE`/`PROFILE` read; added
  `ipxe_host_install_menu`, `n_init_run` lines with arguments, post-config
  hooks after a host config change.
- UEFI and TFTP (`3935261`, `2e4f08a`): added a dnsmasq `client-arch` split
  (`snponly.efi` for UEFI, `undionly.kpxe` for BIOS), TFTP root populated at
  pre-start, `/nixos/` and `/nix-cache/` locations, interface binding from
  `network_dhcp_interface`; changed dispatcher bring-up to ctrl-exec 0.14 paths.
- registry and onboarding CLI (`e793422`, `bd03029`): added the Perl registry
  (`HPS::Registry`, same on-disk layout as the Bash registry) and `hps-onboard`
  (`list`, `show`, `assign`); core Perl modules only; Test::More suites in `t/`.
- NixOS flake and builder (`ed56ce4`, `b57168e`, `c2a2a3c`, `42220eb`,
  `44453b1`): added `flake.nix` (nixos-26.05), the audit and node netboot
  images, `nix/build.sh` (pin directory with content hash, `boot.json`, file
  binary cache); changed ZFS to never force-import.
- HELD state and audit intake (`00ee857`, `73e0784`, `9506a6e`, `617cd34`):
  added the `HELD` onboarding state — an unknown MAC boots the audit image,
  never a menu — and `cmd=node_audit` intake with a size cap; changed
  `ipxe_boot_nixos` to be manifest-driven and pin-aware; added pool inspection
  with read-only foreign-pool import.
- ctrl-exec enrolment on NixOS (`7bffa76`, `437c730`, `3964440`, `a30af87`,
  `dd1c254`): added the NixOS node side (compat shims, `hps-pair`,
  `hps-node-init`); changed the approver to accept `NETWORK_BOOT` and `HELD`,
  to open a pairing window per boot, to bind the request to the API caller
  address, and to use `approve --replace` and `--name` (ctrl-exec 0.14.3+);
  changed `api.sh` to take the MAC from the connection only; the audit image
  now pairs so a held node can be inspected over ctrl-exec; ADR 0002 and 0003
  amended.
- time (`760cce3`, `9506a6e`): added chrony on the IPS as the enforced node
  time source (upstream optional, `network_time_upstream`) and timesyncd on
  nodes; fixed the epoch-2001 clock on first boot.
- logging (`35039af`, `3b13bcd`, `438ab19`, `985c77f`): added node syslog
  forwarding from early boot (`hps-log-target`); changed all IPS service
  logging to go through syslog, one tree under `hps-log/ips/<program>/`;
  fixed `n_remote_log` without a tty; added `docs/LOGGING.md`.
- node scripts and executor (`437c730`, `6178461`, `617cd34`): added node
  operations as ctrl-exec scripts (`storage-pool-inspect`, `storage-disks`,
  `node-dmesg`, `node-facts`), the privileged executor with a `node` profile
  (root plus capabilities), and `scripts/hps-run.sh`; documented in
  `docs/SECURITY.md`.
- networking (`617cd34`, `985c77f`): changed nodes to configure only the NIC
  they booted from (networkd matched by MAC, so a second NIC on another LAN is
  left alone).
- bootstrap (`d78e8d7`): added non-interactive `scripts/cluster-bootstrap.sh`.
- naming (`b7177c6`, `dd1c254`): changed node names to carry the cluster DNS
  domain; the audit image uses `<host>.<domain>`, the node image the bare
  host name (known inconsistency).
- known deferrals: single shared pairing window; fixed image-wide ZFS host id;
  no image garbage collection; static-IP allocator ignores reserved addresses;
  `flake.lock` not committed.

## 25f4602–94eef2e — Registry refactor and bootstrap (2026-07-08 migration)

Migration of the November–December 2025 refactor developed on the deployed
instance into the repository.

- ctrl-exec (`23237fa`, `bdfa0bb`, `7220e52`, `4c312ae`, `c42515a`) — added:
  ctrl-exec (mTLS remote execution) as the node setup/exec mechanism, with
  registry-bound automatic enrolment, the `hps-node` agent plugin, node-side
  agent delivery and IPS dispatcher bring-up; removed: the MAC-trust `osvc_cmd`
  CGI join path and the OpenSVC task exec bus; changed: VM creation runs over
  ctrl-exec with OpenSVC kept only as the health gate. See `docs/adr/0001..0003`.
- dedup (`95f2406`) — changed: the duplicated `host_config` / `cluster_config`
  compatibility aliases have a single definition.
- boot: added a two-tier bootstrap (`lib/hps-system.sh` initialiser plus a
  rewritten loader) and `hps_get_config` as the single configuration service.
- registry: registry v2 — moved the registry library out of `functions.d/`,
  added an explicit cluster argument and `list_all` / `count` / `destroy`
  commands.
- config: renamed the cluster registry key namespace to `network_*` / `osvc_*`;
  changed the default OpenSVC heartbeat to unicast.
- cluster: split the interactive cluster tooling from the non-interactive
  functions; service configuration (supervisor, dnsmasq, nginx, rsyslog) is now
  registry-driven.
- api: reduced request latency with single-pass `jq` extraction, jq-free client
  fast paths, and a four-worker fcgiwrap pool.
- removed: the legacy `__guard_source` mechanism and `scripts/hps-initialise.sh`.

## 7128551–14dcc03 — JSON registry migration (Nov 2025)

- config: migrated configuration management from the key-value store to the
  JSON registry functions — the durable shift underpinning the later refactor.
- api: added the node API client and registry documentation; corrected
  client-api search-parameter examples.

## 6db4f17–096c4d3 — Init/bundle model and storage (Nov 2025)

- node-manager: re-implemented init and library bundling to support different
  node states, types and operating systems (the per-OS/type/profile bundle
  model).
- storage: added iSCSI/LIO and ZFS management functions for SCH storage nodes.
- boot: refactored `boot_manager.sh` with required-parameter checks; added
  host-variable management.
- docs: restructured the DOCUMENTATION tree; enhanced the documentation
  generator.

## 5152444 and earlier — Platform foundations (Feb–Nov 2025)

- provisioning: the PXE/iPXE boot manager, the node-manager function
  architecture, and the iPXE menu/init handling.
- lifecycle: rescue functionality, Alpine and Rocky installer functions, and
  kickstart scripts.
- orchestration: OpenSVC init and agent integration for cluster nodes.
- housekeeping: repeated cleanup of `boot_manager.sh` and removal of deprecated
  code across the early history.

## Maintenance

This changelog is maintained at each non-functional close-out (see
`/srv/projects/rules/nonfunctional-close.md`, documentation dimension). Add a
span or bullet against the relevant commit refs when an area is touched, a
capability is added, or a feature is removed.
