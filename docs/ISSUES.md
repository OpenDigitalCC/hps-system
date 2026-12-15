# Issue register

The IPS keeps a register of the problems it has seen that have to be
addressed: a lost mirror leg, a lost or returned ZFS pool disk, a storage path
or a host that stops answering, a guest the hypervisor paused on a disk
I/O error. Each problem is an issue with a trail of
what happened to it. The IPS fixes what it can by itself and leaves the trail;
what it cannot fix stays open for a human. Nothing is deleted: a resolved issue
is history.

## What runs where

- On each node: whatever notices a problem logs a marker line to syslog,
  which reaches the IPS like every other line (docs/LOGGING.md). The mdadm
  monitor logs, with `logger -t hps-issue`:

      HPS-ISSUE open kind=mirror-leg host=<short host> mirror=<name> component=<dev or -> event=<Fail|FailSpare|DegradedArray> [leg=<iqn>@<ip>:3260]
      HPS-ISSUE resolve kind=mirror-leg host=<short host> mirror=<name> event=<RebuildFinished|RecoveryFinished|SpareActive>

  `DegradedArray` carries `component=-` (mdadm names none); `leg=` is
  optional and last; the resolve is only logged once the array is no longer
  degraded (in practice `RebuildFinished`). A `grow-disk` of a mirrored disk opens nothing: the resync of the new region keeps both legs active members, so there is no `Fail`, `FailSpare` or `DegradedArray` event, and the progress events and `RebuildStarted` write no marker (its `RebuildFinished` only resolves, a no-op when no issue is open). Markers come from mdadm events on
  assembled arrays only: a workload stop (the array stopped, then its iSCSI
  sessions logged out) logs none.

