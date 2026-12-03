# ADR 0010: The IPS keeps an issue register and a healer as its control loop for faults

- Status: accepted (recorded after the fact; the decision is built)
- Date: 2026-11-28
- Tags: reliability, issues, healing, ips, logging
- Amended 2026-12-03: the `om3-hb` kind, the OpenSVC log lines and the `osvc-status` script named below are gone; the healer resolves an `om3-hb` issue left by an older boot server (ADR 0012).

## Context

Faults on a cluster are reported by lines: the mdadm monitor on a node, the
kernel's I/O errors, iSCSI and OpenSVC log lines, hps-monitor's results. A line
in a log is not a problem anyone has been told about, and a fault that heals by
itself (a mirror leg that comes back) needs no one. The fix for a lost mirror leg, `mirror-rejoin`, is a call to a node script.

## Decision

The IPS keeps a register of the problems it has seen that have to be addressed,
and a healer that fixes what it can; what it cannot fix stays open for a human
(`docs/ISSUES.md`).

- One JSON file per issue under `<config>/clusters/<cluster>/issues/`, written
  through a temporary file and a rename under an exclusive `flock`; the issue
  carries a trail of what happened to it and, once resolved, a resolution: what
  fixed it and the evidence. Nothing is deleted: a resolved issue is history.
- Issues open and resolve from a node's marker (`HPS-ISSUE open|resolve kind=...`,
  logged with `logger -t hps-issue`) and from raw-line rules in
  `lib/hps-issue-rules.conf`, for lines a node never marks. `bin/hps-issue-watch`
  follows every node's log files and the IPS's own `ips/hps/` file from a byte
  offset, with the rules read once at start.
- An issue is `open`, `healing`, `needs-human` or `resolved`. An open for a key
  that has an unresolved issue adds to it; an open after a resolve is a new issue
  that names the previous one.
- The healer runs in the watcher's loop after each poll, one process and one
  place that writes the schedule. It heals by reading state through the node
  scripts, not by trusting a log line: `mirror-status`, `storage-vdev-online`,
  `vm-status`, `osvc-status`. It first tries 30 s after it sees an issue, backs off after a failed attempt (60 s, 2 min, 5 min, then every
  15 min), makes an issue urgent when the backoff reaches 15 min, and hands it to
  a human (`needs-human`) when a repair cannot be safe: a diverged mirror, a
  guest paused by an operator.
- A human files, notes, retries and resolves with `hps-issues`, an `ips-admin`
  tool (ADR 0009), so the same register is read at every level.
- The register's own lines go to syslog (`hps-issue: opened`, `resolved`, `heal`)
  and as event lines (`docs/LOGGING.md`).

## Consequences

- The IPS acts on a node by itself, within the allowlisted scripts only, and
  always leaves a trail and a resolution.
- A new fault becomes an issue by adding a rule or a marker and, if it can be
  healed, a state reader and a heal step; a fault with no rule is invisible to the
  register however loudly it is logged.
- A rule that resolves on an "end" line depends on the node printing it, so a
  kind that can end silently is also resolved by state (`om3-hb`, `guest-paused`,
  `zfs-pool`).
- Lines of a host that is not a host of this cluster open and resolve nothing, so
  an IPS that receives another cluster's forwarded syslog keeps its own register.
- The register records and heals; it does not notify. Alerting beyond syslog and
  the event lines is a separate decision.

## What to watch

- A healer bug is a repeated action on a node. The backoff, the `needs-human`
  hand-off and the rule that an issue in `needs-human` is never touched are what
  bound it.
- A rule's regex runs on every line the watcher reads; the rules list is kept
  short for that reason (`lib/hps-issue-rules.conf`).
