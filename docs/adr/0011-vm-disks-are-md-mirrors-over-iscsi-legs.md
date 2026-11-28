# ADR 0011: A VM disk is an md mirror of two legs, and a lost leg is an outage after 15 seconds

- Status: accepted (recorded after the fact; the decision is built)
- Date: 2026-11-28
- Tags: storage, workloads, iscsi, md, reliability

## Context

A workload's VM disks need to survive the loss of one storage host. ADR 0005 sets
the storage role (pools, zvols, iSCSI exports); this decision is how a guest's
disk sits on top of them. The first lab drills showed what a default setup does
when a storage host disappears: open-iscsi queues I/O for 120 s
(`replacement_timeout`) before md sees an error, so a lost leg stalled every guest
on it for about two minutes. Guests and the applications in them handle a failed
or degraded disk; they do not handle I/O that blocks for minutes
(`docs/WORKLOADS.md` "Losing a leg: an outage, not a stall").

## Decision

- A VM disk is an md raid1 mirror of two legs, created by the node script
  `mirror-create` and given to the guest as `/dev/md/<vm>-<disk>`. A leg is a
  local zvol on the compute node or a remote iSCSI LUN exported by a storage
  host; a compute-only node uses two remote legs. At most one leg per disk is
  local, and a disk with one local leg only is the zvol itself, with no mirror
  (`docs/WORKLOADS.md`, the `legs` key).
- The mirror is across storage hosts: each storage host holds one leg on its own
  pool, and a pool of one disk is the normal storage-host shape. The redundancy
  is the mirror, not the pool.
- A storage host that does not answer for 15 seconds is an outage of that leg
  (owner ruling of 12 November). To get there:
  - before each leg login `leg-resolve` writes four values into the iSCSI node
    record: `node.session.timeo.replacement_timeout=15`,
    `node.conn[0].timeo.noop_out_interval=5`, `noop_out_timeout=5` and
    `login_timeout=15`; the compute profile appends the same four to
    `iscsid.conf`;
  - md legs are created with `--failfast`, set on every member at assembly
    through sysfs, and re-added with `--re-add --failfast`, so md fails a leg on
    its first I/O error instead of retrying. md never fails the last working leg.
- The mirror's events are reported as `HPS-ISSUE` markers (`mirror-leg`), and the
  IPS heals a degraded mirror by re-adding the leg from the write-intent bitmap
  (ADR 0010).

## Consequences

- A lost storage host is seen by the guest as a degraded disk once the NOP-Out
  ping has noticed the dead connection (about 10 s) and the 15 s replacement
  timeout has passed, not as a stalled one for two minutes.
- Failfast makes md fail a leg on a first error, so a transient error costs a
  rejoin and a resync from the bitmap; the healer does the rejoin.
- Stopping a storage host before the compute hosts that consume its legs takes the
  legs from under live mirrors; the stop order is consumers first
  (`docs/WORKLOADS.md`).
- A different shape (one remote leg, an erasure-coded pool, a clustered
  filesystem) is a different decision and supersedes this one.

## What to watch

- The four timeouts are written into iSCSI node records at login; a record made
  before a change keeps its old values until `leg-resolve` runs again.
- Write cost: a guest write is a write to both legs; on a nested lab the
  amplification is large and says nothing about metal.
