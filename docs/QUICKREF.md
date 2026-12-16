---
title: "HPS Quick Reference"
subtitle: "Quickstart and command reference for the operator tools"
brand: plain
---

# About this page

This is the first, short manual: a quickstart and a command reference for the
operator tools in `bin/`. The fuller manuals follow once the design settles.
Every form below comes from the tool's own usage text, `docs/OPERATOR.md` or
`docs/WORKLOADS.md`; the linked docs hold the detail.

Example names are generic: host `sch-001` (a storage host), `tch-001` (a
compute host), workload `web-1`, project `demo`, credential file `FILE`.

Run a tool on the IPS as root, or from an operator machine through
`hps-op --cred FILE <tool> [args...]`. The exit status is the tool's own.

`<host>` is a MAC address in any format or a registry hostname.

# Quickstart

From an IPS to a running workload. Each step is one command.

## Onboard a node

Offer
: A cluster whose key `onboard_new_machines` is `offer` (the setting of a cluster made by
  `cluster-bootstrap.sh`) offers an unknown machine and waits. `hps-onboard offered` lists them;
  `hps-onboard adopt <mac|all>` sends one to audit and `hps-onboard ignore <mac>` sends it back to
  its own disk. A cluster with the key unset or `audit` audits every unknown machine at once.

Audit
: The node boots from the IPS, posts its hardware audit and waits at iPXE.
  Nothing to type.