- Storage hosts run no ZED, so nothing on the node reports a pool disk: the
  IPS reads the kernel's `zio pool=<p> vdev=/dev/disk/by-id/<disk>-partN
  error=...` lines and hps-monitor's `zpool` check (rules below).

- On the IPS: `bin/hps-issue-watch`, supervisor program
  `program:hps-issue-watch` running `hps-issue-watch loop` as root. It follows
  every node's log files and the IPS's own `ips/hps/` file (hps-monitor's
  results), opens and resolves issues by the trigger rules, and heals
  mirror-leg, zfs-vdev and guest-paused issues, and (HPS::GuestWatch) opens and resolves
  guest-not-running issues from hps-monitor's `vms` samples (hps-monitor itself opens and resolves
  `host-vm-paused`, below). Its own lines go to syslog (tag `hps`) as
  `hps-issue: opened <id> <key>`, `hps-issue: resolved <id> by <...>` and
  `hps-issue: heal <id> <outcome>: <detail>`; supervisor's copy of its output
  is filed under `ips/hps-issue-watch/`.
- `bin/hps-issues`: list, show, and file, resolve or annotate an issue by
  hand. An ips-admin tool (docs/OPERATOR.md): every verb works through `hps-op`.

## The register

One JSON file per issue: `<config>/clusters/<cluster>/issues/<id>.json` (the
active cluster), written through a temporary file and a rename under an
exclusive `flock` on `issues/.lock`. The id is `<YYYYMMDD>-<seq>` (UTC day,
sequence from 001 each day).

| Field | Meaning |
| --- | --- |
| `id` | `20261112-001` |
| `key` | `<kind>:<value>:<value>...`, the values of the kind's key fields in order, e.g. `mirror-leg:tch-002:probe-tch-002-root` |
| `kind` | `mirror-leg`, `storage-path`, `zfs-vdev`, `zfs-pool`, `guest-paused`, `host-vm-paused`, `guest-nic-off-bridge`, `guest-not-running`, `unreachable`, `pair-failed`, `disk-usage`, `ips-check`, `pool-no-redundancy`, `ips-takeover`, `ips-lone-no-router`, `ips-met`, `ips-moved`, `ips-move-frozen`, `warm-not-ready`, `state-lag`, `state-setaside`, or any kind a marker names |
| `severity` | `warning` or `urgent` |
| `state` | `open`, `healing`, `needs-human`, `resolved` |
| `opened_at`, `resolved_at` | ISO UTC; `resolved_at` is null until resolved |
| `opened_by` | who opened it (`hps-workload autostart`, `hps-guestwatch`, `operator <who>` for `hps-issues open`); absent on an issue opened by a caller that gave none. A repeat sighting keeps the first opener. `hps-issues show` prints it after the opened time |
| `summary` | one line (the kind and fields, or the operator's text) |
| `fields` | every field of the report (`host` as its short name): `mirror`, `component`, `event`, `leg`, ... |
| `seen`, `last_seen_at` | how often it was reported, and when last |
| `previous` | the id of the resolved issue of the same key, on a re-occurrence |
| `heal` | the healer's `attempts`, `next_at` (epoch), `last_at`, `last_result`, `last_action` (the last heal action that worked) |
| `resolution` | on a resolved issue: `{at, by, action, result}`, below |
| `urgent_at` | (rules with `urgent_after=S`) the epoch from which the issue, still unresolved, is made urgent |
| `trail` | append-only list of `{at, event, detail}` |

Trail events: `opened`, `reoccurred`, `seen`, `escalated`, `heal` (an attempt
and the node's result line), `check` (a status check), `healing`, `open` (back
to open after a failed heal), `needs-human`, `retry` (`retry by operator <who>`, or `storage <ip> back`, below), `note`, `resolved` (by the log
line, `mirror-status clean`, `zpool status: ...`, or the operator). An entry equal to the one
before it (same event and detail) counts up (`count`, `last_at`) instead of
adding a line; repeats of an open are kept for the first 5 and then only
counted in `seen`; past 300 entries the last entry counts what was not kept.

Every resolved issue carries a `resolution`: what fixed it and the evidence
that it is fixed, so a record reads issue, then resolution.

| Key | Meaning |
| --- | --- |
| `at` | when it resolved (the `resolved_at`) |
| `by` | `healer`, `operator <who>`, `log` (a node's line or marker) `monitor` (an hps-monitor line, a `from=ips` rule) `dhcp-guard` (hps-dhcp-guard, docs/DHCP-GUARD.md), or `healer` and `monitor` for `guest-not-running` (below) |
| `action` | what fixed it: the healer's last action that worked (`heal.last_action`), even when the resolve comes later from a check, a marker or the monitor; an operator's `--by` text; `-` when nothing was done |
| `result` | the evidence: the healer's check, the resolving line (tag and message), an operator's `--by` text |

Examples:

- healer, mirror-leg: action `mirror-rejoin probe-tch-001-root --leg iscsi:10.113.1.11:... (re-add from bitmap)`, result `mirror-status clean`;
- healer, zfs-vdev: action `zpool online s1 virtio-s1-sch-001-d3; zpool clear`, result `virtio-s1-sch-001-d3 ONLINE, resilver finished` (`..., no resilver running` when none was seen); the zfs-pool issue it resolves names the same action, result `pool s1 ONLINE (zfs-vdev <id> healed)`;
- log: action `-`, result `iscsid: iscsid: connection2:0 is operational after recovery (9 attempts)`;
- operator: by `operator <who>`, action and result the `--by` text.

The syslog line says both: `hps-issue: resolved <id> by <trail text>; issue:
<key>: <summary>; resolution by <by>: <action>; result: <result>`. Issues
resolved before resolutions were recorded have none (`-` in `list` and `show`).

Rules:

- an open for a key that has an unresolved issue adds to that issue (`seen`),
  never a new one; an urgent report makes it urgent;
- an open after the key's issue was resolved is a new issue with `previous`;
- resolve applies to an issue in any unresolved state (a human fixed it, or the
  node reports it fixed);
- nothing secret is stored: a summary, note or `--by` text that looks like a
  secret (the `hps-log` rule, HPS::Log `is_secret`) is refused, a log line that
  does is stored as `[redacted]`, and a field that does refuses the report.

## Triggers: lib/hps-issue-rules.conf

Plain text, read once when `hps-issue-watch` starts (restart it to apply a
change; `hps-issue-watch check-rules` checks the file). The marker is the
primary mechanism: any `HPS-ISSUE open|resolve kind=<kind> k=v ...` line works
for any kind. A `marker` rule declares the key fields and default severity of
a kind; a kind without one is keyed by host alone, severity warning; a marker's
own `severity=urgent|warning` wins. Raw-line rules catch what nodes do not
report themselves: a Perl regex on `<tag>: <message>`, its named captures plus
`host` are the fields. Options, between the key fields and the regex:

- `after=N/S` (open): opens only at the Nth match of a key within S seconds;
- `each=1` (open or resolve): the rule acts on every match in the line, not the
  first only; the fields captured by an earlier match of the line carry on to the
  next (a host named at the start of a monitor line, a guest per match; an
  alternative `(?!\A)\G` continues where the last match ended);
- `urgent_after=S` (open): a new issue records `urgent_at`; still unresolved S
  seconds after it opened, the watcher makes it urgent (once; checked every
  30 s);
- `settle=S` (resolve): the resolve waits S seconds, and an open of the same key
  in that time cancels it (for lines that end and begin again at once);
- `from=ips`: the rule reads the IPS's own `ips/hps/<date>.log` (hps-monitor's
  results), and only it. Node lines go through the other rules and the
  markers; the IPS's lines through the `from=ips` rules only, never a marker.

Only this cluster's hosts count: a line whose host (a captured `host`, else the
line's, short) is neither the IPS itself nor a host of the registry sending
from one of its own addresses (its `IP` or an address its audit recorded, as
`hps-log` reads them) opens and resolves nothing. An IPS can receive another
cluster's forwarded syslog (the lab IPS gets s1's: s1's IPS is the sender, and
s1's host names may even be names of this cluster). The first such line of a
host is logged (`hps-issue: ignoring lines of host ...`), then once an hour.

Shipped:

| Rule | Opens / resolves |
| --- | --- |
| `marker mirror-leg warning host,mirror` | the mdadm monitor's markers, keyed by host and mirror name |
| `iscsid: ... connect to <portal> failed`, 3 times in 300 s | open `storage-path` keyed by host (warning) |
| `iscsid: [iscsid: ]connectionN:M is operational after recovery`, `ConnectionN:M to [...] through [...] is operational now` | resolve `storage-path` of that host |
| `kernel: zio pool=<p> vdev=/dev/disk/by-id/<disk>[-partN] error=...` | open `zfs-vdev` keyed by host, pool and `vdev` (the by-id name as `zpool status` shows it: `-partN` taken off), warning; healed below |
| (`from=ips`) `hps-monitor: host=<h> check=zpool state=WARNING ... <pool>=DEGRADED` | open `zfs-pool` keyed by host and pool, warning |
| (`from=ips`) `... state=CRITICAL ... <pool>=FAULTED\|UNAVAIL\|OFFLINE\|REMOVED\|SUSPENDED` | open `zfs-pool`, urgent |
| (`from=ips`) `... check=zpool state=OK ZPOOL OK - n pools: <pool>=ONLINE` | resolve `zfs-pool` of that host and the first pool listed (an HPS storage host has one pool) |
| `marker pool-no-redundancy warning host,pool` | the kind `hps-storage <host> pool-detach` opens itself on the IPS, keyed by host and pool, warning: a pool that was a mirror runs on one disk. No log line opens it and nothing heals it. `pool-attach` of that pool, or destroying it, resolves it (`docs/STORAGE-FAULTS.md`, "One disk out of a mirrored pool") |
| `hps-node power-off` (no log line) | opens `power-off-not-done` keyed by host, urgent, when the BMC accepted a force-off but still reads on after `bmc_power_settle_seconds`: the host may still be running and nothing else says so. Nothing heals it; resolve it once the host is dealt with |
| `marker ips-takeover warning host,from` | the float daemon of a layer host (`hps-ips-float`, whose journal the layer's log forward sends) logs `HPS-ISSUE open kind=ips-takeover host=<new active host> from=<old active host or -> generation_from=<n> generation_to=<n> seconds=<n> severity=warning` when a warm instance has taken over and is active (`docs/BOOTSTRAP.md`, "The floating boot server"): who took over, from whom, both generations and the seconds from the last beacon of the old one. Keyed by host and `from`, warning. Nothing resolves it; resolve it once read |
| `marker ips-lone-no-router warning host` | the same daemon logs `HPS-ISSUE open kind=ips-lone-no-router host=<host> severity=warning` when a host that heard no other instance started alone after `ips_lone_wait_seconds` because the cluster has no `network_upstream_router`, and `HPS-ISSUE resolve kind=ips-lone-no-router host=<host>` when it hears another instance later. Keyed by host, warning |
| `marker ips-met warning host,archive` | the same daemon logs `HPS-ISSUE open kind=ips-met host=<this host> with=<the winner's host or -> how=<meeting\|returning> generation_own=<n> generation_with=<n> archive=<path> severity=warning` when it has moved its `srv/` to an archive: after it lost a meeting of two active instances (`how=meeting`; with `ips_meeting_rule=person` the instance also stays held), or because a host that was active came back and the replica it received was not its `srv/` (`how=returning`). `archive` is the path of the archive; `<archive>.diff` names, by path only, the files of the state set that exist only in the archive, only in the replica or differ, and is written when the winner's replica has arrived. Keyed by host and archive, warning. Nothing resolves it; resolve it once read (`docs/STATE.md`, "After a split") |
| `state-setaside` | `hps-state replica-setaside HOST --apply` opens it (the boot server's own program, not a log marker) when it has moved the replica of a layer host that was ahead of this boot server into `archive/<time>-gen<N>-setaside` on that host: fields `host`, `archive`, `generation_held`, `generation_own` and `by` (who asked); the summary names the host, both generations and who asked. Keyed by host and archive, warning, as `ips-met` is. A deliberate loss of state, so nothing resolves it; resolve it once read (`docs/STATE.md`, "A replica that is ahead") |
| `marker ips-moved warning host,from` | the float daemon of the layer host that has become active after a planned move (`hps-bootstrap ips-float HOST --move --apply`) logs `HPS-ISSUE open kind=ips-moved host=<new active host> from=<old active host> generation=<n> seconds=<n> severity=warning` (`docs/BOOTSTRAP.md`, "The planned move"): the grant of the move named it, it took over at once and is active; `seconds` runs from the start of its takeover. Keyed by host and `from`, warning. Nothing resolves it; resolve it once read |
| `marker ips-move-frozen warning host` | the same daemon logs `HPS-ISSUE open kind=ips-move-frozen host=<new active host> generation=<n> tries=<n> severity=warning` when the thaw after a planned move did not work in 10 tries, 15 seconds apart: the boot server serves frozen (reason `move`); a person runs `hps-state thaw`. Keyed by host, warning. Nothing resolves it; resolve it once thawed |
| `hps-ips-warm` (no log line) | opens `warm-not-ready` keyed by host, warning, for a target (a paired host of type BSL, not the host the boot server runs on) that has not been ready to take over for more than three times `ips_warm_sync_seconds`: its float report (`hps-bootstrap ips-float HOST`) says ready no, or cannot be read. The detail names what is missing (the code, the image in the store, the resources) and the last error of the pass. Resolved by the next pass that finds the target ready. The time is counted from the first pass that saw the target not ready and is kept in memory, so a restart of the loop (or a new active boot server) starts it again |
| `marker guest-paused warning host,guest` | a node marker of that kind, keyed by host and guest |
| (`from=ips`, `each=1`) `hps-monitor: host=<h> check=vms state=WARNING ... \| ... <vm>_paused_ioerror=1` | open `guest-paused` keyed by host and guest (one per label of the line), warning; the reason is a field. Healed and resolved by state below, never by a rule |
| (`from=ips`, `each=1`) `hps-monitor: host=<h> check=guest_nics state=WARNING ... \| ... <vm>_nic_off=1` | open `guest-nic-off-bridge` keyed by host and guest, warning, urgent after 10 minutes; the summary carries `fix=net-replug`. The same guest's `<vm>_nic_off=0` label resolves it |
| (`from=ips`) `HPS-ALERT ... state=unreachable hps-monitor: host=<h> state=UNREACHABLE ...`, the second within 900 s | open `unreachable` keyed by host, warning |
| (`from=ips`) `hps-monitor: host=<h> checks=<n> worst=...` (the summary line of a host that answered), or `HPS-EVENT ... state=stopped hps-monitor: host=<h> state=STOPPED ...`, or `HPS-EVENT ... state=not-monitored hps-monitor: host=<h> state=NOT_MONITORED ...` (the host answered that it has no nagios-check) | resolve `unreachable` of that host; the summary line also resolves `pair-failed` |
| (`from=ips`) `HPS-ALERT ... state=pair-failed hps-monitor: host=<h> state=PAIR_FAILED ...` | open `pair-failed` keyed by host, urgent |
| (`from=ips`) `hps-monitor: host=<h> check=disk_<name> state=WARNING` / `CRITICAL` (not `disk_root`) | open `disk-usage` keyed by host and `check`, warning / urgent |
| (`from=ips`) `... check=disk_<name> state=OK` | resolve `disk-usage` of that host and check |
| (`from=ips`) `hps-monitor: host=<ips> check=ipscheck_<name> state=CRITICAL` | open `ips-check` keyed by host and `check`, urgent (a FAIL of `hps-ips-check`) |
| (`from=ips`) `... check=ipscheck_run state=UNKNOWN` | open `ips-check` for `ipscheck_run`, warning (the self-check gave no result) |
| (`from=ips`) `... check=ipscheck_<name> state=OK` or `WARNING` | resolve `ips-check` of that host and check |

The kernel's `md/raid1:mdN: Disk failure on <dev>` is not a rule: the mdadm
monitor's marker reports the same failure by mirror name, and an issue keyed by
the kernel name only duplicated it (s1 drill, 2026-11-12). A zio flood (one line
per failed I/O) adds to one issue per key (`seen`).

The kind `om3-hb` is retired (OpenSVC left the design,
`docs/adr/0012-opensvc-leaves-the-design.md`). No rule opens it. An `om3-hb` issue that an older boot
server left open is resolved by the healer's next tick, with the resolution `by` healer, `action`
`retired kind om3-hb` and a `result` that says why; a resolved one is left as it is. A node that has
not yet rebooted into a new image still logs om3 lines; no rule reads them.

## Resolving by state

A rule that resolves on an "end" line depends on the node printing it. `storage-path` (iscsid failed / operational) has no
state reader on the node that is a reliable peer of that log line, so it keeps
the end line only (a storage-path issue that resolves still makes its mirror-leg
issues due at once, below); `zfs-pool` resolves by state already (hps-monitor's
OK line, or its last vdev healed); `mirror-leg` and `zfs-vdev` are healed by
reading state (`mirror-status`, `storage-vdev-online`).

## Host states and disk checks: unreachable, pair-failed, disk-usage

hps-monitor's own results (`docs/MONITORING.md`) open three more kinds, from the
IPS's `ips/hps/` file only, none healed (a human or the node's own recovery
ends them):

