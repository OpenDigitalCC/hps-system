# ADR 0012: OpenSVC leaves the design

- Status: accepted
- Date: 2026-12-03
- Tags: orchestration, opensvc, monitoring, reliability
- Supersedes: the OpenSVC parts of ADR 0001 (the ctrl-exec part stands)

## Context

ADR 0001 kept OpenSVC (om3) for durable availability management: cluster
membership and heartbeat, placement, and durable VM services. What was built is
smaller. The rule enforced since 2026-11-11 is `orchestrate=no`, one owner node, no
placement and no `monitor_action`; `HPS::Workload` starts and stops guests directly
and never called an object script. What remained of OpenSVC was membership and
heartbeat between nodes, and the readers of that state: the `osvc_hb` monitor
check, the `osvc-status` node script and `hps-osvc status`, the `om3-hb` issue rules
and their state check in the healer, and the node list the boot server gave om3.

The owner's ruling of 2026-12-03: keeping machines alive is an architecture of HPS's
own and applies to any service, not an OpenSVC feature; OpenSVC gives no significant
advantage for the design's needs, and a heartbeat alone does not justify it, because
`hps-monitor` and ctrl-exec already cover what is needed.

## Decision

OpenSVC is out of the design. Nothing of it is carried, delivered, started, read or
documented as a part of HPS.

- The node image and the node bundle carry no om3: no package, no flake input, no
  nix module, no unit, no ports 1215 and 10000, no `osvc-*` node script, no
  allowlist entry for one, no `check_osvc_hb` plugin.
- The boot server delivers nothing at pairing: no `osvc-deliver` job, no
  `osvc_delivered_at` key, no cluster secret or CA for om3, no node list for om3
  (`cmd=cluster_nodes`), no `hps-osvc` and no operator-API entry for it.
- The older Alpine functions (`opensvc-functions.sh`) and the supervisor calls for
  an `opensvc` program are removed, with the cluster keys `osvc_*` and their menu
  step.
- The issue kind `om3-hb`, its rules and its state check are removed. The kind is
  retired: the healer resolves one that an older boot server left open.
- ADR 0001 stays as written, marked as superseded in part. `docs/OPENSVC.md` is
  removed.

What this does not decide: what moves the boot server and keeps it available (the
earlier plan had it as an OpenSVC service). That is open and is its own design.

## What covers a lost node now

- `hps-monitor` asks every paired node once per `monitor_interval_seconds`. A node
  that does not answer is logged `state=UNREACHABLE` (a `warning` event), and again
  while it stays silent. The issue register opens an `unreachable` issue at the
  second such line within 900 s and resolves it on the host's next answered run
  (`docs/ISSUES.md`). `REACHABLE` is logged when it answers again.
- Storage and mirror faults reach the register by their own lines: `storage-path`
  from the iSCSI initiator, `mirror-leg` and `zfs-vdev` from the mdadm and kernel
  lines, `zfs-pool` from the monitor's `zpool` check.

What the om3 heartbeat saw and the boot server's monitor does not:

- A cut between two nodes while both still reach the boot server (a failed
  node-to-node link, a partition that leaves the provisioning network whole). om3
  saw each peer's heartbeat from the peer; the monitor sees each node from the boot
  server only. The effects that matter to a guest on the storage network surface as
  `storage-path` and `mirror-leg` issues, not as a statement that two nodes lost each
  other.
- Speed: om3 marked a peer stale 15 s after its last heartbeat; the monitor needs
  one missed run and a second line for an issue (about one to two intervals).
- A node that is up and answers ctrl-exec while its own network to its peers is
  gone.

No replacement is built for these. A lost boot server is not seen by anything, as
before.

## Mixed state

Nodes keep their image until they reboot, so a new boot server meets old nodes.

- An `osvc_hb` result from an old node is dropped when the monitor reads the reply
  (`%HPS::Monitor::RETIRED_CHECKS`): no log line, no event, no alert.
- An `om3-hb` issue that is open is resolved by the healer's next tick, once, with
  the resolution `by` healer and a result that says why. The om3 log lines of an old
  node match no rule.
- A host record that holds `osvc_delivered_at` pairs as any other and gets no job.
  A job file of kind `osvc-deliver` in the queue is refused with `unknown kind`,
  not run.
- An old node's allowlist still names the `osvc-*` scripts, and the scripts are on
  the node. Nothing calls them. A node that boots the new bundle builds its
  `scripts.conf` from the new allowlist, which names none.
- Registry keys `osvc_*` (cluster) and `osvc_delivered_at` (host) and the keysafe
  secrets `opensvc-cluster` and `opensvc-ca` stay where they are and nothing reads
  them. `apply` refuses an `osvc_*` line in a configuration file as an unknown key.

The operator's cleanup is optional. Reboot the nodes into the new image when
convenient; om3 on an old node keeps running until then and answers nothing. Delete
`osvc_*` lines from saved configuration files. The stored keys and secrets may stay; nothing reads them.

## Consequences

- One agent on a node, not two. About 96 MiB of RAM less on a node that carried om3,
  and two firewall ports fewer.
- The boot server writes nothing at pairing for membership; pairing a new node has
  one job fewer.
- Node-to-node reachability has no reader (above).
- The `iscsi-manager`, `orchestrate=ha` and placement lines of ADR 0001 are not
  built and are not planned.