Held
: `hps-onboard list` – lists the held hosts. `hps-onboard show <host>` shows one
  host's audit. A host with drives behind its controller that the OS does not see (a masked SAS boot
  pair, for example) is marked in the list and in `show` ("Behind the controller, not presented to the
  OS"; `docs/IPXE.md`).

Roles
: `hps-onboard roles <host>` lists each role with whether the audited machine is eligible and why.

Assign
: `hps-onboard assign <mac> --type TCH --profile NAME --os arch:name:version --pin PIN`
  – gives the held host its role, profile, OS and image pin. A storage host
  takes `--type SCH`.

Pair
: Boot the assigned node again. It converges on its first boot and the IPS
  pairs it by itself after each boot. `hps-onboard list --all` shows its state
  and whether its last init failed.

## Give a storage host its pool

```bash
hps-storage sch-001 create demo --disk <by-id>
```

Creates the pool on one disk of `sch-001`. The pool is named after the active
cluster, and any other name needs `--allow-any-pool-name`. A disk that carries
a signature is refused unless `--wipe`. Add `--dry-run` to see the node calls
first.

## Define, create and start a workload

```bash
hps-workload images
hps-workload define web-1 < web-1.json
hps-workload create web-1
hps-workload start web-1
```

`images` lists the images a definition may name. `define` checks the JSON
definition on stdin and stores it. `create` builds the VMs, disks and mirrors.
`start` boots them.

## Read its address

```bash
hps-workload status web-1 --json
```

Prints each VM's DHCP-lease addresses. `hps-workload list --project demo` shows
the first address of every workload of the project.

## Stop and destroy

```bash
hps-workload stop web-1
hps-workload destroy web-1
```

`stop` shuts the VMs down; `hps-workload restart web-1` is `stop` and then `start`. `destroy` removes the VMs, zvols, mirrors and the
record and keeps the definition, so a later `create` works. `destroy --forget`
removes the definition too, and the registry host of a network-booted VM.

# Command reference

Common flags: `--json` prints machine-readable output and `--dry-run` prints
what would happen and changes nothing, on the tools that list them.

## hps-onboard

Held hosts and their assignment.

`hps-onboard list [--all] [--json]`
: Lists the held hosts; a host whose audit lists drives behind its controller that the OS does not see
  says how many in the last column. With `--all`, every host with its state; FAILED marks a failed init.

`hps-onboard offered [--ignored] [--json]`
: Lists the machines in state OFFERED (first seen, address, SMBIOS text when the boot request carried it, request count). `--ignored` lists the IGNORED ones.

`hps-onboard adopt <mac|host|all> [--dry-run] [--json]`
: Moves an OFFERED machine to HELD, which is the audit path. `all` adopts every offered machine; each is independent. Any other state is refused (exit 3).

`hps-onboard ignore <mac|host> [--dry-run] [--json]`
: Marks an OFFERED or HELD machine IGNORED. Every later boot request is answered with the way back to the machine's own disk. A machine with a role is refused (exit 3).

`hps-onboard unignore <mac|host> [--dry-run] [--json]`
: Returns an IGNORED machine to OFFERED.

`hps-onboard roles <host> [--json]`
: Lists each role with `eligible`, `available`, `why` and the file and line of the rule, from the current audit. A machine with no current audit is refused (exit 3). `assign --override-eligibility` assigns a role the audit rules out (logged). `forget` works on offered and ignored records.

`hps-onboard show <host> [--json]`
: Shows one host. For an audit it prints "Hidden drives: N" with the headline facts and, after Disks, the
  list "Behind the controller, not presented to the OS" (`docs/IPXE.md`). `<host>` is a MAC (any format) or a registry host name, as for the label verbs (`show`, `set-key`, `unset-key`, `nets`, `repin`,
  `boot-mode`, `accept-move` and `forget` take one; `assign` and `reaudit` take the MAC of a held host). A name two hosts carry is refused.

`hps-onboard assign <mac> --type SCH,TCH,DRH,CNH,BLD,BSL,BASE --profile NAME --os arch:name:version --pin PIN [--storage "note"] [--host-key NAME=VALUE ...]`
: Assigns a held host; when its audit lists drives behind the controller that the OS does not see, one
  line says so. `--host-key` sets an allowed host key before the first
  converged boot (`boot_bridge=br-NAME`, `boot_console=ttyS0` to `ttyS3`). A pin that exists
  must hold the image the profile boots (`CONTAINER_HOST` node-cnh, `BUILDER` node-builder,
  and for old records `CONVERGED` node-converged, `DEFAULT` node-base): otherwise assign is
  refused (exit 3) with `Pin P has no IMAGE image, which host profile NAME boots`, as `repin` and
  `boot-mode --pinned` refuse. `--profile STARTER` takes no pin and is not checked.

`hps-onboard add <mac> --type BSL|BSL,BASE --hostname NAME --ip A.B.C.D [--json]`
: Registers a machine HPS does not boot (role `BSL`, or `BSL,BASE` for the one that also runs the base's machines; `STATE=UNMANAGED`): name, address, `added_by`,
  `added_at`; DHCP and DNS regenerated. Refused for a MAC, name or address already held, an address
  outside the provisioning network, any other type.

`hps-onboard retype <host> --type BSL,BASE|BASE [--powered-off] [--apply] [--json]`
: Changes the type of a known host in place, from `BASE` to `BSL,BASE` and back, a dry run unless `--apply` (it lists every key with old and new value,
  and what is kept). Forward: `TYPE` `BSL,BASE`, `STATE` `UNMANAGED`; the MACs, name, address, audit, `zfs_hostid` and BMC keys are kept, the starter's
  profile, OS, pairing and init results are reset and kept in `retype_prev`; the ctrl-exec agent registration is removed. Back: `--type BASE` writes
  `retype_prev` back (the host network-boots the starter as before). Refused (3): any other change; forward, workloads recorded on the host (named) or a
  state other than `NETWORK_BOOT`; back, host VMs or a cluster VM, no `retype_prev`, a state other than `UNMANAGED`; a host not known to be powered off
  (`powered_off_at` from `hps-node power-off`; otherwise `--powered-off` is the operator's statement). See `docs/BOOTSTRAP.md` "Moving a base host to the layer".

`hps-onboard pair-open <host> [--seconds N]`
: Opens the pairing window (60 to 600 s, default 300) of a host registered by hand. One pairing uses it.
  Any other state is refused: a host HPS boots pairs when it boots. `show` displays the window.

`hps-onboard set-key <host> --host-key NAME=VALUE [--host-key ...]`
: Sets an allowed host key on an assigned host (`boot_bridge`, `boot_console`). Reboot the
  node for it to take effect.

`hps-onboard unset-key <host> --host-key NAME [--host-key ...] [--dry-run]`
: Removes an allowed host key (`boot_bridge`, `boot_console`; no `=VALUE`) from a host. A key
  that is not set is reported, not an error. Reboot the node for it to take effect.

`hps-onboard deploy-boot <host> [--off]`
: Boots a host registered by hand (`BSL`) from the network once, into the bootstrap image, so that `hps-bootstrap deploy` can lay
  out its disks (`docs/BOOTSTRAP.md`): sets `RESCUE=true` and `os_id` `x86_64:debian:13`. `--off` removes `RESCUE`; the host boots
  from its disk again. A host that is not `BSL` is refused.

`hps-onboard reservations [--json]`
: Read only: the DHCP reservations the boot server generated, per host: address, the reserved MAC,
  the other MACs (pool addresses), and whether the file agrees with the registry (`ok`, `differs`,
  `missing`, `no-file`, `no-address`). Exit 1 when one differs or is missing.

`hps-onboard repin <host> (--pin PIN | --to-latest) [--dry-run] [--json]`
: Moves a host to another image pin. `--dry-run` runs every check, prints the
  old and new pin and each registry key it would change (`system_pin`,
  `system_pin_previous`, `repinned_at`), writes nothing and calls no node.

`hps-onboard boot-mode <host> (--starter [--os ID] | --pinned [--pin PIN]) [--dry-run] [--json]`
: Switches an assigned host between its pinned image and the stock starter, in
  place, at its next boot (`docs/STARTER.md`). Records what it replaced in
  `boot_mode_previous`; `--pinned` with no pin restores it.

`hps-onboard accept-move <host> [--dry-run] [--json]`
: Releases the way back of a host seen to work since its move: removes `boot_mode_previous` and
  `system_pin_previous`, logs an event line and prints which pins have no reference left. Deletes no
  pin. Refused (exit 3) with no record, or before the host has booted and paired since the switch
  (`docs/STARTER.md`).

`hps-onboard reaudit <mac>`
: Marks a held host's audit stale, so its next boot serves the audit image
  again. Held hosts only.

`hps-onboard nets <host> [--attach NAME[,NAME...]] [--json]`
: Shows the networks attached to the host. With `--attach` the list is
  replaced; `--attach ''` clears it. `--attach` only writes the list: the bridges are built by
  `hps-node net-apply <host>`, at the host's boot, and by `hps-workload create` for the networks of
  the machine it creates (a fabric network is built there even when it is listed already).

`hps-onboard label-add <host> LABEL`, `label-remove <host> LABEL`, `labels [<host>] [--json]`
: The labels of a host (`name` or `name=value`; `<host>` is a MAC or a registry host name), which a tenant's workload may ask for in `needs` when its allocation permits them (a listed bare `name` covers every value, a listed `name=value` only that). The audit gives `gpu=<model>` for each GPU model, never the bare `gpu`. `label-add` sets
  one (any label, one the audit gives too); `label-remove` takes back one the operator set and refuses (exit 3) one that only the audit gives, which
  every audit derives again; `labels` lists a host's labels marked `audit` or `set`, or every host's. A label is checked at define and by `hps-workload move`: a change
  moves and stops nothing (`docs/TENANTS.md` "Labels").

`hps-onboard forget <host> [--dry-run] [--force]`
: Removes a host that will not come back: agent registration, registry entry,
  DHCP and DNS entries. Refused for a host with exports, a pool or workloads.
  `--force` forgets a host with a pool recorded anyway and discards the pool
  entry with it, printing one `discarded` line; exports and workloads still
  refuse.

`hps-onboard prune-agents [--dry-run]`
: Removes agent registrations that are not the FQDN agent of a registry host.

## hps-node

Power and network of a node. `<host>` as above.

`hps-node power-off <host> [--restart] [--force-after SECONDS]`
: With `--restart` the same orderly shutdown ends in a reboot from the host's disk instead of a power-off: the same
  storage down and refusals (exit 3), then the node script `node-poweroff --restart`, which queues `systemctl reboot` a few seconds
  ahead so the verb returns before the host goes down (a boot server that runs on the host gets its answer out). The host is NOT
  marked `powered_off_at` (it is coming back), the BMC is neither waited on nor forced, `--force-after` is accepted and unused,
  and `poweroff_last` gets result `restart`. Exit 0 means the restart was queued, not that the host is up again. After
  `hps-bootstrap update HOST --apply` this restarts a layer host into the new slot. Without `--restart` everything below applies. Runs `hps-storage <host> down` first on a host that holds a pool, then stops the node and waits for the BMC to
  report Off. A host whose record has no `storage_pool`, no `storage_exports` and no `storage_state`
  of `up` holds no pool: the first output line after the limit says `no storage pool recorded and none
  imported ... storage down skipped`, no storage state is written, and the power-off goes on; a host
  with a pool whose `storage down` fails is still refused. `storage down` also refuses (see `hps-storage`
  below) while a running guest would lose the last in-sync leg of a disk on the host, or while the state of a running
  consumer cannot be read: the verb then stops with the storage verb's message and exit code 3 before the node is touched,
  and never passes `--no-consumer-check`. The BMC is asked to force power off only after `--force-after`
  seconds. Without it the wait follows what the host carries: `power_off_wait_seconds` (cluster key,
  default 120) plus `power_off_guest_stop_seconds` (default 120) for each group of running machines
  (the same priority and storage role: the node stops a group at the same time and the groups one
  after the other; the workload records give the machines), at most `power_off_wait_max_seconds`
  (default 1800). A host with no machine waits 120. The first output line states the limit and why
  ("waits up to 480 s before forcing: 5 machines in 3 stop groups"); an explicit `--force-after` is
  used as given. Forcing is logged as a fault; the BMC is then read for up to the cluster
  key `bmc_power_settle_seconds` (default 60), because a BMC takes seconds to carry out a forced
  power-off it accepted. Exit 0 when the BMC reported Off. With no BMC driver the verb waits for
  the same limit until the host is observably down and never forces: for a host VM of a layer host
  (the record has `bootstrap_host`) when the parent's `host-vm-status` says the VM is shut off
  (`node is off (its parent reports the VM shut off)`, exit 0); otherwise when the host's agent
  and its address both stay silent at two looks in a row (`no longer answers; no BMC, so off is
  inferred, not confirmed`, exit 0, recorded as `inferred`). A parent that answers decides alone.
  Exit 7 when the node was asked to stop but the wait ran out without that evidence (no BMC driver);
  exit 6 when the power was cut after the grace time and the BMC then read Off (the message says
  after how many seconds); exit 8 when the BMC accepted the force-off but still reads on at the
  settle limit (the host may be running; the issue `power-off-not-done` is raised); exit 1 when
  storage down or the node script failed; exit 3 when storage down refused because of running consumers.

`hps-node net-up <host> [--dry-run] [--json] [--wait SECONDS]`
: Gives a NixOS host its addresses on the storage and transit networks and, on
  a TCH, builds its vxlan networks.

`hps-node net-apply <host> [--dry-run] [--json] [--wait SECONDS]`
: Applies the network layout to a host that is up: runs the node script
  `net-bridge-ensure` for the networks the host's `nets` key lists and prints each
  network's line. Exit is the script's own, read from the run's result: 0 done, 5 the
  untagged drop of the provisioning port was refused and held back (the rest was
  applied), 3 a network was refused, 1 failed. A name in `nets` that the layout does
  not hold is refused before any call. `docs/OPERATOR.md`, "Changing a host's switch
  port from access to trunk".

`hps-node net-replug <host> [--dry-run] [--json] [--wait SECONDS]`
: puts the taps of running guests back on their bridge (node script `net-guest-replug`; docs/OPERATOR.md,
"A guest cut off from its bridge"). Exit 0 nothing failed, 1 a NIC failed.

`hps-node disks <host> [--json]`
: The disks of a running NixOS host now (node script `node-disks`, read-only): by-id name, size, model, serial, rotational, partition table,
  signatures and what uses each disk (mount, array, imported pool, machine). The stored audit of `hps-onboard show` is not changed. Layer hosts:
  `hps-bootstrap disk-show`.

`hps-node net-status <host>`
: Shows bridges, VLAN sub-interfaces, members and addresses, then the section `routes`
  (the IPv4 default routes and the IPv4 routes of each physical port that is not a
  bridge member) and the section `resolver` (DNS servers and search domains as the
  node's resolver reports them; `unknown` where a tool is missing). Read-only.

`hps-node resources <host>`
: Shows the host reserve, the guests' limits, the ZFS ARC and memory
  (read-only).

`hps-node journal <host> <unit> [--lines N] [--json]`
: Shows the newest lines of one unit's journal of this boot on the host (the
  node script `node-journal`, read-only; nothing is recorded on the IPS).
  `<unit>` is a systemd unit name of 1 to 64 characters from letters, digits and
  `@ : _ . -`, not starting with `-`; a bare name gets `.service`. The node
  script has no unit allowlist, so any unit in that host's journal can be read.
  A line that may carry a secret prints as `[redacted]`: a PEM marker (`-----BEGIN`),
  an operator token (`hpsop_`), 64 hex digits, or a secret-named value, that is a word
  matching the secret-name rule (`secret`, `passw`, `token`, `credential`, `psk`,
  `private`, `key` as a word or between underscores) directly followed by `=` or `:`
  and a value (`token=abc`, `api_token: abc`, `"password": "x"`). Prose that only
  mentions such a word, with no value, is shown (`HPS::Log::is_secret_line`). The rule holds in text and in
  `--json` (which adds `redacted`, the count), whatever image runs the node script.
  `--lines` is 1 to 500 (the node script's bound; default 200). Exit 2 for a unit
  or count the node would refuse, 4 host not found, 1 when the node does not
  answer or its image has no `node-journal`. Open through the operator API
  (`hps-op --cred FILE hps-node journal tch-004 libvirt-guests.service`).

`hps-node bundle-refresh <host> [--wait SECONDS] [--json]`
: Brings the host's bundle (node scripts, allowlist, agent) up to what the IPS
  serves, with no reboot: the node action `bundle-refresh` (no arguments), the
  operator form of `hps-run <host> bundle-refresh`. Works on any host that runs the
  agent with that action. Prints the node's output (a line that may carry a secret
  as `[redacted]`), then `BUNDLE-REFRESH ok <host>` or `BUNDLE-REFRESH failed
  <host>: <reason>`. `--wait` (0 to 900) pings the agent first; `--json` prints
  `{host, ok, rc, lines, redacted, stderr, reason}`. Exit 0 ok, 1 the node call
  failed, the host did not answer or its bundle has no such action, 2 usage, 4 host
  not found. The call lasts as long as the node's fetch: give `--timeout` on the
  API call (`hps-op --cred FILE --timeout 900 hps-node bundle-refresh tch-004`). The
  agent may restart a few seconds later. One event line records the act and the
  acting user.

`hps-node confinement <host> [--json]`
: The check "no guest on this host runs unconfined" (read-only; the node script
  `vm-confinement-report`, nothing recorded on the IPS). One line per running guest
  and a summary. A guest is confined when its QEMU AppArmor label is a profile in
  mode `enforce` (`libvirt-<uuid> (enforce)`); `unconfined` is not, and a guest whose
  label cannot be read is "unknown" and counts as not confined. Exit 0 every running
  guest is confined (also when none runs: `no guest running`), 3 at least one is not
  (each named), 1 the node call failed, its image has no `vm-confinement-report`, or
  the report could not be read (never taken as confined), 2 usage, 4 host not found.
  `--json`: `{host, all_confined, no_guest_running, guests[{name, confined, state,
  profile, mode, model, user, seccomp, cap_eff, no_new_privs, pid}], summary}`. Works
  on a pinned or a starter node: `hps-op --cred FILE hps-node confinement tch-004`.

`hps-node capture <host> <interface> <seconds> [dhcp|all] [--json]`
: A bounded sample of the frames on one bridge, bridge port (a guest's tap) or
  VLAN interface of the host (read-only; the node script `net-capture`, which runs
  `tcpdump -e -nn` and writes no file). `<seconds>` is 1 to 120; at most 200
  header lines, then `CAPTURE <interface> seconds=<n> frames=<n>`. `dhcp` (the
  default) keeps DHCP and BOOTP; `all` every frame. A sample, not a record: the
  frames between two captures are not seen, so a loop of back-to-back captures has
  gaps, which the reader states. The call waits for the capture, so give `hps-op`
  a `--timeout` above `<seconds>`. A line that may carry a secret shows as
  `[redacted]` (the rule of `hps-log`). Exit 0 shown, 1 tcpdump failed or the
  image has no `net-capture`, 3 not a bridge, bridge port or VLAN interface (or no
  such interface), 2 usage, 4 host not found. `--json`: `{host, interface, seconds,
  filter, rc, lines, redacted, stderr}`.

`hps-node carry-in <cnh-host> [--dry-run] [--no-restart] [--no-ctrl-exec] [--wait SECONDS] [--image REF --iface NAME [--address A.B.C.D/N]]`
: Takes the current hps-system tree of this IPS into the inner boot server that runs on a
  container host of this cluster (TYPE CNH), restarts that inner boot server on it and says
  what was checked: the code-only carry-in, no pin, node image, starter set or package other than
  the ctrl-exec release this IPS serves (carried by default so the inner boot server upgrades
  itself at the restart; `--no-ctrl-exec` leaves it out; the version carried and the version the
  container reports after the restart are named, `ctrl_exec=unchecked` when the CNH cannot say).
  In order: the host is a CNH and answers; `cnh-ips-show` (the recorded run arguments);
  a code-only publish (`hps-cnh-publish --code-only [--with-ctrl-exec]`); `cnh-ips-bootstrap` on the CNH against this IPS's address (the tree, and the ctrl-exec tarball unless the CNH holds it already;
  every other file on the CNH's disk stays); `cnh-ips-restart` (the arguments `cnh-ips-run`
  recorded); `cnh-ips-status` every 5 s until the inner boot server answers or `--wait`
  seconds (default 300, at most 1800) pass. A node call is bounded by the dispatcher's run
  limit (900 s). A CNH with no recorded arguments (its inner boot server was started before
  `cnh-ips-run` recorded them) needs `--image`, `--iface` and `--address` once: the verb then
  runs `cnh-ips-run`, which records them; with none given it refuses before it publishes.
  `--no-restart` stops after the fetch (the running container keeps the old code).
  `--dry-run` builds the tarball in a scratch directory and prints what would be published
  and fetched (the bytes to fetch only when the CNH reports its current tree; the free space
  is not known until the bootstrap itself checks it); nothing is published, fetched or
  restarted. Last line `CARRY-IN ok <cnh> manifest=<sha256> files=<n> fetched=<n>
  restarted=yes|no`, or `CARRY-IN failed|refused <cnh> step=<step> ...` with what state the
  CNH is in and what a retry does; the line before it, `CARRY-IN check`, says which proofs
  hold (`container_tree=match` only through `cnh-ips-restart`). Exit 0 ok, 1 failed, 2 usage,
  3 refused, 4 host not found. Needs `cnh-ips-restart` and `cnh-ips-show` in the CNH's
  image (a node-cnh pin built after this change); on an older image see
  `docs/CONTAINER-HOST.md` "Carrying new code to an inner boot server".

`hps-cnh-publish --prune [--keep N] [--days D] [--dry-run]`
: Removes the old carried trees (`hps-system-<sha16>.tar.gz`) and manifests (`manifest-<sha256>.json`) of
  `packages/cnh/`. Kept: what `latest` names and lists, the newest N manifests by mtime (default 5) and what
  they list, everything younger than D days (default 7), any tree a kept manifest lists, the image archives and
  their `.sha256`, unreadable manifests (left alone, with a note) and any name it does not recognise ("not
  ours"). Only those two name shapes directly in that one directory are ever unlinked; the pins, starter sets
  and images a manifest lists are never touched. `--dry-run` prints the counts and removes nothing. Every
  publish (full and code-only) ends with it and prints one `prune:` line before `MANIFEST`; `--no-prune`
  skips it and a failure of it never fails the publish. There is no record of a container host mid-fetch: the
  age rule is the guard (`docs/CONTAINER-HOST.md` "Pruning old trees and manifests").

## hps-storage

Pools, zvols and exports on a storage host. Every form is
`hps-storage <host> <verb> ...`. Sizes are like `1G` (K, M, G, T).

`up|down|trim-check|status [--dry-run] [--json] [--wait SECONDS]`
: `up` exports every recorded target again; `down` takes them down;
  `status` prints the recorded figures.

`down [--no-consumer-check] [--dry-run] [--json] [--wait SECONDS]`
: Before it changes anything, `down` finds the running consumers of the host: the guests that run now on a compute host
  and have a disk with an iSCSI leg on it. The workload records list the candidates (the compute host, the recorded
  state and the legs of each disk with their storage host); `vm-status` on the compute host says whether the guest runs
  and `mirror-status` which legs are in sync. A guest recorded stopped, suspended, defined or creating is not asked.
  Only guests with a leg on this host are asked, so the number of node calls follows the number of such guests.
  `down` is refused (exit 3, nothing changed) when it would take away the last in-sync leg of a running guest's disk: a
  disk with one leg, or a mirror whose other leg is failed, missing or resyncing, or sits on a storage host that is down or
  silent. It is refused too when the state of a running consumer cannot be read (compute host silent or not in the
  registry, `vm-status` or `mirror-status` failed); the message names the read. The refusal names each guest, its compute
  host and the disk, and says what to do: stop the guest or its compute host first, or bring the other leg back.
  A compute host is asked whenever it answers, whatever its marks say. A compute host that does not answer and that
  `hps-node power-off` switched off cleanly (`powered_off_at` present and `poweroff_last` result `off`, `inferred` or
  `forced`) runs no guests: its guests are not consumers and each gets the line
  `<guest> on <host>: not asked, <host> was powered off at <time>`. `powered_off_at` is removed at the host's next
  network boot and at pairing. This is the order of a whole-cluster halt: compute hosts first, then storage hosts.
  A guest that keeps an in-sync leg elsewhere is listed, one line each
  (`<guest> on <host>: <disk> runs on its leg on <other> until this host is back`), and `down` goes on: maintenance on one
  storage host needs no option. `--dry-run` shows the findings and the refusal (exit 3) and changes nothing.
  `--no-consumer-check` skips the look, prints that it was skipped and records it in the event line
  (`HPS-EVENT ... kind=storage state=down`) and in `storage_last`; it is for a host whose consumers are gone in ways the
  registry cannot see. A host with no exports is not looked at.

`measure [--dry-run] [--json]`
: Measures the pool with a temporary 1 GiB zvol; the pool must be up.

`create <pool> --disk <by-id> [--disk <by-id>]... [--wipe] [--no-measure] [--dry-run] [--json] [--allow-any-pool-name]`
: Creates a pool from 1 to 4 disks. One disk is a single vdev; two to four make
  one mirror. Measures the disks first unless `--no-measure`.

`destroy <pool> [--dry-run] [--json] [--allow-any-pool-name]`
: Destroys the pool.

`pool-detach <pool> <disk-id> [--dry-run] [--json] [--allow-any-pool-name]`
: Takes one disk out of a pool that is one mirror of exactly two disks (both
  online, no resilver or scrub, no errors; the IPS and the node both check).
  The pool stays online on the other disk with no redundancy: `status` shows
  it and an issue (`pool-no-redundancy`, warning) stays open. Nothing else is
  done to the disk; a later `create` or `pool-attach` on it needs `--wipe`
  (`docs/STORAGE-FAULTS.md`, "One disk out of a mirrored pool").

`controller show [--dry-run] [--json]`
: The HPE Smart Array controller of the host, read only, with serial numbers and WWIDs replaced by `-` (`docs/STORAGE-CONTROLLER.md`).

`controller release --slot N --drives A,B --confirm-drives A,B [--apply] [--dry-run] [--json]`
: Makes exactly those two drives available to the OS; without `--apply` the node prints the `ssacli` commands and changes nothing (`docs/STORAGE-CONTROLLER.md`).

`adopt-pool --from <from-host> [--apply] [--json]` (run as `hps-storage <to-host> adopt-pool ...`)
: The cluster VM of a disk host takes over the pool of the bare machine it replaced. A dry run unless `--apply`: it prints the
  checks, the node calls, the key copy, the registry writes and every workload leg and export that names the old host and goes
  stale, and changes nothing. Each refusal is named and exits 3 before any write (`docs/BOOTSTRAP.md`, "Taking over the host's pool").

`pool-attach <pool> <disk-id> [--wipe] [--dry-run] [--json] [--allow-any-pool-name]`
: The way back: gives a single-disk pool a second disk (whole, unused, at
  least as large). Waits for nothing; the resilver runs and `status` shows it.

`zvol-create <pool>/enc/[vm/]<name> <size> [--dry-run] [--json]`
: Creates a zvol.

`zvol-destroy <pool>/enc/[vm/]<name> [--dry-run] [--json] [--allow-any-pool-name]`
: Destroys a zvol.

`zvol-grow <pool>/enc/[vm/]<name> <new size> [--dry-run] [--json]`
: Grows a zvol to the new total size; it never shrinks.

`zvol-list [--json]`
: Lists the zvols.

`export <pool>/enc/[vm/]<name> --iqn <iqn> --initiator <iqn> [--portal <ip>] [--dry-run] [--json]`
: Exports a zvol as an iSCSI target and records it. The portal defaults to the
  host's registry IP.

`unexport <iqn> [--dry-run] [--json]`
: Removes an export.

`vdev-online <pool> <vdev> [--dry-run] [--json]`
: Brings a returned disk back (`zpool online`, `zpool clear`). Refused while the
  disk is still away.

`zfs-set <pool>/enc[/[vm/]<name>] <prop>=<value>... [--dry-run] [--json]`
: Sets `sync=standard|always|disabled` or `logbias=latency|throughput`, and
  nothing else.

`forget-key [--yes] [--dry-run] [--json]`
: Forgets the host's stored key.

## hps-workload

Virtual-machine workloads. `<name>` is the workload, stored as
`workloads/<name>.json`. `--vm <vm>` narrows a verb to one VM.

`hps-workload define <name> [--replace] [--dry-run] [--json]`
: Reads the JSON definition on stdin, checks it and stores it. An existing
  definition is replaced only with `--replace`; when the workload exists that is an edit of the machine, every changed
  field classified `LIVE`, `NEXT START`, `STORED` or `REFUSED` (`docs/WORKLOADS.md`); a new disk after the machine's disks is added (volumes made, handed to a running guest with
  `vm-disk-add`, or defined in at the next start), and an edit that stopped part way is marked `disks_pending` and finished by the same `define --replace`, or backed out by it without the disk. Through `hps-op` this is `hps-workload-define` (see below).
  A disk may be `{"name": "data", "host_disk": "<by-id name>"}`: a whole disk of the compute host, handed over as it is
  (operator's definitions only; refused by the node when mounted, held, in a pool or md array, a partition, or
  another machine's). A `boot: network` machine may have no disk (`docs/WORKLOADS.md`).
  A disk may be `{"name": "scratch", "memory": "8G"}` (64M to 64G, a tenant's define too): a disk held in the memory of the compute
  host, made at each start, empty, gone at the stop; its size counts as memory of the machine in every budget and as no disk. Not
  the first disk of a `boot: disk` machine (`docs/WORKLOADS.md` "A disk held in memory").

`hps-workload show-definition <name>`
: Prints the stored JSON.

`hps-workload create <name> [--resume [--image-written]] [--dry-run] [--json] [--allow-any-pool-name]`
: Builds the instance. `--resume` continues an unfinished create.

`hps-workload start <name> [--vm <vm>] [--no-boot-wait] [--dry-run] [--json]`
: Starts the VMs. A VM that boots from the network first waits up to cluster
  key `boot_ready_wait_seconds` (default 60) for this IPS's DHCP, TFTP and HTTP
  boot services, and is refused (exit 3, a notice line) naming what does not
  answer; `--no-boot-wait` skips that. Only a VM with a NIC on the provisioning
  network is gated: a nested cluster's VM on a fabric net boots from its own IPS.
  A VM with a `boot_server` waits instead for that guest to be ready (up to `boot_server_wait_seconds`,
  default 600) and is refused (exit 3) naming it; `--no-boot-wait` skips that too.
  The boot-stalled watch (`hps-issue-watch`, kind `boot` lines,
  `docs/BOOT-RELIABILITY.md`) is off until `boot_stall_window_seconds` is set
  (suggested 180, after a trial on one disposable VM); it resets only a VM this
  IPS can expect to see boot and that was started after the watch was enabled,
  one per scan, never on a draining host. `status` shows `no netboot seen since
  start (N s)` for a VM this IPS boots.

`hps-workload stop <name> [--vm <vm>] [--force] [--dry-run] [--json]`
: Stops the VMs.

`hps-workload restart <name> [--force] [--dry-run]`
: `stop`, then `start` of the whole workload, each as the verb alone is: the same refusals, the same exit codes
  and the boot gate of `start`. `--force` is `stop --force`. It stops at the first half that does not end 0, says
  which half (`restart <name>: stop failed (exit N); nothing was stopped or started; start was not run`, or `restart <name>: start refused (exit 3); stop done`)
  and exits with that half's code. No `--vm`, no `--json`. `hps-tenant <tenant> restart` runs the same two steps.

`hps-workload suspend <name> [--vm <vm>] [--dry-run] [--json]`
: Saves each VM's memory on its compute host and stops it, so a long job
  survives a planned host reboot.

`hps-workload resume <name> [--vm <vm>] [--dry-run] [--json]`
: Brings a suspended VM back where it left off (a guest paused by a disk I/O
  error is `resume-paused`).

`hps-workload resume-paused <name> [--vm <vm>] [--any-reason] [--dry-run] [--json]`
: Resumes a guest paused by a disk I/O error (not `resume`, which restores a
  suspended guest from its state file): `vm-resume`, which checks every disk
  of the guest first and refuses (3) naming what is unhealthy. Without `--vm`
  only the paused VMs are resumed. A guest an operator paused is refused unless
  `--any-reason`. The healer does this by itself for `guest-paused` issues.

`hps-workload destroy <name> [--forget] [--dry-run] [--json] [--allow-any-pool-name]`
: Removes the instance and keeps the definition; `--forget` removes that too, and forgets the registry host record of each VM (a network-booted VM onboards itself as a host keyed by its MAC) the way `hps-onboard forget` does.

`hps-workload forget <name> [--dry-run] [--json]`
: Removes a stored definition that has no workload behind it, and the DHCP reservations it holds. Refused (3) when
  a record exists (use `destroy --forget`) or when there is no definition. Open through ips-admin; a tenant
  credential cannot run it. `hps-tenant <tenant> stop|restart <workload> --force` forces the stop.

`hps-workload status <name> [--vm <vm>] [--dry-run] [--json]`
: Shows each VM's latest utilisation and its addresses.

`hps-workload grow-disk <name> <vm> <disk> <new size> [--dry-run] [--json]`
: Grows one disk of a VM, a mirrored one too (running or stopped; never smaller; a leg grown and the other not is a legal stop, run it again). The filesystem inside the guest is grown there.

`hps-workload console <name> [--vm <vm>] [--lines N] [--dry-run] [--json]`
: Prints the tail of each VM's serial console log (read-only), `N` from 1 to
  10000.

`hps-workload report <name> [--vm <vm>] [--no-probe] [--since <N>m|h|d] [--json]`
: Read-only answer, per VM on one screen, to "where is its storage, why will it
  not start, what were the last errors": each disk's mirror, legs and storage
  hosts from the IPS's records alone, the live facts only when a node answers
  (`--no-probe` calls no node), the last failed or refused operation, the open
  issues and the newest error lines within `--since` (default 24h, at most 7d).
  Writes nothing (`docs/WORKLOADS.md` "report").

`hps-workload autostart <host> [--after-job <id>] [--dry-run] [--json]`
: Starts, on a compute host that has returned after a restart, each guest the
  records say is running whose node state is not running (nodes and storage
  providers first, then routers, then class 1 to 4). It never starts a guest
  recorded stopped or suspended, nothing on a host carrying the `drain` mark, and
  nothing when cluster key `workload_autostart` is `off`. The IPS runs it by
  itself after the host paired and its storage is up; by hand `--dry-run` shows
  the order and sends nothing (`docs/WORKLOADS.md` "Guests after a host restart").

`hps-workload list [--project <P>] [--tenant <T>] [--json]`
: Lists every recorded workload: name, project, state, class, hosts,
  VM count, first address, creation time, tenant. `--tenant` keeps one tenant's.

`hps-workload capacity [--json]`
: The cluster's capacity and what the stored definitions commit: per compute host and in
  total the guest memory and vcpus, per storage pool its size and what the disks commit
  (every leg counted), per tenant its allocation and use. Read-only. A host or pool that
  cannot be read is named, the total's limits are left out and the exit status is 1
  (`docs/WORKLOADS.md` "Capacity", `docs/TENANTS.md`).

`hps-tenant-admin set <tenant> --mem-mib N --vcpus N --disk-gib N --workloads N --net NAME... [--segments N] [--host H [--host H ...]] (--disk-host A --disk-host B | [--disk-host A] --single-copy) [--label L [--label L ...]]`
: Sets the tenant's allocation (the cluster key `tenant_allocation_<tenant>`), held by
  `hps-workload define` and `set --tenant`. two `--disk-host` options mirror every disk the tenant defines across the two
  storage hosts (the guest sees one mirrored disk; a disk host equal to `--host` is a local leg, any other a remote leg HPS makes);
  `--single-copy` says one copy only; neither, or both, is refused; several `--host` options name several compute hosts and HPS chooses
  among them at each tenant define (the host with the fewest of the tenant's machines, then the most free memory, then by name; a
  definition may carry `apart_from`, a list of the tenant's own workloads to keep off); every disk host is then a storage host that is none of them,
  and `--single-copy` alone is refused;
  an older allocation with neither refuses a tenant define. Mirrored disks count every leg, so double. `show <tenant>`, `list` and `unset <tenant>`
  (refused while the tenant owns a workload or a segment). `--segments N` is how many segments the tenant may make itself (default 0);
  `show` flags a listed network the layout no longer has. `--label` (repeatable, default none) lists the labels the tenant may ask for in a
  definition's `needs`; HPS then places the workload only on hosts that carry them. An operator's tool: no tenant credential
  runs it (`docs/TENANTS.md`).

`hps-segment create <name> [--tenant <t>] [--over <net>] [--json]`, `remove <name>`, `list [--tenant <t>]`, `show <name>`
: VXLAN segments (`docs/TENANTS.md` "Segments"): a layout network of kind `vxlan` with a number from 10000 to 19999 and the bridge
  `br-s<number>`, built on every transit host (`net-vxlan-ensure`). HPS gives it no addresses and no DHCP. With `--tenant` the name
  given is the short one and the stored name `<tenant>-<name>`; the tenant needs an allocation. `remove` acts on a segment only (never a
  hand-written network), is refused while a stored definition names it or another tenant's allocation lists it, and runs
  `net-vxlan-remove` on every transit host. Exit 0, 3 refused, 4 done but N host(s) not built (create) or not cleaned (remove).
  Open through the operator API; no tenant credential runs it.

`hps-workload rename <old> <new> [--dry-run] [--json]`, `hps-tenant <tenant> rename <old> <new> [--dry-run] [--json]`
: A stopped workload under another name; its machines are named after it (`<old>-x` becomes `<new>-x`), its disks, MACs and reserved address are kept
  and nothing on a node is renamed, copied or moved (the volumes keep the names they were made with, `workloadstorage_<new>` says which). Refused while a
  machine runs, when the new name is taken, for several machines that do not carry the workload name, and for another tenant's workload. The guest's own
  host name is not touched (a guest named by DHCP has the new name at its next boot). An interrupted rename is finished by running it again, put back by
  `rename <new> <old>`. Exit 0 renamed or planned, 3 refused, 2 usage, 1 failed. See `docs/WORKLOADS.md` "Renaming a workload".

`hps-workload release <name> [--dry-run] [--json]`
: Releases the workload of a machine that becomes a host VM of a bootstrap host: the workload record and the libvirt definition on its compute host go; no disk,
  host record or reservation is touched; the stored definition stays and `create` brings the workload back. Only for a workload whose every disk is a
  `host_disk` or that has none (a volume-backed disk is refused, 3); the machine must be shut off; a compute host that does not answer: registry only, and
  the result says the definition was not removed. Exit 0 released or planned, 3 refused, 2 usage, 4 not found, 1 failed. See `docs/WORKLOADS.md` "Releasing a workload".

`hps-workload volumes [--tenant <t>] [--no-probe] [--json]`, `hps-tenant <tenant> volumes [--no-probe] [--json]`
: The volumes of the cluster: owner (workload, machine and disk; `kept, no machine`; or `unowned`), size, copies, the host of each copy and its state
  (`present`, `missing`, `unreachable`, `not-probed`). An unowned volume is shown and never touched. The tenant sees its own volumes only, with no host. See `docs/WORKLOADS.md` "Volumes of the cluster".

`hps-workload snapshot <name> <vm> <disk> <snapshot>`, `snapshots <name> [<vm> <disk>] [--no-probe]`, `snapshot-delete <name> <vm> <disk> <snapshot>`, `put-back <name> <vm> <disk> <snapshot> [--destroy-later]`, each with `[--json]` and (not `snapshots`) `[--dry-run]`; the same four under `hps-tenant <tenant>` on the tenant's own workloads
: A snapshot of the disk of a STOPPED machine, every copy of a mirrored disk as one operation (a failing later copy rolls the earlier ones back, or marks the snapshot partial and unusable, and says which). A machine that runs is refused with the reason (no guest quiesce). `put-back` rolls the disk back; it is refused for a running machine, a partial snapshot, a disk grown since, and, naming them, later snapshots unless `--destroy-later`; a put-back that stops part way marks the machine and it does not start until the same put-back is run again. A snapshot counts against the disk allocation as the space it holds (ZFS `used`, summed over the copies, rounded up to a MiB). `destroy` and `drop-disk` refuse naming the snapshots a disk would lose unless `--with-snapshots` (the tenant deletes them first); `rename` carries them, `grow-disk`, `move` and `migrate` leave them. `status` names them. Exit 0 done or planned, 3 refused, 4 not found, 2 usage, 1 failed. See `docs/WORKLOADS.md` "Snapshots of a stopped machine's disk".

`hps-tenant <tenant> labels [--json]`
: The labels the tenant's allocation lets it ask for in the `needs` of a definition, one on each line. Nothing of any host.

`hps-tenant <tenant> console <workload> [--vm NAME] [--lines N] [--json]`
: The serial console text of the tenant's own machines (the last N lines, 1 to 500, default 200), the guest's own text only: no host
  name, no HPS heading or node line. Another tenant's or a missing workload gives the refusal of `status` (exit 3). A machine that is
  not running or cannot be read gives `hps-tenant: the console of <workload> cannot be read now; the HPS operator has the detail`
  (exit 1). Read-only, no lock.

`hps-tenant <tenant> images [--json]`
: The names and sizes (bytes) of the images a definition may name, as `hps-workload images` lists them, without path, checksum or host.

`hps-tenant <tenant> segment create <name>`, `segment remove <name>`, `segment list`
: A tenant's own segments (`<tenant>-<name>`), up to the `segments` figure of its allocation (exit 3 beyond it). A segment that is not
  the tenant's, or does not exist, gives one line, `hps-tenant: no segment <name> of tenant <tenant>` (exit 3). Exit 4: done, but not
  yet built or cleaned on some hosts.

`hps-tenant-admin login-issue <tenant> <name>`, `login-list [<tenant>] [--json]`, `login-revoke <tenant> <name>`
: A full operator's tenant logins, through the operator API: `hps-op --cred FILE hps-tenant-login-issue <tenant> <name> > <name>.cred`
  (mode 0600; the file is secret, allowlisted `output=confidential`, never stored or logged), then
  `hps-op --cred FILE hps-tenant-admin login-list|login-revoke ...`. The tenant needs an allocation; a login is
  always bound to a tenant; list and revoke see tenant-bound logins only, and revoke needs the exact tenant (any
  other answer is "No login <name> for tenant <t>", exit 4). Never a full operator (`hps-operator`, root on the
  IPS). A tenant credential runs none of it (`docs/TENANTS.md`, `docs/OPERATOR.md`).

`hps-workload reserve <name> [--dry-run] [--json]`
: Records the DHCP reservation of each NIC of the workload's VMs that holds a
  lease and has none, by MAC (`create`, `start`, `stop`, `suspend` and `resume` do it for a
  NIC that holds a lease; `status` and `list` only read), moves a
  reservation to the new MAC of a re-created VM, and regenerates the IPS's DHCP
  and DNS files. No VM is touched. `destroy --forget` releases it.

`hps-workload set <name> [--flavour <F|none>] [--egress <h1,h2|none>] [--dns <wildcard|none>] [--dry-run] [--json]`
`hps-workload set <name> [--vm <vm>] [--provides-network <on|off>] [--priority <1-5>] [--boot-server <workload[/vm]|none>] [--boot-nic <n|none>] [--dry-run] [--json]`
`hps-workload set <name> [--vm <vm>] [--disk <disk>] [--disk-mbps <n|derived>] [--disk-iops <n|none>] [--dry-run] [--json]`
: Changes exactly the declared `flavour`, `egress` and `dns` of an existing
  workload's stored definition (`define --replace` refuses while it exists),
  checked as `define` checks them. Nothing else changes; no VM is touched.
  `--disk-mbps` and `--disk-iops` change a disk's throughput limit (`mbps_max`
  1 to 999999 MiB/s, `iops_max` 1 to 99999999) in the stored definition without
  destroying the workload; `derived` removes an explicit `mbps_max` so the
  limit `define` derives applies, `none` removes `iops_max`. `--vm` and
  `--disk` may be left out when there is only one. The change reaches the guest
  at its next `start` after it is shut off; a running guest is not touched.

`hps-workload egress [--project <P>] [--json]`
: Lists the workloads whose definition declares `egress` hosts, with flavour,
  state and addresses. It grants nothing; `lab/egress-allow` makes the proxy's
  per-address allowances from it, for the hosts the owner approves per flavour.

`hps-workload set <name> --tenant <T|''> [--dry-run] [--json]`
: Sets (or, with an empty value, removes) the workload's tenant label in its
  definition and its record (`docs/TENANTS.md`). No guest is touched.

`hps-workload set-class <name> <1-4> [--dry-run] [--json]`
: Sets the workload's class in its definition and its record: 1 core,
  2 customer-facing, 3 ordinary (the default), 4 batch and test. A definition
  may carry it as the top-level key `class`. No guest is touched.

`hps-workload move <name> [--to <host>] [--dry-run] [--json]`
: Moves a STOPPED workload whose disks are all on storage hosts to another
  compute host; the next `start` runs it there. Refused (exit 3, nothing
  changed) unless the old host answers and confirms that its guests are shut
  off and hold none of their disks: a host that does not answer is the fenced
  case, which this verb does not handle, and there is no force. Each export
  is replaced by one for the new host's initiator alone (the guest must be
  stopped for that). Without `--to` a tenant's workload is placed among the
  allocation's hosts, the current one left out; an operator's needs `--to` (only `drain` chooses for it, among every usable compute host).
  A move that stopped part way marks the record (`move_pending`): `start`
  refuses until `move` is run again, to the same host or `--to` the old one.
  A finished move takes the workload's entries out of the old host's drain
  record (the mark and other entries stay).

`hps-workload drain <host> [--include-nodes] [--migrate | --no-migrate] [--dry-run] [--json]`
: Empties a compute host before a planned reboot. Marks it not placeable (host
  key `drain`; `create`, `start` and `resume` refuse it), then handles each
  running guest, class 4 first: class 4 is stopped, a running guest of class 1 to 3 is suspended (class 3, 2 and 1), or with `--migrate` migrated (`migrate`)
  to another host when one can take it (`--no-migrate` is accepted and is the default). On a host with no storage
  pool a guest of class 1 to 3 cannot be suspended, so its workload is stopped
  cleanly, moved as `move` moves it (the host is chosen by placement: allocation,
  needs, apart_from, never a draining host) and started there (action `move`); one
  that cannot be moved is left, never forced. A guest that is a cluster
  node is never suspended: drain refuses while one runs there, or with
  `--include-nodes` stops them last. `--dry-run` prints the plan with each
  guest's memory and estimated state file size, and for a move the host it would go to or why it cannot.

`hps-workload undrain <host> [--dry-run] [--json]`
: Resumes what drain suspended and starts what drain stopped, class 1 first,
  and clears the mark. What was already stopped or suspended stays so; a workload
  drain moved stays on its new host (the output says where), and an entry whose workload
  an operator has moved since is skipped. After a
  partial failure the record keeps the failures; run it again.

`hps-workload images [--json]`
: Lists the image catalogue with size and sha256.

## hps-workload-define

Only through the operator API. It is the form of `hps-workload define` that
takes the definition as confidential input.

```bash
hps-op --cred FILE --input hps-workload-define web-1 < web-1.json
```

Add `--dry-run` to check the definition and write nothing, `--replace` to
replace an existing one.

## hps-issues

The issue register: what the IPS found wrong, healed or left for a person.

`hps-issues list [--all] [--json]`
: Lists unresolved issues (open, healing, needs-human). `--all` adds resolved
  ones.

`hps-issues show <id> [--json]`
: Shows one issue with its trail.

`hps-issues open --kind K --key-field k=v [--key-field k=v]... [--severity urgent|warning] [--summary S|-] [words...]`
: Files an issue, or adds to the unresolved one of the same key. The default
  severity is warning.

`hps-issues resolve <id> --by TEXT|- [words...]`
: Resolves an issue by id. `-` reads the text from standard input.

`hps-issues resolve --kind K --key-field k=v... --by TEXT|- [words...]`
: Resolves the unresolved issue of a key.

`hps-issues note <id> TEXT|- [words...]`
: Adds a note to the trail.

`hps-issues retry <id>`
: Puts an issue back to open with its heal backoff reset. Refused for a
  resolved issue.

Through `hps-op`, text with spaces or other characters goes through
`hps-issues-input` with `--input`.

## hps-metrics

Read-only results of `hps-monitor`. The target is `<mac|hostname|ips|all>`.

`hps-metrics last <target> [--json]`
: Each host's latest check results and utilisation. `ips` is the IPS itself.

`hps-metrics series <target> [--hours N] [--step S] [--json]`
: One host's utilisation per bucket. `--hours` 1 to 168 (default 24), `--step`
  30 to 86400 seconds (default 300). With `all`, every host's compound only.

`hps-metrics series <mac|hostname> --guest <vm> [--hours N] [--step S] [--json]`
: One guest of a compute host: cpu, memory, vcpus and disk and network rates.

`hps-metrics usage [--hours N] [--step S] [--json]`
: What is using the cluster, in one call: every guest and each host's own share,
  for cpu, memory, disk I/O and network, now and per bucket. `--hours` 1 to 168
  (default 1), `--step` 30 to 86400 (default 60), at most 1440 buckets. Without
  `--json`, the top 10 consumers of each resource and the cluster total.
  A nested row is marked `*` after its host name.

## hps-log

Read-only syslog lines, newest last, secrets shown as `[redacted]`. `--lines N`
without `--since` is the newest N matching lines (newest file first, from its end
backwards, a 64 MiB budget per source); a read that hit the budget says how far
back it got (`scanned_back_to`). The event, audit and metrics views hold this
cluster's lines only (a sender in the cluster's own networks, a host name of the cluster): lines
another cluster's IPS forwarded here (`s1.ips`) or a foreign machine sent are in the day files, not in
`attention` or `events`.

`hps-log attention [--since 1h] [--json]`
: Is anything wrong: the open problems from the event lines, at most a
  screenful. Exit 0 nothing needs attention, 10 attention, 11 the events could
  not be read (never "no problems").

`hps-log events [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]`
: The event lines (what happened, in a fixed vocabulary).

`hps-log audit [--lines N] [--since T] [--grep WORD] [--json]`
: The audit records: ctrl-exec and operator calls with identity.

`hps-log host <mac|hostname> [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]`
: The lines the IPS received from a host.

`hps-log ips [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]`
: The IPS's own lines (and its DHCP lines).

`hps-log dns [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--outside] [--json]`
: The DNS query log (`ips/dnsmasq`): every query and its answer. `--outside`
  keeps only the lines about a name outside the cluster's own domain. `--grep`
  takes a name or a client address.

`hps-log tenant <name> [--host H] [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]`
: The lines a tenant's forwarder sent (cluster key `syslog_tenant_forwarders`), filed under
  `tenant/<name>/<host>/<date>.log` and never in the views. Every host of the tenant merged by time,
  or one with `--host`. Exit 4: the tenant has no forwarder, or no lines yet.

`--lines` defaults to 50 (at most 500). `--since` is 1 to 43200 minutes, or a
number with `m`, `h` or `d` (`30m`, `1h`, `2d`); rotated and compressed files
are read. `--min-level` is `warning` or `error`. `--grep` takes one word.
Files, markers and retention: `docs/LOGGING.md`.

## hps-pins

Node image pins on the IPS.

`hps-pins list [--json]`
: Lists pins with date, size, profiles and the hosts pinned to each.

`hps-pins verify (<pin> | --all) [--json]`
: Checks hashes and sizes of a pin's files. FAIL lines name the file.

`hps-pins prune [--keep-previous N] [--dry-run]`
: Removes pins nothing references, keeping the newest N (default 1). `--dry-run`,
  `--keep-previous` and `--all` belong to one verb each (prune, prune, verify);
  any other verb refuses them (exit 2) before it does anything.

`hps-pins delete <pin>`
: Deletes one pin that nothing protects.

`hps-pins latest <pin>`
: Points `nixos/latest` at a pin that verifies.

## hps-bootstrap images

The bootstrap layer images a boot server holds under `<hps-resources>/bootstrap/`. Detail: `docs/BOOTSTRAP.md`, "Listing and pruning the held images".

`hps-bootstrap image-list [--json]`
: Every image id with size, build time and why it is kept: `current` (the one `hps-bootstrap deploy` would use), `host HOST slot N`
  (the slot record that `hps-bootstrap disk-show HOST` writes), `host HOST bootstrap_version`, `newest` (the newest unreferenced image) or
  `unreferenced`. Also the package sets (the one `bootstrap/debs` links is marked) and each `failed-*.log` with its age. Read only.

`hps-bootstrap image-prune [--keep N] [--apply]`
: A dry run unless `--apply`. Removes the unreferenced images beyond the newest N unreferenced (default 1) and the `failed-*.log` older than 14
  days, and prints each with its size and the total freed. A package set is never removed. Refused (exit 3) while a layer host has no slot
  record (it names the host: run `hps-bootstrap disk-show HOST`), and when no image is published.

`hps-bootstrap image-export [--image VERSION] [--archive ID] [--apply]`
: A dry run unless `--apply`. Makes the package sets `packages/bsl-image/<VERSION>/` (the published image) and `packages/ips-image/<ID>/` (the container
  archive and its `.sha256`) for a boot server that receives everything by carry-in, and prints the two `NAME:VERSION` tokens to carry. An equal set is `unchanged`; a set that differs is refused.

`hps-bootstrap image-import [--apply]`
: A dry run unless `--apply`. On the inner boot server: checks the sets `bsl-image` and `ips-image` against their manifests, then puts `bootstrap/<VERSION>/` and
  `packages/cnh/hps-container-<ID>.tar` with its `.sha256` in place. A version in place with equal content is `unchanged`; one that differs is refused. `docs/BOOTSTRAP.md`, "A boot server that receives everything by carry-in".

## hps-state

The generation counter and the copy of the IPS state to the layer hosts (`docs/STATE.md`). Through the operator API: `hps-op --cred FILE hps-state status`.

`hps-state generation`
: The generation counter of the state.

`hps-state targets [--json]`
: The hosts a push goes to.

`hps-state status [--json]`
: The generation now and, for each target, the generation it holds, how long ago it last confirmed a push and its last error.

`hps-state push [--target HOST]... [--json]`
: The boot server sends its state to the paired layer hosts, or to those named. Exit 0 when every one holds the generation, 1 when not. A second push waits for the one that is running.

`hps-state freeze [--reason TEXT-TOKEN]` and `hps-state thaw`
: Refuse every change of the state, and end that. Reads, the push and the boot of a known node go on while frozen (`docs/STATE.md`, "The freeze").

`hps-state replica-setaside HOST [--apply]`
: A dry run unless `--apply`. Moves a replica of a higher generation than this boot server's, on one state target, to its archive, so that the next push is taken as a first copy. Refused (exit 3) for a host that is not a target, for the host that holds the boot server, and while frozen.

## hps-segment

VXLAN segments (`docs/TENANTS.md`, "Segments"). An operator's tool; a tenant credential cannot run it.

`hps-segment create <name> [--tenant T] [--over NET] [--json]`
: Makes a segment: a VNI from 10000 to 19999 and the bridge `br-s<vni>` on every transit host, with no addresses and no DHCP. With `--tenant`, `<name>` is the short name and the stored name is `<tenant>-<name>`. `--over` names the transit network when the layout has more than one. Refuses an existing name.

`hps-segment list [--tenant T] [--json]` and `hps-segment show <name> [--json]`
: Read the segments.

`hps-segment remove <name> [--json]`
: Removes a segment. Refuses a network that is not a segment and a segment a stored definition names. Exit 4 when some hosts were not built or cleaned.

## hps-key-servers

`hps-key-servers list [--json]`
: Read-only. Every key server (Tang) the layer hosts are wrapped for, whether it answers now and when that was checked, and for each layer host its state volume (open or closed), its threshold, how many servers answer for it and whether the volume opens at its next start. A server named in the cluster key `keyserver_recovery` is the recovery key server, normally not running. No key is read or printed (`docs/STATE-KEYS.md`). Through the operator API: `hps-op --cred FILE hps-key-servers list`.

## hps-bootstrap state-key and key-server

The state volume of a layer host and the key servers it is wrapped for (`docs/STATE-KEYS.md`). Each verb is a fixed call to the host over ctrl-exec.

`hps-bootstrap state-key HOST check|status`
: Reads: whether the key servers of the host answer and advertise, and what opens the volume when one is down. Changes nothing.

`hps-bootstrap state-key HOST init`
: Makes the state key on the host, wraps it under the key servers, formats and closes the volume. The key is never an argument, a log line or a reply.

`hps-bootstrap state-key HOST servers URL [URL...]`
: Changes the key servers of a deployed host without a redeploy: each URL is `http://name.local` or `http://a.b.c.d[:port]`, at most 8. The host checks that its present key unwraps and that every server answers, then rewraps the key.

`hps-bootstrap state-key HOST discard [--apply]` and `hps-bootstrap state-key HOST open`
: `discard` undoes a volume that `init` left half made (a dry run unless `--apply`). `open` opens and mounts the volume with the wrapped key when the boot-time unit is not waiting for it.

`hps-bootstrap key-server HOST setup [--port N [--keep-port M]]` and `hps-bootstrap key-server HOST status`
: `setup` makes the host a key server (port 80 unless `--port`; a host that runs or may float the boot server needs `--port`) and prints its URL. `status` changes nothing.

## hps-bootstrap float

The floating boot server (`docs/BOOTSTRAP.md`, "The floating boot server"; ADR 0013). `HOST` is a layer host.

`hps-bootstrap ips-float HOST [--json]`
: Reads, and changes nothing: the role of the instance (`active`, `warm`, `starting` or `held`), the switch, the hold mark, the last decision and election, the generation it holds, whether it is ready and the peers it has heard.

`hps-bootstrap ips-float HOST --enable|--disable|--rank N|--hold|--release [--apply]`
: One of the five at a time; a dry run unless `--apply`. `--enable` and `--disable` set the switch (off by default); `--rank N` (1 to 999, default 100) decides which instance is chosen first at a takeover; `--hold` makes an instance that never takes over and `--release` removes the hold.

`hps-bootstrap ips-float HOST --move [--apply]`
: The planned move of the boot server to the warm instance `HOST`, run against the boot server that serves now. A dry run unless `--apply`.

`hps-bootstrap ips-state-target HOST --off|--on [--apply]`
: Sets whether this boot server sends its state to `HOST`. A dry run unless `--apply`.

`hps-bootstrap ips-carry HOST --from http://A.B.C.D[:PORT] --manifest HEX64 [--no-restart] [--apply]`
: Brings new code and package sets to the boot server on a layer host from another boot server that publishes its tree.

## hps-bootstrap host VMs

The host virtual machines of a deployed layer host, which network-boot as storage and compute hosts (`docs/BOOTSTRAP.md`, "Host VMs"). `NAME` is 1 to 17 of `a-z`, `0-9` and `-`.

`hps-bootstrap host-vm-list HOST`
: Reads the VMs and their state; a VM that is not running says why, and a paused one shows the tail of its QEMU log.

`hps-bootstrap host-vm-add HOST NAME --mac MAC --memory MIB --vcpus N --order N [--disk ID ...] [--bridge br-NAME ...] [--reserve MIB] [--apply]`
: Adds a VM; a lower `--order` starts first. A dry run unless `--apply`. `host-vm-change` takes the same options, each optional, and keeps what it is not given.

`hps-bootstrap host-vm-start|host-vm-stop|host-vm-remove HOST NAME [--apply]`
: Start, stop or remove one VM. A dry run unless `--apply`.

`hps-bootstrap host-vm-resume HOST NAME [--any-reason] [--apply]`
: Resumes a VM libvirt has paused. Refused (exit 3) when the VM is not paused, and when it is paused for a reason other than an I/O error unless `--any-reason`.

## hps-bmc

Out-of-band power and console. `<host>` as above.

`hps-bmc status|on|off|force-off|reset|pxe-once|identify <host> [--json] [--no-boot-wait]`
: Power and identify actions. `status --json` returns power, model, serial and
  BMC firmware. `on` and `pxe-once` first wait for the boot services as
  `hps-workload start` does, and are refused (exit 3) while they do not answer;
  `--no-boot-wait` skips that.

`hps-bmc storage <host> [--json]`
: The array controllers, logical drives and physical drives of an HPE iLO (read-only; "Storage" in `docs/BMC.md`); no serial numbers, WWIDs or SMART figures.

`hps-bmc sensors <host> [--json]`
: Fans, temperatures and power as the BMC reports them (read-only; "Sensors" in
  `docs/BMC.md`). The boot server records them every monitor tick as the check `bmc`
  (`docs/MONITORING.md`).

`hps-bmc console <host> [--seconds N]`
: Serial console: stdin in, output out; ends after N seconds (1 to 3600,
  default 600).

`hps-bmc set <host> --driver NAME|auto [--addr A] [--option k=v]...`
: Sets the host's BMC driver.

`hps-bmc credential <host|device:NAME> [--user U]`
: Stores a BMC credential from stdin: the user line, then the password line
  (with `--user`, the password only).

`hps-bmc device set <name> [--addr A] [--option k=v]... | list | delete <name>`
: Manages named BMC devices.

`hps-bmc select <host>`
: Chooses the driver from the stored audit.

`hps-bmc list [--json]`
: Lists BMC settings.

## hps-cluster-config

Cluster keys. The cluster defaults to the active one; `--cluster NAME` selects
another.

`hps-cluster-config [--cluster NAME] questions [--json]`
: Lists the keys that can be set.

`hps-cluster-config [--cluster NAME] show [--json]`
: Shows the configuration.

`hps-cluster-config [--cluster NAME] get KEY`
: Prints one key. An unset key with a default prints `KEY is not set (default V)` and exits 0; exit 4 when it is unset and has none.

`hps-cluster-config [--cluster NAME] set KEY VALUE [--dry-run] [--json]`
: Sets one key.

`hps-cluster-config [--cluster NAME] apply FILE|- [--dry-run] [--json]`
: Applies `key = value` lines or a JSON object. On a validation error nothing
  is written.

`hps-cluster-config [--cluster NAME] export [--json]`
: Exports the configuration.

The storage-fault keys `vm_disk_error_policy`, `iscsi_max_sectors_kb`,
`iscsi_replacement_timeout` and `storage_min_free_pct` are set the same way;
what they do is in `docs/STORAGE-FAULTS.md`.

`hps-cluster-config sysadmin-key list [--json]`
: Lists the installation's sysadmin SSH public keys: type, SHA256 fingerprint, comment.

`hps-cluster-config sysadmin-key add FILE|-`
: Adds the one public key in FILE (or on stdin). Refused: more than one line,
  options, DSA, RSA under 3072 bits, a base64 error, a private key, a duplicate
  key. Written atomically, mode 0644.

`hps-cluster-config sysadmin-key remove FINGERPRINT|COMMENT [--allow-empty]`
: Removes one key. The last key is refused without `--allow-empty`. Nodes take a
  change at the next `bundle-refresh` or boot. `--config-base DIR` selects another
  config base; the file is for the installation, not a cluster, so `--cluster` does not
  apply. Exit 3 refused, 4 no such key.

Through `hps-op`, values that do not fit an argument go through
`hps-cluster-config-apply` with `--input`.

## hps-dns-upstream

The cluster as the DNS upstream of its routers (`docs/NETWORKING-DNS.md`). The
cluster defaults to the active one; `--cluster NAME` selects another.

`hps-dns-upstream show [--json]`
: Read-only. Prints what the resolver would be told and why: one forward per
  segment domain to the router that declares `provides_network` on it, whether each extra listen address is served (`not serving on <address>: the permit rules are not loaded`), the
  segments that get none and the reason, the upstreams, and each permitted
  source and why it is permitted. Writes nothing.

`hps-dns-upstream generate [--dry-run] [--json]`
: Writes `services/dns_servers` (dnsmasq `servers-file`) and
  `services/dns_permit.nft` from the registry. `--dry-run` prints without
  writing. Exit 0 unchanged, 10 changed, 1 failed, 2 usage. `dns_regenerate` runs it.

The keys are `network_dns_mode`, `network_dns_upstream`, `network_dns_permit`
and `network_dns_listen`, set with `hps-cluster-config set`. An empty permitted
list means the cluster's own networks and its routers only. Through the
operator API: `hps-op --cred FILE hps-dns-upstream show`.

## hps-maintenance

The declared maintenance window (`docs/OPERATOR.md`, "Maintenance windows"): a
record that a stop is planned, which changes no behaviour of the cluster.

`hps-maintenance open --reason TOKEN [--scope all|HOST[,HOST...]] [--until YYYY-MM-DDTHH:MMZ]`
: Opens the window. `TOKEN` is 1 to 64 of letters, digits and `_ . -`. The scope
  is `all` (the default) or registry host names; an unknown host is exit 4 and
  nothing is written. `--until` is a UTC time in the future. Exit 3 while a window
  is open. Prints `MAINTENANCE open id=ID reason=TOKEN scope=all|H1,H2 since=TIME until=TIME|-`.

`hps-maintenance close [--id ID]`
: Closes the open window; with `--id`, only that one (exit 3 otherwise). Exit 4
  when none is open. Prints `MAINTENANCE closed id=ID reason=TOKEN since=TIME closed=TIME`.

`hps-maintenance show [--json]`
: The open window, or `no maintenance window is open` and the last closed one.
  `--json` prints `{"open": OBJECT|null, "last": OBJECT|null}` on one line.

Open and close write the registry, so both refuse while the state is frozen: a
window is opened before a freeze. `show` works frozen. Through the operator API:
`hps-op --cred FILE hps-maintenance show`.

## hps-registry-keys

The registry key catalogue, and a read-only check of stored values.

`hps-registry-keys --check [--config-base DIR] [--system-db DIR]`
: Lists stored values that were turned into a number: a number where the
  catalogue declares the key as text, and any value in a float-exponent form
  such as `5.254000870E+13`. Prints scope, host (or cluster), key and the stored
  value. Exit 0 when clean, 1 when it found something. It changes nothing. A
  registry value is stored as the string given, so a MAC such as `5254000870e4`
  or a hex id such as `8187e907` is no longer altered; a value stored before
  that fix is set again with its right text.

## hps-operator

Operator credentials, run on the IPS.

`hps-operator issue <name> [--tenant <t>]`
: Prints a new credential once. Save it mode 0600 as the file for
  `hps-op --cred`. The name is 1 to 32 of `a-z 0-9 -`, starting with a letter.
  With `--tenant` the credential runs only `hps-tenant <t> ...` and `hps-tenant-define <t> ...` (`docs/TENANTS.md`).

`hps-operator list [--json]`
: Lists the names holding a credential, with the issue time and tenant.

`hps-operator revoke <name>`
: Stops the credential at once.

`hps-operator export`
: Rewrites the auth hook's digest file from the keysafe.

`hps-operator ca`
: Prints the API's TLS certificate.

## hps-ips-check

`hps-ips-check [--json] [--wait SECONDS] [--no-logger]`
: Self-check of the IPS: boot manager, TFTP, DNS, ctrl-exec, syslog, time,
  disk space, registry and pairing. Prints PASS, FAIL or WARN per check and
  writes `ips-check.json`. Exit 0 with no FAIL, 1 with any FAIL, 2 usage.

`hps-ips-check --boot-ready [--wait SECONDS] [--json]`
: Only the boot-services readiness check: dnsmasq running, DHCP and TFTP bound
  on the provisioning address with the boot files in place, the HTTP boot path
  answering. Exit 0 ready, 1 not ready (names what does not answer), 3 cannot
  tell, 2 usage. The same check gates `hps-workload start` and `hps-bmc`.

## hps-cluster-launch

`hps-cluster-launch FILE [--check] [--dry-run] [--from-step N] [--to-step N] [--json] [--continue] [--restart]`
: Takes a boot server from nothing to a cluster with its compute hosts assigned, paired and networked, from a definition
  file (`operator-menu/examples/cluster.conf`, `docs/CLUSTER-LAUNCH.md`). 21 steps (stage 1, the storage-class machines of stage 2 and the move of the boot server to the layer hosts of stage 3), bounded waits, a record in
  `$HPS_CONFIG_BASE/launch/NAME.json` that a plain run resumes from. `--check` is step 1 only; `--dry-run` runs reads only.
  Exit 0 done, 1 a step failed, 2 usage, 3 refused. Run in the boot server container as root; the menu form is
  New cluster, Launch from a definition file.

`hps-cluster-launch --save FILE`
: Writes the running cluster as a definition file, mode 0600.

`hps-service-address ensure|remove [--dry-run]`, `hps-service-address status`
: Adds or removes the boot server's movable address (`cluster-bootstrap.sh --service-address`,
  `docs/CLUSTER-CONFIG.md`, "The service address"). `ensure` refuses with exit 3 when another machine answers for it.
  The container runs `ensure` at every start; `hps-bootstrap ips-standdown` runs `remove`.

`hps-menu-hosts waiting [--json]`
: The machines that wait for a person: offered (adopt or ignore) and held without a role. The top menu item
  Machines waiting for you.

## hps-op and hps-run

`hps-op [--ips URL] --cred FILE [--input] [--timeout S] [--json] <tool> [args...]`
: Runs an `ips-admin` tool on the IPS's own agent and prints its output.

`--cred FILE`
: The credential from `hps-operator issue`; a file wider than 0600 is refused.

`--ips URL`, `--ca FILE`
: The API address and certificate; by default those in the credential.

`--input`
: Sends stdin as confidential input. For `hps-bmc-credential`,
  `hps-cluster-config-apply`, `hps-workload-define`, `hps-issues-input` and `hps-bootstrap-ips-op-input`.

`--timeout S`
: Seconds to wait (default 900). `--json` prints the API's JSON reply.

Tools it runs: `hps-onboard`, `hps-cluster-config`, `hps-cluster-config-apply`,
`hps-bmc`, `hps-bmc-credential`, `hps-node`, `hps-storage`, `hps-workload`,
`hps-workload-define`, `hps-pins`, `hps-ips-check`, `hps-monitor`,
`ips-syslog-forward`, `hps-repo`, `hps-log`, `hps-metrics`, `hps-issues`,
`hps-issues-input`, `hps-starter` (`list` and `verify` only), `hps-segment`, `hps-dns-upstream`, `hps-maintenance`, `hps-tenant`
(`<tenant> list|status|start|stop|restart|create|destroy|show-definition [<workload>]`, `<tenant> segment create|remove|list`, `<tenant> labels`),
`hps-tenant-define` (`<tenant> <workload>`, the definition as the run's input; with `hps-tenant`, the two
tools a tenant credential runs), `hps-tenant-admin` (the allocation; never a tenant's), `hps-bootstrap` (the hosts of
the bootstrap layer: every verb that acts on a host or reads, `build --dry-run` and `sync --dry-run`; never `ips-standdown`, a real
`build` or `sync`, or an option that names a path; `docs/BOOTSTRAP.md`, "Through the operator API") and `hps-bootstrap-ips-op-input`
(`HOST VERB`, the input of `hps-workload-define`, `hps-issues-input` or `hps-cluster-config-apply` as the run's input).

`hps-run`
: The node-script runner (`scripts/hps-run.sh`) that the tools use to reach a
  node, with `--input` for confidential input. It has no operator verbs.

# Exit codes and refusals

```datatable
columns: Code | Meaning
widths: 2cm | X
bold: 1
---
0 | Done.
1 | Failed: a node call or the operation did not complete.
2 | Usage: a missing or malformed argument.
3 | Refused: a rule stopped it and nothing was changed. The message names the reason.
4 | No such thing: host, workload, pin, issue, key or log.
```

Tool-specific codes:

`hps-node power-off`
: 0 – the BMC reported Off, or with no BMC the parent reported the VM shut off, or the agent and
  the address went silent (the line says "inferred"); 1 – failed; 6 – the BMC forced the power off (fault);
  7 – the node was asked to stop but its final state is not confirmed (no BMC driver, and the host
  was still up or not observable when the wait ran out). Treat 7 as "not known to be off".

`hps-bmc`
: 4 – target unreachable; 5 – not supported by this device.

`hps-workload drain`
: 0 – drained, ready for reboot (also when no guest was running: `--json`
  `outcome` is `nothing-to-do`); 5 – guests still running, NOT ready for
  reboot; 3 – refused
  (a node VM without `--include-nodes`, or a workload record that cannot be
  read).

`hps-workload undrain`
: 0 – done, or the host was not drained; 5 – some guests not brought back,
  kept in the record.

`hps-workload move`
: 0 – moved (or the plan, with `--dry-run`); 3 – refused, nothing changed (also an
  old host that does not answer); 1 – a step failed part way, the message says in
  what state the workload is.

`hps-log attention`
: 0 – nothing needs attention; 10 – attention; 11 – the events could not be read
  (no `events.log`, an empty one, an unreadable one, or no event line in the window).

`hps-ips-check`
: 1 – any FAIL; WARNs do not fail.

`hps-op`
: The tool's own code when the call ran (any value, passed through); 2 for usage or a
  refused credential file; 70 when the call itself failed (the client could not run or
  reach the API, or the token was refused: the tool did not run or its outcome is
  unknown); 71 when the API answered with no result for the tool (no result in the reply,
  or no usable exit status). A tool that exits 70 or 71 itself is passed through and looks
  the same; `--json` shows the reply.

A refusal is a policy answer and changes nothing. Typical ones: `assign` on a host
that is not held, `repin` on a host that is held, `forget` on a host with a
pool, `define` over an existing definition, a disk with a signature without
`--wipe`, a pin another host still uses.

## Logs and the issue register

- `hps-log attention` answers "is anything wrong" in a few lines; `hps-log
  events` shows what happened (including each `hps-workload` result, `set-class`,
  `drain` and `undrain`); `hps-log audit` shows who called what;
  `hps-log host <host>` reads what a host sent to the IPS; `hps-log ips` reads
  the IPS's own lines; `hps-log dns --outside` shows the names asked that the
  cluster does not serve.
- `hps-metrics last <host>` shows the latest check results.
- A guest paused by a disk I/O error shows in `hps-log attention` as a workload
  `paused` line (subject `<workload>/<vm>`) and in `hps-issues list` as a
  `guest-paused` issue, until the healer resumes it (`resumed`).
- `hps-issues list` shows what is unresolved; `hps-issues show <id>` shows the
  trail.
- Workload tools log every node call, its exit status and every refusal to
  stderr and to syslog (tag `hps`).
- Operator calls through `hps-op` log two lines with the tag `ips-admin`: the
  tool and arguments, then its exit status. The input is never logged.

A flag a verb does not implement is refused, not ignored. Every `hps-onboard` verb
that does not take `--dry-run` or `--force` (or an option meant for another verb)
answers `hps-onboard $VERB: --dry-run is not supported by this verb; nothing was
changed` and exits 2 before it reads or writes anything. `hps-pins` and
`hps-cluster-config` do the same. So `--dry-run` on a verb that writes is never
silently a real run.

# What needs a node image and what works at once

Works at once on the IPS, with no node involved
: `hps-issues`, `hps-log`, `hps-metrics` (reads of what the IPS holds),
  `hps-pins`, `hps-cluster-config`, `hps-operator`, `hps-ips-check`,
  `hps-onboard` (list, show, assign, forget, prune-agents),
  `hps-workload` define, show-definition, set-class, list and images, and
  every `--dry-run`.

Needs a booted, paired node
: `hps-node`, `hps-storage` and the `hps-workload` verbs that act
  on VMs (create, start, stop, suspend, resume, resume-paused, drain, undrain, destroy,
  status, grow-disk, console) call node scripts through the IPS's dispatcher. `hps-node net-up`
  needs a NixOS host.

Needs a node image or a reboot
: `hps-onboard repin` points a host at another pin. `hps-onboard set-key`
  `boot_bridge` is read at boot. `hps-onboard reaudit` takes effect at the
  node's next boot.

Needs a node image (the paused-guest path)
: `check_vms` reporting paused guests, `vm-resume`, the `PAUSED` line of
  `vm-status`, `vm-stop` refusing a paused guest and the allowlist entry take
  effect at a node's next boot of the new image. Until then that node reports no
  paused guest ("cannot tell", not "none paused"), though `hps-workload
  resume-paused` and the healer are ready on the IPS.

Needs a BMC driver
: `hps-bmc` actions, and the power-state confirmation in `hps-node power-off`.

# Further reading

- `docs/FEATURES.md` – what HPS does and the status of each feature.
- `docs/DEVELOPER.md` – working on the tree: tests, the gate, node scripts,
  generated files.
- `docs/IMPLEMENTOR.md` – what to provide and decide to install HPS.
- `docs/OPERATOR.md` – operator access, credentials and the API.
- `docs/TENANTS.md` – the HPS and tenant contract, the owner label, tenant credentials, `hps-tenant`, the allocation and the capacity report.
- `docs/OPERATOR.md` – operator access, credentials and the API.
- `docs/WORKLOADS.md` – the definition, limits, suspend and resume, workload
  classes, drain and undrain.
- `docs/CLUSTER-CONFIG.md`, `docs/STORAGE-FAULTS.md`, `docs/ISSUES.md`,
  `docs/LOGGING.md`, `docs/MONITORING.md`, `docs/BMC.md`,
  `docs/IPS-CHECK.md`.