`unreachable`
:   A host that does not answer is logged once when it first fails and then once
    every 600 s. The second line within 900 s opens the issue (warning, keyed by
    host): the host has been down about ten minutes, so a reboot or a pairing
    (60 to 120 s) opens nothing. It resolves when the host answers (its summary
    line `checks=<n> worst=...` is logged for every host that does) and when the
    host is logged STOPPED. A host that is a VM of a workload `hps-workload stop`
    or `suspend` stopped is not called and is not unreachable, so it opens
    nothing. A node switched off with `hps-node power-off` carries the host key
    `powered_off_at`: it is not called, it is logged STOPPED ("powered off on
    purpose"), so it opens nothing and an open issue is resolved. The key is
    removed when the node next network-boots or pairs. A node powered off by hand
    is unreachable like any other.

`pair-failed`
:   The IPS gave a node up after the last allowed reboot (registry
    `pair_failed_at`). The first line opens it (urgent, keyed by host). Such a
    node is not a check target, so the first summary line of that host, after it
    has been fixed and has paired, resolves it.

`disk-usage`
:   A `disk_<mount slug>` or `disk_other` check of a node, or the IPS's own
    `disk_resources` or `disk_log`, at WARNING (80% used by default, cluster key
    `monitor_disk_warn_pct`) opens a warning issue keyed by host and `check`;
    CRITICAL (90%, `monitor_disk_crit_pct`) makes it urgent; the check back at OK
    resolves it. `disk_root` (the RAM root of a netbooted node), `zpool_cap` (pool
    capacity) and the checks that are UNKNOWN are not rules.

`ips-check`
:   A FAIL of the boot server's own self-check (`bin/hps-ips-check`, `docs/IPS-CHECK.md`). `hps-monitor`
    runs the self-check every `monitor_ips_check_interval_seconds` (default 600; 0 turns it off) and logs
    each result as a check of the IPS host (`host=ips.<domain> check=ipscheck_<name>`, the name lower-cased,
    other characters `_`: `ipscheck_chrony`, `ipscheck_ctrl_exec_api_health`). A FAIL is CRITICAL and
    opens an urgent issue keyed by host and `check`; the same check on the next run at OK (PASS) or
    WARNING (WARN) resolves it, by monitor. A WARN opens nothing. `ipscheck_run` is the run itself:
    UNKNOWN (exit code, stderr and what was read, bytes and the first 80 characters, in the summary: no JSON, no checks, the program not found) opens a
    warning issue, so a self-check that cannot run is never read as no problems; OK when it ran. The
    self-check's own `disk resources` and `disk log` results are left out: `disk_resources` and
    `disk_log` of the monitor grade the same filesystems with the same keys and have their `disk-usage`
    issue. The monitor writes no issue itself: while the state is frozen the issue watcher writes none and
    its log lines wait for the thaw, as for every other kind. A check that no longer appears in the
    self-check's result (a name that changed) leaves its issue open for a person to resolve.

## A guest cut off from its bridge: guest-nic-off-bridge

`check_guest_nics` (the monitor check `guest_nics`, on every host that runs guests) reads, for each running
guest, whether the tap of every bridge NIC is a port of its bridge. A guest with a tap off its bridge runs
and is cut off; nothing else shows it. The check is WARNING and its text names the guest, the tap, the bridge
and the repair: `GUEST_NICS WARNING - 1 NIC off its bridge: web vnet3 br-prov; repair: hps-node net-replug
sch-001`. The rule above opens one issue per host and guest (`guest-nic-off-bridge:<host>:<guest>`), whose
summary reads `guest-nic-off-bridge fix=net-replug guest=<guest> host=<host>`. It is repaired by
`hps-node net-replug <host>` (`docs/OPERATOR.md`, "A guest cut off from its bridge"), not healed by the
healer. The next tick that shows the guest on its bridge resolves it. A guest that is stopped has no label any
more: its issue is resolved by hand, except that `hps-workload destroy` (with or without `--forget`) resolves the
unresolved `guest-nic-off-bridge`, `guest-paused` and `guest-not-running` issues of the guests it destroyed, with
the text "guest <vm> of workload <name> was destroyed".

## A paused guest: guest-paused

`check_vms` (`docs/MONITORING.md`) is WARNING while the hypervisor holds a guest
paused by a disk I/O error (the `vm_disk_error_policy` `stop` default pauses it
rather than hand it EIO), and names it as a perfdata label
`<vm>_paused_ioerror=1`. The rule above opens one `guest-paused` issue per
guest, fields `host`, `guest`, `reason` and, once the healer finds the guest in
a workload record, `workload`. A guest an operator paused is not reported (the
check stays OK). A node on an image without the figure prints nothing, so no
issue opens for it: that is "cannot tell", and no rule resolves an issue because
a line stopped naming the guest. The healer decides by asking the node
(`HPS::GuestHeal`, `docs/STORAGE-FAULTS.md`):

1. Records first. The host must be known; the workload record that has the VM on
   that host (if any) must not record the VM or the workload `stopped` or
   `suspended` (needs-human: a guest meant to be down is never resumed); a record
   that cannot be read, or an unreadable drain mark, is `unreadable` (an event
   line, no try spent, looked at again in a minute); a host with the host key
   `drain` waits.
2. `vm-status <guest>` on the host: running resolves it (`by vm-status: <guest>
   running`); shut off or not defined resolves it too; paused with the reason
   `ioerror` goes on; paused for another reason, with no reason line (an older
   node image) or in any other state is needs-human, never resumed.
3. A `mirror-leg` or `storage-path` issue of the same host that is open or
   healing goes first: the guest waits (no try spent) for up to 10 minutes from
   its own opening, then tries anyway, because the node checks the disks itself.
4. `vm-resume <guest>`: exit 0 is `healing`, checked 30 s later; running resolves
   it (action `vm-resume <guest>`, result `vm-status: <guest> running after
   vm-resume`), paused again is a failed attempt. Exit 3 `REFUSED disk <reason>`,
   exit 1 and a node that does not answer are failed attempts (the backoff 60 s,
   2 min, 5 min, 15 min); `REFUSED operator-paused` is needs-human; exit 4
   (not defined) resolves it. After 6 failed attempts the issue is needs-human
   and urgent with the last refusal in its trail (`hps-issues retry <id>` starts
   again).
5. `REFUSED broken-mirror` (the kernel marks a raid1 that lost every leg broken;
   it fails writes until assembled again): the same attempt runs `vm-reassemble
   <guest>`, which powers the guest off, assembles the mirror from its recorded
   legs and starts the guest (`docs/STORAGE-FAULTS.md` "A broken mirror"). Exit 0
   is `healing`, checked 30 s later (action `vm-reassemble <guest>`); exit 3 (a
   leg missing, nothing changed) is a failed attempt; any other exit is
   needs-human at once, because the guest may be off.

A host VM of a layer host is not a workload guest. `check_vms` lists every libvirt
domain of the layer host, so a paused host VM appears in the same figure; the
issue watcher opens no `guest-paused` issue when the guest is a host VM recorded
for that host (host and name both match; a registry read, no node call), and
`host-vm-paused` (below) is its only issue. An issue already open for one is
left alone by the healer: no node call, no attempt counted, one trail note
(`tch-3 is a host VM of base-001, not a workload guest: left to host-vm-paused
(hps-bootstrap host-vm-resume base-001 tch-3 --apply)`), a look every 15 minutes,
and no escalation. A guest that only shares its name with a host VM of another
host is healed as above.

Event lines: kind `workload`, subject `<workload>/<vm>` (`<host>/<vm>` without a
workload), state `paused` while the issue is unresolved (repeated every 50
minutes), `resumed` or `stopped` when it resolves, `unreadable` when the state
cannot be read (`docs/LOGGING.md`). An issue resolved by hand is closed in the
event view too.

## A paused host VM: host-vm-paused

A host VM of a layer host (`hps-bootstrap host-vm-add`, `docs/BOOTSTRAP.md` "Host VMs") that libvirt has paused is a cluster host that has stopped
answering, and the boot server shows only `unreachable:<cluster host>`. Kind `host-vm-paused`, warning (as `guest-paused`), key `host` and `vm`
(`host-vm-paused:<layer host>:<vm>`), fields:

`host`
:   The layer host that runs the VM, e.g. `base-001`.

`vm`
:   The host VM's name on that host, e.g. `tch-3`.

`reason`
:   The token of `host-vm-list` (`ioerror`, `user`, ...), `unknown` when the line has none.

`node`
:   The cluster host the VM is, e.g. `tch-003`: the registry HOSTNAME of the `registry_mac` in the VM's record. Absent when no registered host has that MAC.

The summary names what to do: `host VM tch-3 on layer host base-001 is paused (ioerror), so cluster host tch-003 is down; read the reason and the QEMU
log with hps-bootstrap host-vm-list base-001, resume it with hps-bootstrap host-vm-resume base-001 tch-3 --apply, or stop and start it`.

`hps-monitor` carries the check (`HPS::HostVmWatch`), so no daemon, timer or unit is added. In a run of every host (every `monitor_interval_seconds`,
default 60) the child that calls a layer host with host VMs recorded for `nagios-check` makes one more call, `host-vm-status`, when `nagios-check` was
answered (an answer of "not permitted" counts). A layer host that does not answer, or whose `host-vm-status` fails, is not judged in that run: no issue
opens for it and none resolves, and its silence is the `unreachable` issue's business. A host with no host VMs recorded is not asked. The call is bounded
at 30 s inside the child, beside the calls to the other hosts. A `HOST-VM` line with `vm=paused` opens the issue, or counts a sighting on the open one;
any other state of the VM in an answer of the layer host (`running`, `shut_off`, `crashed`, `not_defined`) resolves it (`by monitor: hps-monitor
host-vm-status`, the result names the state), so a person who stops a paused host VM and leaves it off has no stale issue (the `unreachable` issue covers
the cluster host that is down); so does a registry that no longer records the host VM (removed, or the host no longer a layer host). Such a state
opens nothing. A layer host that does not answer, or a report cut short, changes nothing. Nothing resumes the VM: the issue is for a person
(`docs/BOOTSTRAP.md` "A paused host VM"). The `guest-paused` healer leaves host VMs alone for the same reason: `vm-resume` on the layer host is the workload
guest's path and does not know a host VM's disks, so a host VM is never opened as `guest-paused` and never resumed by the healer ("A paused guest", above). While the state is frozen the issue cannot be written; the monitor says so once an hour and goes on.

## A guest that is not running: guest-not-running

A guest the workload records say is `running` that its compute host does not run
is an outage nothing else shows: a node runs from RAM, so after its restart every
guest is shut off while the record stays `running` (a guest stayed off for
days unnoticed). Kind `guest-not-running`, warning, key `workload` and `vm`, fields
`workload`, `vm` and `host`. Two things open it and one issue serves both, so a
guest has at most one:

- `hps-workload autostart` (`docs/WORKLOADS.md` "Guests after a host restart"),
  when it could not start the guest: the summary names the workload, the VM, the
  host and the failure (`workload $WL VM $VM on $NODE is recorded running but could
  not be started after the host restart: <failure>`), the trail the verb that failed and
  why.
- The guest watch (`HPS::GuestWatch`, run by `hps-issue-watch` every 60 s, with
  the healer: `--no-heal` stops it), whatever the cluster key
  `workload_autostart` says, so with `off` the state is still reported. It reads
  the newest `vms` sample of every reachable host (hps-monitor, `docs/MONITORING.md`;
  no node call of its own). `check_vms` lists the running guests of a host and, apart,
  the paused ones; a guest recorded running and in neither is shut off or no longer
  defined. The summary is `workload $WL VM $VM on $NODE is recorded running but is
  shut off (or not defined) there; start it with hps-workload start $WL --vm $VM`.
  Its trail says since when the guest was missing.

The watch judges a guest only when the host is reachable and its newest complete
run has a `vms` check that is whole (not cut short by syslog) and lists fewer
than 64 guests (a longer list could hide one); the sample is not older than 15
minutes and not older than the guest's recorded start; the host does not carry
the host key `drain`; and the guest has been missing from samples at least 5
minutes apart (a restarted host has no guest running for the minutes autostart
needs). A paused guest is left to `guest-paused`. The count of the 5 minutes is
kept in the watcher's memory: a restart of `hps-issue-watch` begins it again, it
never opens an issue early.

Resolved when the guest is seen running: a later `autostart` starts it or finds it
running (resolution by `healer`, action `hps-workload autostart <host>: start <workload> --vm <vm>`),
or the watch finds it in the `vms` sample (by `monitor`, action `hps-guestwatch`,
result `listed by the vms sample of <epoch>`); also when the record no longer says
`running` (stopped or suspended on purpose, destroyed: by `monitor`, result `the
record says <state> now, not running`). It is not healed by the IPS: `autostart`
is the heal, once, at the host's return; a guest that is still off after that
needs a human (`hps-workload report <workload>` says why it will not start).

## Following the logs

The watcher reads the newest `<log>/<sender ip>/<YYYY-MM-DD>.log` of every
sender, and `<log>/ips/hps/<YYYY-MM-DD>.log` (the IPS's own hps lines, for the
`from=ips` rules; nothing else under `ips/`), every 2 s, from a byte offset, complete lines only, at most
4 MiB per file per poll. The offsets are saved after each poll that read
something in `issues/.watch-state.json`.

- First start, or a state file older than 300 s: every file is followed from
  its current end. Nothing logged before is read, so a restart never replays
  old problems as new issues. The trade-off: a problem reported while the
  watcher was down for more than 5 minutes is not caught until it is reported
  again (the mdadm monitor reports once per event; `hps-issues open` files it
  by hand).
- A state file at most 300 s old is resumed: the lines written while the
  watcher restarted are read, so a supervisor restart misses nothing.
- A sender directory or day file that appears after the start is new: read
  from its beginning. At a day roll the rest of the old file is read, then the
  new one; a line rsyslog writes into the old file after that is not read.
- A file that shrank is read again from its start.

## Healing

The healer runs in the watcher's loop after each poll (one process, one place
that writes the schedule; a heal of a few node calls delays the next poll by
that long, and lines are only read later, never lost). For each `open` or
`healing` mirror-leg, zfs-vdev (below) or guest-paused ("A paused guest", above) issue whose `heal.next_at` has come, through
`scripts/hps-run.sh` (HPS::Storage's runner, as HPS::Workload).

mirror-leg issues:

1. `mirror-status <mirror>` on the issue's host (with no `mirror` field: plain
   `mirror-status`, and every mirror neither `clean` nor `absent` is handled):
   `clean` resolves the issue (`by mirror-status clean`); `resyncing` keeps it
   `healing`; `absent` (not assembled: the VM is stopped) is a failed attempt;
   exit 3 (no such mirror there) is `needs-human`.
2. `degraded`: the workload record (cluster key `workload_<name>`) with a VM on
   that host whose disk is `/dev/md/<mirror>` gives the leg specs (none:
   `needs-human`). The legs to bring back are those `mirror-status` does not
   list as active members (a device on no mdadm line but a faulty or removed
   one); of them, the one the marker named (`leg=<iqn>@<portal>`) when it is
   one. An active member is never rejoined (a no-op that left the mirror
   degraded: s1 drill); no leg to bring back is a failed attempt.
   `mirror-rejoin <mirror> --leg <spec>` for each: all exit 0 is `healing`
   (resync from the bitmap; checked again 30 s later until clean); exit 3 with
   a `DIVERGED` line is `needs-human` and urgent, never retried; anything else,
   another exit 3 refusal included (`UNREADABLE ...: no md superblock` while the
   leg's target is down), is a failed attempt and retried.

zfs-vdev issues, through `storage-vdev-online <pool> <vdev>` on the issue's host
(its last lines `POOL <pool> <health>` and `VDEV <pool> <vdev> <state>
resilver=<yes|no>`):

- exit 0, `ONLINE`, `resilver=no`: resolved `by zpool status: <vdev> ONLINE, no
  resilver`. When the `POOL` line says `ONLINE` and no other zfs-vdev issue of
  that host and pool is unresolved, the `zfs-pool` issue of that host and pool
  is resolved too (`zpool status: pool <p> ONLINE`);
- exit 0, `ONLINE`, `resilver=yes`: `healing`, checked again 30 s later (a check
  onlines nothing: the vdev is ONLINE);
- exit 3 with `not present`: the disk is still away; a failed attempt;
- any other exit 3 (no such vdev or pool, a state online does not apply to,
  such as DEGRADED): `needs-human`, urgent;
- anything else (the vdev still not ONLINE after `zpool online`, the node not
  answering): a failed attempt.

zfs-pool issues are not healed; they resolve with their last vdev (above) or by
hps-monitor's OK line.

Timing (both kinds): the first attempt 30 s after the healer first sees the issue; after a
failed attempt 60 s, 2 min, 5 min, then every 15 min. Reaching 15 min makes
the issue urgent (once).

Storage back: a mirror-leg issue whose leg's storage host returns does not wait
out its backoff step (s1 drill, issue 20261112-039: sch-002 back about 16:37,
the 5-minute step held the rejoin until 16:41:31). When a `storage-path` issue
that names a portal resolves, or `hps-storage <host> up` (the `storage-up` job
after a storage host pairs) finishes, every `open` or `healing` mirror-leg
issue with a leg on that portal (the marker's `leg=<iqn>@<ip>:<port>`, or a
leg spec `iscsi:<ip>:...` of its workload disk) gets `heal.next_at` = now, its
attempts unchanged, and the trail entry `retry storage <ip> back`; the healer
tries at its next tick (2 s). `needs-human` issues are not touched. Issues that are `resolved` or `needs-human` are never
touched; a human resolves them (`hps-issues resolve <id> --by ...`) or the
node's resolve marker does. An issue filed by hand is healed the same way.

## Reading and filing: hps-issues

    hps-issues list [--all] [--json]
    hps-issues show <id> [--json]
    hps-issues open --kind K --key-field k=v [--key-field k=v]... [--severity urgent|warning] [--summary S|-] [words...]
    hps-issues resolve <id> --by TEXT|- [words...]
    hps-issues resolve --kind K --key-field k=v... --by TEXT|- [words...]
    hps-issues note <id> TEXT|- [words...]
    hps-issues retry <id>

`retry` puts an issue that needs a human (or one open or healing) back to
`open` with its heal backoff reset (no attempts counted, the next attempt at the
healer's next tick), and says so in the trail (`retry by operator <who>`): for
when the cause was fixed, or was transient, and the IPS should heal it after
all. A resolved issue is refused (exit 3): a new report opens a new one.
`list` shows `open`, `healing` and `needs-human` issues; `--all` the resolved
ones too, each as `<summary> → resolved by <by>: <action>`; `--json` is
`{"issues": [<record>...]}`, the form a page can read (with `resolution`).
`show` prints the issue, then its `resolution` block (at, by, action, result),
then the trail.
The text of `open --summary`, `resolve --by` and `note` has two forms:

- tokens: the words after the options, joined to the text with spaces. The
  ips-admin gate passes no space inside one argument, and only plain tokens
  (A-Z a-z 0-9 `_ . , : = @ + -`; a `/` only in an IPv4 CIDR), so this form
  carries a short phrase of those characters;
- input: `-` in place of the text (`--by -`, `--summary -`, `note <id> -`), or
  the text left out of `resolve` and `note`, reads it from standard input: a
  whole sentence with any characters (`/`, quotes, spaces), at most 4096
  bytes, newlines made spaces. One text per call; an empty input is a usage
  error. The secret rule applies to both forms. Through the operator API the
  input is the run's confidential input, the script `hps-issues-input` (only
  `resolve`, `note` and `open`; same options), reached with `hps-op --input`.
  The plain `hps-issues` script has no input (its stdin is /dev/null).

Through the operator API:

    hps-op --cred op.cred hps-issues list
    hps-op --cred op.cred hps-issues resolve 20261112-001 --by replaced the NAS disk
    printf '%s\n' 'operator: peer 5/5 answering, checked by hand' | hps-op --cred op.cred --input hps-issues-input resolve 20261112-001 --by -
    printf '%s\n' 'peer rebooted at 12:03 (cycle)' | hps-op --cred op.cred --input hps-issues-input note 20261112-001 -

Exit: 0 ok, 1 failed, 2 usage, 3 refused (already resolved; retry of a resolved issue), 4 no such issue.
