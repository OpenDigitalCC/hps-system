---
title: "IPS Logging"
subtitle: "Where each log lands, the event lines, rotation and the hps-log verbs"
brand: plain
---

# About this page

Every IPS service logs through syslog. rsyslog (in the IPS container) receives
local messages on `/dev/log` and node messages on port 514 (UDP and TCP), and
files them under `$HPS_LOG` (default `/srv/hps-log`).

The log has three views of one stream, so that an operator, or an AI agent with
a small token budget, learns "is anything wrong, and what happened" from a few
short lines without scanning the full audit trail:

Events
: The lines an operator follows: jobs, pairing, workloads, issues, monitor state
  changes, power actions. One line each, in a fixed vocabulary
  (`events.log`, `hps-log events`, `hps-log attention`).

Audit
: Every ctrl-exec call and every operator call with its identity (`audit.log`,
  `hps-log audit`). Kept and searchable, never in the events view.

Everything else
: The per-host and per-service day files, for investigation. Scanned as and when
  required, and kept for a week.

`metrics.log` holds hps-monitor's results for `hps-metrics`.

# What goes where

```datatable
columns: Kind of line | Examples | File
widths: 3cm | 7cm | 5cm
bold: 1
---
Audit | ctrl-exec-api, ctrl-exec-agent, ctrl-exec-executor and ctrl-exec-dispatcher lines (ACTION=, REQID=, RTT=); hps-auth-hook OPERATOR, ALLOW and DENY lines; ips-admin run and end lines | audit.log only
Metric | hps-monitor host=, check= and tick lines | metrics.log, and the day file ips/hps/<date>.log
Event | a marker line (HPS-EVENT or HPS-ALERT) of an IPS program, and the derived lines below | events.log, and the day file of its program
Debug and the rest | hps_log function chatter, dnsmasq, lighttpd access lines, kernel and systemd lines, console captures, node syslog | the day files ips/<date>.log, ips/<program>/<date>.log and <ip>/<date>.log
A tenant's forwarded line | a line from an address named in the cluster key syslog_tenant_forwarders | tenant/<tenant>/<host>/<date>.log only
```

Audit lines are routed by program name before the day files, so they are in
`audit.log` and nowhere else, with one exception: the DENY lines of the boot
server's own auth hook are also copied to `ips/hps-auth-hook/<date>.log`, which
`hps-issue-watch` follows for the repeated-refusal alert ("Repeated refusals",
below). That day file is read by nothing else and ages out in 7 days like any
day file. Marker lines and monitor lines are copied: they
stay in their day file as well (hps-issue-watch reads the monitor lines there).

# Where each file lands on the IPS

```datatable
columns: Source | File
widths: 6cm | 9cm
bold: 1
---
Audit programs | $HPS_LOG/audit.log
hps-monitor results | $HPS_LOG/metrics.log
Event lines | $HPS_LOG/events.log
dnsmasq (DNS) | $HPS_LOG/ips/dnsmasq/<date>.log
dnsmasq DHCP | $HPS_LOG/ips/dnsmasq-dhcp/<date>.log
dnsmasq TFTP | $HPS_LOG/ips/dnsmasq-tftp/<date>.log
lighttpd (access, error and CGI stderr) | $HPS_LOG/ips/lighttpd/<date>.log
chronyd | $HPS_LOG/ips/chronyd/<date>.log
supervisord program output | $HPS_LOG/ips/supervisord/<date>.log
hps_log (CGI and API scripts, tools) | $HPS_LOG/ips/hps/<date>.log
hps-jobs, hps-monitor, hps-issue-watch, hps-log-rotate, hps-ctrl-exec-maintain | $HPS_LOG/ips/<program>/<date>.log
Anything else local (rsyslogd, ...) | $HPS_LOG/ips/<date>.log
A node's syslog | $HPS_LOG/<node ip>/<date>.log
A tenant's forwarded syslog | $HPS_LOG/tenant/<tenant>/<host>/<date>.log
supervisord's own log | $HPS_LOG/supervisord.log (a file; supervisord cannot log to syslog)
```

`hps_log` sends to syslog (tag `hps`, facility `local0`) whenever `/dev/log`
exists. Only when syslog is unavailable does it fall back to
`$HPS_LOG/cluster-<name>.log` or `$HPS_LOG/hps-system.log`.

A bootstrap layer host forwards the journal of its own units the same way (`hps-log-forward.service`, docs/BOOTSTRAP.md "The layer's logs"): its lines are in
`hps-log host HOST` with the host's name, from the first boot of the layer, and a line that may carry a key is sent as `[redacted]`.
A layer host that runs its own boot server in a container is a registered host of an outer boot server and not of its own container's cluster, so
it sends to both (docs/BOOTSTRAP.md "The layer's logs"): the outer one finds it by `hps-log host HOST`, and the container keeps the lines under the
host's address, where `hps-log source ADDRESS` reads them.
A node forwards its syslog to the IPS on port 514. rsyslog files each node by
source address, in the format `<timestamp> <source ip> [<hostname>] <tag>
<message>`. Compute nodes also write one line per mirror-leg failure and
recovery with tag `hps-issue` (`HPS-ISSUE open|resolve kind=mirror-leg ...`, from
the mdadm monitor; format in `docs/WORKLOADS.md` "Losing a leg").

The views are written by rsyslog in these forms:

```
audit.log    <rfc3339 time> <sender ip> [<host>] <tag> <message>
metrics.log  <rfc3339 time> metric <host> <tag> <message>
events.log   <rfc3339 time> <host> HPS-EVENT pri=... kind=... subject=... state=... <text>
```

# Event lines

An event is one syslog line whose message carries a marker and four fixed
fields, in this order, then free text:

```
HPS-EVENT pri=<info or notice> kind=<kind> subject=<subject> state=<state> <text>
HPS-ALERT pri=<warning or urgent> kind=<kind> subject=<subject> state=<state> <text>
```

The marker follows from the priority: `HPS-ALERT` is every line that needs
attention, so `grep -F HPS-ALERT events.log` is the whole attention filter. The
priority is in the line because the IPS's rsyslog files no syslog priority and
many tools share the tag `hps`, so a tag cannot carry it. The text starts with
the emitting tool (`hps-issue: opened ...`) and keeps the wording that readers
already parse. The words below are a fixed list (`lib/perl/HPS/Event.pm`): a
line with another priority, kind or state is not an event.

## Priorities

```datatable
columns: Priority | Marker | Syslog level | Meaning
widths: 2.5cm | 3cm | 3cm | X
bold: 1
---
urgent | HPS-ALERT | err | Needs a person now: a critical check, an escalated or needs-human issue, a node that could not be paired.
warning | HPS-ALERT | warning | Something is wrong: a bad check, an open issue, an unreachable node, a failed operation.
notice | HPS-EVENT | notice | Something happened that an operator follows: a job ended, a workload operation done, a pairing, an issue resolved, a refusal.
info | HPS-EVENT | info | Context: a service started, a heartbeat, a node stopped on purpose.
```

## Kinds

```datatable
columns: Kind | About
widths: 3cm | X
bold: 1
---
issue | The issue register (`hps-issues`): open, escalated, needs-human, resolved.
monitor | hps-monitor: a host unreachable, reachable again, pair failed, stopped, not monitored (it answered that it has no nagios-check); a check that is warning, critical, unknown or ok again. The subject is the host, or host/check.
workload | A `hps-workload` operation: the subject is the workload name. A guest paused by a disk I/O error (the healer, `HPS::GuestHeal`): the subject is `<workload>/<vm>`, or `<host>/<vm>` when no workload has the guest.
job | A privileged job of `hps-jobs`: the subject is the job kind and its first argument.
pairing | A node's pairing: approved, refused, held. The subject is the host key (MAC).
storage | A storage operation (derived line).
node | A node powered on, off, up or down, or faulted (derived lines).
power | A BMC power action (derived line).
boot | iPXE initialisation and boot (derived lines); the boot-stalled watch (`HPS::BootWatch`): the subject is the workload/VM or the host.
service | An IPS program: started, stopped, alive (the monitor's heartbeat), failed.
log | The log's own housekeeping (rotation), and a local program error (derived line: warning for a program HPS runs, info for any other).
maintenance | A declared maintenance window (`hps-maintenance`): opened (`state=open`) or closed (`state=closed`), notice. The subject is the window id; the text names the reason, the scope and who.
auth | Repeated authorisation refusals of one operator or source (below). The subject is `operator:<name>` or `source:<address>`.
```

## States

A state belongs to a class. The class decides how `hps-log attention` reads it.

```datatable
columns: Class | States | Meaning
widths: 2.5cm | 7cm | X
bold: 1
---
standing | open, escalated, needs-human, warning, critical, unknown, unreachable, pair-failed, boot-stalled, gave-up, unreadable, reset-failed, tripped, paused | The problem holds until a clearing line of the same kind and subject. The emitter repeats it every 50 minutes.
clearing | resolved, ok, reachable, stopped, not-monitored, booted, cleared, resumed | The subject is well again, stopped on purpose, or reachable and not checked.
point | started, ended, done, failed, refused, error, requested, defined, created, destroyed, on, off, up, down, paired, held, offered, rotated, reset, bad-setting | Something that happened once. At warning or urgent it stays a problem until a later line of the same kind and subject that does not need attention.
```

A subject has no space and no equals sign (other characters become an
underscore; an empty one is `-`), at most 128 characters.

## Priority and the standing problems

`hps-log attention` reads only `events.log`. The newest line of each kind and
subject decides: a line whose priority is warning or urgent, and whose state is
not a clearing one, is an open problem; a later line of the same kind and
subject that does not need attention closes it. So a standing problem must keep
being written, and the emitters repeat it on a fixed period of 50 minutes
(`HPS::Event::REMIND`), shorter than the default window of one hour:

- the issue watcher repeats every unresolved issue (`open`, `escalated` or
  `needs-human`);
- the monitor repeats a check that is still not OK, and a host that is still
  unreachable or pair-failed (every 10 minutes);
- the monitor writes a heartbeat (`kind=service subject=hps-monitor state=ok`)
  every 50 minutes, even with `monitor_interval_seconds` 0, so that a quiet
  cluster still has lines in the window. No line at all in the window means an
  emitter is not running, and `attention` says it cannot tell.

## Who writes event lines

Converted to the marker, in this tree:

```datatable
columns: Emitter | Lines
widths: 4cm | X
bold: 1
---
Issue register (`HPS::Issues`, `hps-issue-watch`, the healer) | opened (warning or urgent), resolved (notice), escalated (urgent), needs-human (urgent), and the reminder of every unresolved issue.
hps-monitor | UNREACHABLE (warning), REACHABLE (notice), PAIR_FAILED (urgent), STOPPED (info); a check whose state changed or still holds (warning or urgent) and its recovery (notice); started, stopped, run failed, tick skipped, heartbeat.
hps-workload (`HPS::Workload`) | the result of every operation except `status` and `console`: done (notice), refused (notice), failed (warning). `set-class`: done (notice).
hps-workload drain and undrain (`HPS::Workload::Drain`) | kind node, the host as subject: started (notice), done (notice), refused (notice), and failed (warning) when a drain leaves guests running or an undrain does not bring them all back. Each guest action is kind workload with the workload as subject: done (info), failed (warning).
Boot-stalled watch and readiness gate (`HPS::BootWatch`, `HPS::BootReady`; `docs/BOOT-RELIABILITY.md`) | kind boot, the workload/VM or host as subject: boot-stalled (warning, also while the boot services do not answer), reset-failed and gave-up (warning), unreadable (warning), booted (notice, clears them), cleared (notice, clears them: the node left the watch's scope, or the watch was switched off, or its state was written by an older rule set), tripped (warning, subject watch: many nodes look stalled at once, no reset was made; the breaker), reset (notice), failed and bad-setting (warning). The standing ones repeat every 50 minutes while they hold. A start or power-on refused because the boot services do not answer (`hps-workload start`, `hps-bmc on` and `pxe-once`): refused (notice), kind workload or power. `hps-ips-check --boot-ready` writes no line.
Paused guests (`HPS::GuestHeal`, run by the healer in `hps-issue-watch`; `docs/STORAGE-FAULTS.md`) | kind workload, subject `<workload>/<vm>` (`<host>/<vm>` when no workload has it), one per unresolved `guest-paused` issue: paused (warning, urgent once the issue is; repeated every 50 minutes while it holds), unreadable (warning: the record, drain mark or node state needed to decide could not be read; nothing was resumed), resumed (notice, clears them) or stopped (notice: the guest is shut off or gone) when the issue resolves, by the healer or by hand. `hps-log attention` shows the guest while it is paused and drops it at resumed.
Repeated refusals (`HPS::RefusalWatch`, run by `hps-issue-watch`) | kind auth, subject `operator:<name>` or `source:<address>`: refused (warning), once per operator or source per 10 minutes at most.
hps-jobs | a job that ended (notice, or warning when its exit status is not 0) and a job refused at once (notice).
Pairing (`ce_approve`) | approved (notice), refused or gave up (warning).
hps-log-rotate | rotated (notice) and any error (warning).
hps-ctrl-exec-maintain | kind service: ok (info) after a pass, failed (warning) with the exit status and the failed phases.
```

Left on the derived table: the emitters below are node-side images, shell
tools with many exit paths, or programs this tree does not own, so a marker
would not be a small change. rsyslog derives an event line from them (subject
`-`, the original text after the marker, the first matching row wins; the table
is `RSYSLOG_DERIVED_EVENTS` in `lib/functions.d/create-config-rsyslog.sh`). A
tool that gains its own marker leaves the table.

```datatable
columns: Row | Matches | Priority, kind, state
widths: 2.5cm | 7.5cm | 5cm
bold: 1
---
ipxe-init | iPXE Initialisation requested | info, boot, requested
boot | NixOS network boot: or held: booting audit image | info, boot, started
init | host_init_result stored | info, boot, done
up | Reached target Multi-User System (a node's console) | info, node, up
off | reboot: Power down or Reached target System Power Off | info, node, off
down | Stopping HPS: stop guests | info, node, down
held | is HELD, or a console line saying held for onboarding | notice, pairing, held
bmc | hps-bmc: action= other than action=status, action=sensors and action=storage (reads) | notice, power, done
node-fault | hps-node: with FAULT | warning, node, error
node | hps-node: | notice, node, done
storage | hps-storage: with exit | notice, storage, done
ips-check | hps-ips-check FAIL or summary | warning, service, failed
error | a line at syslog severity err or worse of a program HPS runs (`hps*`, `ctrl-exec*`, dnsmasq, lighttpd, chronyd, supervisord, rsyslogd), except hps-monitor lines | warning, log, error
error-other | a line at syslog severity err or worse of any other program, except hps-monitor lines | info, log, error
```

Why two error rows. The attention filter (`HPS-ALERT`, priority warning or
urgent) answers "is anything wrong with HPS". A program HPS runs failing is
that. An err-level line of a program HPS only hosts (a libvirt wrapper resetting
a connection, a kernel driver, a guest's own tool: the lab wrote about 400 of
them in ten minutes) is not, and made `hps-log attention` noisy and, once other
clusters' lines were forwarded in, wrong. Those lines stay in `events.log` at
priority `info` (`hps-log events --grep error`; the original is in the day
file), and the issue register, the monitor and the programs' own markers carry
the real alerts. A line of the first row is derived first, so an HPS program is
never the quiet one.

## Whose lines

The views hold this cluster's lines only. A line is this cluster's when it comes
from this IPS itself (the loopback sender), or when both of these hold:

- the sender address lies in a network the cluster's nodes live in: the
  provisioning network (`network_cidr`), a storage network
  (`network_storage_vlanN_subnet`), or a `network_layout` network of purpose
  `provisioning`; and
- the host name inside the line is as the cluster names its hosts: a single
  label, or `<label>.<network_dns_domain>` (`docs/NAMING.md`).

The generated `rsyslog.conf` puts `audit.log`, `metrics.log` and `events.log`
behind that one condition. Everything else is filed as before in the per-sender
day files, so nothing is lost: `hps-log host` and `hps-log ips` still read it.

What the file can know. It is generated once, at a boot server start. The
layout of the networks does not change between starts, so the sender test is the
networks and is written into the file as a regular expression of the dotted
address (rsyslog has no network-membership test, so the network becomes octets;
a prefix of 8 to 32 is accepted). The registered host names and addresses
change as nodes pair, so no list of hosts is written: a sender is known by the
network it is in, not by being registered. Workload and transit networks of the
layout are not listed, so a guest on a workload network is not the cluster's by
its address. A network that cannot be read is left out; when none can be read
the condition is the host name form alone, as it was before the sender test, and
one warning says so at generation.

What it cannot exclude. A machine inside a listed network, with a host name of
the cluster's form, is taken as the cluster's: a workload VM on the provisioning
network, a nested cluster's IPS sending a plain name, a device an operator
plugged in. The provisioning network cannot be narrowed to the static pool,
because a node in its audit boot sends from a DHCP address before it is
registered. A sender address on UDP can be forged by a machine on the same
network (TCP cannot). A line from outside those networks, the case of IPS-59 (a
foreign machine sending a plain name from another network), no longer reaches the
views. The reader is not told the sender (a view line holds the host name only),
so `hps-log attention`, `events` and `audit` still apply the host name test to
what older files hold, and a view written before this change may hold a foreign
line that the reader cannot tell by its address.

The lab forwards the syslog of its nested clusters' IPSs to the lab IPS
(`ips-syslog-forward`, host names `<prefix>.<hostname>`: `s1.ips`, `s3.tch-001`).
Those lines match neither form of host name, so they are not the cluster's, and
that is unchanged: the nested IPS is a VM on the same network as the hosts of
the lab cluster, so its address passes the sender test, and the host name form
is what keeps its lines out. The host name form is fixed by the cluster's naming
rule and by `_rsyslog_forward_block`, which is what puts the prefix there.

A host of this cluster whose syslog host name is neither a single label nor
`<label>.<network_dns_domain>` (set by hand, another domain) has its lines in the
day file of its address only, and an `hps-log host` finds them there. If
`network_dns_domain` is empty only single labels are the cluster's.

`hps-log attention`, `events` and `audit` apply the host name test to what older
files already hold (the reader looks up `network_dns_domain`; when it cannot be
read, nothing is left out). A foreign line is never counted as an event of this
cluster, so a window that holds only foreign lines is `silent`, not `clear`.
The rule is generated with the other rsyslog rules; after a deploy, `rsyslogd
-N1` checks the file (`re_match` on `$hostname` and on `$fromhost-ip` are the
constructs this adds; an expression's end anchor is written `\$`, since rsyslog
refuses a bare `$` in a double-quoted string).

A tenant's own forwarder is not a node of the cluster. It is named in a cluster
key and its lines are filed apart (next section), before the views are reached.

# A tenant's forwarded lines

A tenant that runs its own log collector can forward it to the boot server, which
holds the lines for the tenant and for the operator, and not for the cluster.
The forwarder is named in the cluster key `syslog_tenant_forwarders`:

    hps-cluster-config set syslog_tenant_forwarders '172.31.199.1=acme'

The value is `<address>=<tenant>` entries, separated by commas or spaces, at
most 16. The address is an IPv4 address that is not loopback, `0.0.0.0` or the
broadcast address, and appears once. The tenant is 1 to 32 of `a-z 0-9 -`,
starting with a letter or digit (it becomes a directory name). A value that is
not valid is refused by `hps-cluster-config`; one that gets into the registry by
another way sets up no forwarder at generation, with one warning.

For each entry `rsyslog.conf` has one rule, before the views and before the
routing, which files the line and stops it:

```
$HPS_LOG/tenant/<tenant>/<host>/<date>.log
```

in the format of the other day files (`<timestamp> <source ip> [<hostname>] <tag>
<message>`). The line is in no other file: not in `events.log`, `audit.log` or
`metrics.log`, whatever its tag (a line with `hps-node:` and FAULT, or
`hps-bmc: action=`, is a line of the tenant), and not in the day file of the
forwarder's own address. The test is the sender address alone, and the rule comes before the views, so a
forwarder's address may lie inside a node network (the provisioning network, for
example `10.100.1.2=aidev` when the tenant's collector sits on the provisioning
network): the address then also passes the sender test of the views, and the
forwarder rule still wins. Everything from that address is the tenant's, the
forwarding host's own syslog included if it sends any; none of it reaches the
views, and none of it is filed in the day file of the address.

`<host>` is the host name inside the line, which is hostile text and names a
directory. It is used when it is plain: lower case, 1 to 63 of `a-z 0-9 _ . -`,
not starting with a dot or a dash. Anything else (a slash, a name of dots only,
a space, a control character, a longer name, an empty one) is filed under
`unsafe`, and the line still shows the name it carried. A name that differs only
in case is the same host. A sender can still invent host names, so a tenant
forwarder can make many directories: `hps-log tenant` reads the 200 most
recently written and says when it capped, and retention removes the rest with the
day files.

Retention. The files are day files: `hps-log-rotate` compresses a file of an
earlier day and deletes one older than `log_retention_days` (7), and an empty
directory goes with the last file, up to `tenant/<tenant>`.

Reading. `hps-log tenant <tenant>` (below). The operator reads it through
`hps-op`, like the other verbs.

Taking effect. The rule is generated at each boot server start
(`create_config_rsyslog`). Without a restart, regenerate `rsyslog.conf` and
restart `rsyslogd`. A forwarder added to the key sends nothing to the files until
then: its lines go on to the day file of its address, and, if its host names
have the cluster's form, into the views (that is the point of the start).

TCP is the sender the key trusts: an address on UDP can be forged by a machine on
the network that reaches port 514. The tenant sets its collector to TCP.

# Repeated refusals

The boot server's auth hook logs every refusal (`hps-auth-hook`, auth.warning):

    DENY action=<a> script=<s> hosts=<h> source=<ip> peer_uid=<n> operator=<name> [tenant=<t>]: <reason>

(`operator=` is absent when the caller could not be identified.) A line like that
shows in `hps-log audit` at level info, so on its own it raises nothing. The
watcher that already reads the logs over time, `hps-issue-watch`, counts them
(`HPS::RefusalWatch`; no new program). rsyslog copies the DENY lines of the boot
server's own hook to `ips/hps-auth-hook/<date>.log` (beside `audit.log`), and the
watcher follows that file like the others (from its end at a start, resumed after
a restart within 5 minutes).

The rule, constants `THRESHOLD` (5) and `WINDOW` (600 seconds) in
`lib/perl/HPS/RefusalWatch.pm` (not cluster keys: the issue rules' own thresholds,
`after=N/S`, are written in the rules file, not set per cluster):

- refusals are counted per operator (the `operator=` value) or, when the line
  names none, per `source=` address; a refusal that names an operator never counts
  for its source;
- when 5 or more refusals of one operator or source lie within the last 600
  seconds (the time of the log lines), one event line is written:

      HPS-ALERT pri=warning kind=auth subject=operator:alice state=refused hps-auth: 5 authorisation refusals for operator alice in 600s (tenant acme); asked for hps-tenant,hps-workload

- no second alert for the same operator or source until 600 seconds after the
  first. A burst of 50 refusals is one alert (at the 5th). When refusals go on, the
  next alert comes 600 seconds later at the earliest, as soon as 5 refusals lie
  within the last 600 seconds then; after a quiet spell it comes at the 5th of the
  next run;
- the text names the count in the window, the tenant (the newest the refusals
  named, if any) and the distinct scripts asked for (at most five, in order of
  first sight);
- the lines are hostile text: only plain tokens (`A-Za-z0-9_.@-`, up to 64
  characters, none the log would withhold) are taken into the alert, otherwise
  the operator is not named (the refusal counts for its source, or for `source:unknown`)
  and a tenant or script is left out. The alert text has none of the words the log
  withholds (`HPS::Log::is_secret`).

The alert is an event only, with no issue in the register: the issue register is
for conditions that hold until something ends them and have a line or a state to
resolve them by (a lost leg, an unreachable host); a run of refusals has none,
and the event stays in `hps-log attention` for the window (default one hour) and
then leaves it. Memory: the counts are kept in the watcher (at most 2000
operators or sources), so a restart of `hps-issue-watch` begins them again.

Taking effect: the new rsyslog rule is generated at each boot server start
(`create_config_rsyslog`) and the watcher loads its code at start, so a boot server
start does it; without a restart, regenerate `rsyslog.conf`, restart `rsyslogd` and
`hps-issue-watch`. Refusals before that are not counted.

# Rotation and retention

`hps-log-rotate loop` is a supervisor program of the IPS (there is no cron in the
container). Each pass does three things, in this order.

Rotate
: Once per local day, and once at its first run, each of `events.log`,
  `metrics.log` and `audit.log` that holds lines is renamed to
  `<name>-<yesterday>.log` (`<name>-<date>.<n>.log` when that name is taken) and
  rsyslogd is sent HUP, so it opens a fresh file. The day is noted in
  `$HPS_LOG/.log-rotate-state` only when the HUP succeeded, so a failure is
  retried at the next pass.

Compress
: A rotated view file, and a per-host or per-service day file of an earlier day,
  that has been untouched for 10 minutes is gzipped (gzip, because core Perl
  reads it). Today's day file is never touched.

Prune
: A file whose date (in its name, not its mtime) is more than the retention
  days before today is deleted, and a directory left empty goes with it.

```datatable
columns: Files | Cluster key | Default (days)
widths: 7cm | 5.5cm | 2.5cm
bold: 1
---
events.log and events-<date>.log.gz | log_events_retention_days | 365
metrics.log and metrics-<date>.log.gz | log_metrics_retention_days | 30
audit.log and audit-<date>.log.gz | log_audit_retention_days | 14
Day files: ips/<date>.log, ips/<program>/<date>.log, <ip>/<date>.log and tenant/<tenant>/<host>/<date>.log | log_retention_days | 7
```

The keys are whole numbers from 1 to 3650, read at every pass
(`hps-cluster-config set log_audit_retention_days 30`); a value outside the range
is reported as an error event and the default is used. A size cap is not part of
this: a key `log_max_gib` is not implemented.

Run records
: The ctrl-exec dispatcher keeps one `<id>.json` per node call in its state
  directory (`/srv/ctrl-exec/state/runs` on the boot server) and purges them only
  when a status request arrives, so a boot server that never asks keeps all of
  them (the lab held 305,822 files, 3.5 GB, after 20 days). On the pass that
  rotates (once per local day, or `--force`), `hps-log-rotate` deletes the plain
  files named `<letters, digits, - or _>.json` in that one directory whose
  modification time is older than the cluster key `run_records_keep_days`
  (whole days; default 7; `0` keeps them for ever; the key refuses anything
  else). It does not enter subdirectories, does not follow symlinks and does not
  remove the directory. It logs one line, `removed N run record(s) older than the
  retention; M remain`, and nothing when it removed none. `HPS_CE_RUNS_DIR`
  changes the directory (tests).

The default of 7 days is safe: HPS reads a node call's result from the reply of
the call itself (`ctrl-exec-cli ... --json`, in `hps-jobs`, `hps-op`, the monitor
and the storage verbs), never from a record on disk later, and a call is bounded
by the dispatcher's read timeout (15 minutes by default,
`ips_admin_read_timeout`). A job gated with `--after-job` waits on the job
queue's own result files (`<cluster>/jobs/done/` and `failed/`), not on run
records. The only reader of a run record is the dispatcher's status request for
an asynchronous run, and the dispatcher itself purges records older than one day
when such a request arrives.

The lock files beside the records (`ctrl-exec/state/locks/<host>--<script>.lock`)
are not touched. The dispatcher creates one per host and script it runs, takes
an `flock` on it for the length of the call, and never unlinks it on release (a
holder that unlinked could race a waiting locker); it removes unheld ones only
opportunistically when it next takes a lock. They are empty and their number is
bounded by hosts times scripts.

`hps-log-rotate run [--dry-run] [--force]` is one pass by hand (`--dry-run`
lists the renames, compressions and deletions; `--force` rotates the views now).
Files that are not dated views or day files (`supervisord.log` and its backups, the
rotation state, the fallback files `cluster-<name>.log` and `hps-system.log`, the
lab's `all.log` and `all-<date>.log.gz`) are never touched. `supervisord.log` is
bounded by supervisord itself (`logfile_maxbytes`, ten backups), and the fallback
files are written only while syslog is unavailable.

Safety
: The log root is `$HPS_LOG` (default `/srv/hps-log`). A root that is `/`, is not an
  absolute path or is not a directory is refused: nothing is rotated, compressed or
  deleted, and the pass is an error event. Symbolic links are never followed: a link
  in the tree is not read, compressed or deleted. A file is chosen by the date in
  its name, never its mtime; today's day file is never compressed or deleted;
  a day file is compressed only when it is of an earlier day and has been quiet for
  10 minutes. A view is renamed, never copied and truncated, and rsyslogd is sent
  HUP, which makes it reopen its files, so a line is written either to the file
  before the rename or to the new file, and none is lost.

Priority
: `hps-log-rotate` runs at nice 19 and, where `ionice` is installed, in the idle I/O
  class.

Frozen and stood-down state
: The freeze (`hps-state freeze`) stops changes of the state set, and the logs are
  not in it ("The state set", `docs/STATE.md`; logs are forwarded by syslog, not
  copied). `hps-log-rotate` therefore runs while the state is frozen and while the
  boot server is stood down (`hps-bootstrap ips-standdown` leaves it running): the
  retention keeps the state volume's log tree bounded on a boot server that serves
  nobody.

The event line
: A pass that did something logs one event line,
  `hps-log-rotate: rotated N view(s), compressed N file(s), deleted N file(s), freed
  N byte(s)`. A pass that did nothing logs nothing.

`hps-log usage`
: `hps-log usage [--json]` (read-only, open to the operator API) lists the tree per
  class with the files, the bytes, the oldest date in a file name and the retention
  in force: `events`, `metrics`, `audit`, `ips` (`ips/<date>.log` and
  `ips/<program>/<date>.log`), `dns` (`ips/dnsmasq/<date>.log`, the DNS query log),
  `hosts` (`<node ip>/<date>.log`), `tenant` and `other` (everything else, never
  rotated here). The three view classes include the live file. A retention value
  that is out of range is shown as the default in force, with a line naming the key.

The combined log
: The lab collector wrote one more file, `all.log`, with every message every host
  sent, and rotated it daily (three days kept). It came from the lab's own block in
  `rsyslog.conf`, not from the product, and only people tailing it read it: no
  program of the product does, and `hps-log` merges the sources by time. The product
  does not write it, and the boot server on a layer host has none.

# ctrl-exec maintenance

`hps-ctrl-exec-maintain loop` is a supervisor program of the IPS, like
`hps-log-rotate`, because ctrl-exec's own timer is a systemd unit and the
container has none. It waits 300 seconds after start, so the boot server's
services and pairing settle, then runs `ctrl-exec-dispatcher maintain --json` as
root every 14400 seconds (4 hours). A pass renews agent certificates that are due,
rotates the dispatcher's own certificate, expires agents long out of contact and
purges expired run-store records. A pass that fails does not end the loop: it
logs one line (a `kind=service` event, warning) with the exit status and the names
of the failed phases, and the next pass runs on time.

A renewed certificate is only staged on the agent
(`/var/lib/ctrl-exec-agent/agent.crt.staged`); the agent adopts it when it next
starts, through `ctrl-exec-agent promote-cert`. The boot server's own agent is the
supervisor program `ctrl-exec-agent`, whose command runs `promote-cert` before
`serve`. After each pass, `hps-ctrl-exec-maintain` runs `ctrl-exec-agent
cert-staged`. When it exits 0 a certificate is staged, and the tool runs
`supervisorctl -c <config base>/services/supervisord.conf restart ctrl-exec-agent`
and logs one `kind=service` event, `state=done`, priority info, saying a staged
certificate was adopted. When `cert-staged` exits non-zero the tool does nothing and
logs nothing. A restart that fails is one `state=failed` warning with the exit
status of `supervisorctl`; it does not end the loop and does not change the status
of `once`.

The other nodes get their certificate adopted the same way, by a restart of their
own agent. After `adopt_staged` the tool runs `ctrl-exec-dispatcher list-agents
--json`, then `ctrl-exec-dispatcher ping --json` on every registered agent except
the boot server's own (a loopback address) and the `stale-` names. The ping reply of
each agent carries `staged`, the agent's own report that `agent.crt.staged` exists;
`maintain --json` and `list-agents --json` do not carry it. On each agent that
reports `staged` the tool runs the node action `agent-cert-adopt`
(`ctrl-exec-dispatcher run --json <agent> agent-cert-adopt`, `docs/BUNDLE.md`). The
action schedules a restart of the node's agent a few seconds later, so the agent
adopts the certificate without a reboot. Each node asked is one `kind=service` event,
`state=requested`, priority info, naming the node. A node where the request failed
(the action exited non-zero, the dispatcher gave no answer in 180 seconds, or the
node was unreachable) is one `state=failed` warning with the reason. A node whose
allowlist has no such action (a pinned image built before it, a node that has not run
`bundle-refresh`) is skipped without a line. When no agent has a certificate staged
nothing is asked and nothing is logged. A list-agents or ping that cannot be read is
one warning. None of this ends the loop or changes the status of `once`.

When the adoption step did something, one more `kind=service` event follows the
per-node lines: `certificate adoption: N nodes asked, N accepted, N skipped as not
permitted, N failed`, with `, boot server agent restarted` (or `, boot server agent
restart failed`) appended when the boot server's own agent had a certificate staged.
It is `state=ok`, priority info, unless a node call or the restart failed, then
`state=failed`, priority warning. Nodes asked counts every agent that reported a
staged certificate; accepted counts those that scheduled a restart. No line is
logged when no certificate was staged anywhere, so a quiet pass stays one line.

The pass line always carries what every ctrl-exec 0.14.x reports in `maintain --json`:
`agents` and `pinged`, as `pass ok (5/5 agents pinged)`. With ctrl-exec 0.14.9 or later
the JSON also carries `renewed` (the agents renewed), `renew_failed` (each failed
renewal: `agent` and `error`), `rotate` (`rotated`, or `error`) and the counts
`expired`, `retired` and `purged`, and the pass line says so:
`pass ok (5/5 agents pinged, 2 renewed, 0 renewal failures, dispatcher certificate rotated)`.
The rotation phrase appears only when the dispatcher's own certificate was rotated in
that pass, and the agents expired, retired and records purged appear only when not
zero (`, 1 expired, 2 retired, 30 purged`). A renewal failure, or an error from the
rotation check, makes the line a warning (`state=failed`, `HPS-ALERT`) that reads
`pass with problems (...)` in place of `pass ok (...)`: it names up
to five of the agents whose renewal failed (`2 renewal failures (n1.lab.example,
n2)`, then `, and N more`) and gives the rotation error as plain characters, cut to
120 characters, and the exit status of the pass is still the dispatcher's. Names and
text from the JSON are reduced to plain characters, and a word `hps-log` withholds a
line for (such as one containing a key or a token) is replaced, so the alert is
never lost. A JSON field of the wrong type is ignored. With ctrl-exec 0.14.7 or
0.14.8 the JSON has none of these fields (the dispatcher discarded those results),
and the pass line is `pass ok (N/M agents pinged)` as before.

A restart does not stop work the agent is running. The agent forks a child for each
connection, and a script runs in that child or, for an async run, in a detached
grandchild started with `setsid`. Supervisor stops only the agent's main process
(the program sets no `stopasgroup` or `killasgroup`), so a running script finishes.

The tool reads these environment variables, for tests: `CTRL_EXEC_AGENT` (default
`ctrl-exec-agent`) and `HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL` (default
`supervisorctl`), beside `CTRL_EXEC_DISPATCHER` and `HPS_CTRL_EXEC_MAINTAIN_LOGGER`.

`hps-ctrl-exec-maintain once` is one pass by hand, followed by the same check, and exits with the status of the pass.
`loop` takes `--first-delay S`, `--interval S` and `--max-ticks N` for tests.

The certificate lifetimes that pass works to are set by three optional cluster keys, each a whole number of days
from 1 to 3650: `ctrl_exec_cert_days` (`cert_days`, the lifetime of a renewed agent certificate and of the
dispatcher's rotated certificate; an agent certificate is renewed when less than half of it remains),
`ctrl_exec_cert_renewal_days` (`cert_renewal_days`, how many days before expiry the dispatcher rotates its own
certificate) and `ctrl_exec_cert_overlap_days` (`cert_overlap_days`, how long after a rotation unreachable agents are
kept before they are marked stale). Set one with `hps-cluster-config set ctrl_exec_cert_days 180` and unset it with
`hps-cluster-config set ctrl_exec_cert_days ''`. At each boot server start `ce_api_bring_up` writes the value to
`ctrl-exec.conf` once, after a `# HPS: cluster key <name>` comment line, replacing the value it wrote earlier; an unset
key has its line and comment removed, and ctrl-exec's own default applies. A line written by hand without that comment
is left alone and one warning says the cluster key is not applied; an invalid value writes nothing and logs one warning
naming the key. The values take effect at the next boot server start; nothing is restarted.

# Reading the logs: hps-log

`hps-log` reads these files. It is read-only and an ips-admin tool, so an
operator runs it through `hps-op` (`docs/OPERATOR.md`); the cluster browser's
"Recent log" group calls it.

    hps-log attention [--since 1h] [--json]
    hps-log events [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]
    hps-log audit [--lines N] [--since T] [--grep WORD] [--json]
    hps-log host <mac|hostname> [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]
    hps-log source <ipv4> [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]
    hps-log sources [--json]
    hps-log ips [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]
    hps-log dns [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--outside] [--json]
    hps-log tenant <name> [--host H] [--lines N] [--since T] [--grep WORD] [--min-level LEVEL] [--json]
    hps-log usage [--json]

`usage`
: What the log tree holds, per class, and the retention in force ("Rotation and
  retention"). `--json` gives `{root, total:{files, bytes}, classes:[{class, files,
  bytes, oldest, key, keep_days, about}], warnings}`; `key` and `keep_days` are
  null for the class `other`. Exit 1 when `$HPS_LOG` is not a directory.

`attention`
: Is anything wrong, from `events.log` alone: one header line with the counts of
  open problems by priority, then one line per open problem, urgent first, at
  most 20 (the rest is counted). `--since` defaults to `1h`. The exit status is
  the answer: 0 nothing needs attention, 10 attention, 11 the events could not
  be read. A missing `events.log`, an empty one, a damaged rotated file and an
  hour with no event line at all are each reported by name (`absent`, `empty`,
  `unreadable`, `silent`) and exit 11: an unreadable file is never "no
  problems". `--json` gives `{status, window_minutes, events, counts,
  problems:[{pri, kind, subject, state, host, time, first, lines, text}], more,
  newest, reason}`.

`events`
: The event lines, newest last, in the compact form `<time> <pri> <kind>
  <subject> <state> <host>: <text>`.

`audit`
: The audit records of `audit.log` and its rotated files, in the form of the
  other verbs.

`host`
: A MAC in any form, a registry `HOSTNAME` or an FQDN. A node is filed by the
  address it sent from, so its lines are read from every address the registry
  knows for it: its current `IP`, then each IPv4 address its stored audit
  recorded (the audit boot's DHCP address). The directories are merged by time.

`source`
: One IPv4 address: the lines rsyslog filed under that source address, whether or not a registered host has it, in the form of `host`. rsyslog files
  every remote line under the address it came from (`<log>/<address>/<date>.log`, the rule "Route all remote logs" of the generated
  `rsyslog.conf`); it does not look the address up and it drops nothing, so a line from an address no host has (a layer host that runs this boot
  server and is not in this cluster, a machine nobody registered) is kept there. `hps-log host` reads the addresses the registry knows and does not
  find it; `source` does. Exit 4 when nothing was filed from the address.

`sources`
: Every source address the boot server holds lines of (a directory of the log tree named by an IPv4 address), the host it belongs to or `UNKNOWN`,
  the newest day file and the number of day files. The first line counts the unknown ones. `--json` gives `{sources:[{address, host, known, newest,
  files}], unknown}`. Both verbs are open through the `ips-admin` gate.

`ips`
: `ips/<date>.log` (rsyslogd), `ips/hps/<date>.log` (`hps_log`) and
  `ips/dnsmasq-dhcp/<date>.log` (the DHCP leases: `hps-log ips --grep DHCPACK` is
  how the browser finds an address). hps-monitor's per-check results are left
  out (a line per check per node every tick; `metrics.log` keeps them).
  `ips/dnsmasq/<date>.log` is not read by `ips`: the DNS lines are many, and
  `dns` reads them.

`dns`
: The DNS query log: `ips/dnsmasq/<date>.log`, one line for each query dnsmasq
  receives (`query[A] example.org from 10.15.0.12`) and one for its answer
  (`reply example.org is NXDOMAIN`). dnsmasq logs queries on every IPS
  (`log-queries` in `lib/functions.d/create-config-dnsmasq.sh`); no cluster key
  is involved. The cluster has no upstream resolver (`no-resolv`, no `server`
  line), so a name outside the cluster's domain is never answered from outside,
  and the log is where an attempt to look one up shows. `--outside` keeps only
  the lines about a name outside `network_dns_domain`: the query and its answer.
  A name of one label (the domain is added to it) and the reverse name of a
  private address (10/8, 172.16/12, 192.168/16) are the cluster's own and are not
  listed. If the domain cannot be read, `--outside` exits 1 and says so. The
  client address is in the line, so `--grep 10.15.0.12` lists one client's
  queries, and `--grep example.org` one name's. A line the redaction withholds
  (below) is still listed, as `[redacted]`, when it is about an outside name.
  `--json` adds `outside` and, with `--outside`, `domain`.

`tenant`
: The lines of a tenant's forwarder (`syslog_tenant_forwarders`, "A tenant's
  forwarded lines"): `tenant/<name>/<host>/<date>.log` of every host of the
  tenant, merged by time, or the one host given with `--host` (the host name of
  the line, lower case). Read-only, with the redaction, limits and options of the
  other verbs. The tenant name is validated as the key validates it; `--host` is
  a plain host name and never a path. Exit 4 when the tenant has no forwarder in
  the key, or no lines directory yet (a forwarder that sent nothing). At most 200
  host directories are read (the most recently written), and `--json` says
  `hosts_capped` when more were there; it also gives `tenant`, `hosts` and, as
  `source` of each line, `tenant/<name>/<host>`.

The options are common. `--lines` is 1 to 500, default 50, newest last.
`--since` is 1 to 43200 minutes, or a number with `m`, `h` or `d` (`30m`, `1h`,
`2d`); rotated and compressed files are read as far back as it asks. `--grep` is
one word, case-insensitive. `--min-level warning` keeps the warnings and errors,
`--min-level error` the errors; `--lines` then counts the lines that pass (the
browser's "Recent log" opens on this).

Newest first. `--lines N` without `--since` is the newest N matching lines, and it
is found without reading the whole log: each source (an address directory, `ips/`,
`ips/hps/`, `ips/dnsmasq-dhcp/`, a view) is read newest file first and from the end of
each file backwards, and stops at N. With `--grep` a block of the file that holds
no such word is skipped without being split into lines. The read of each source
has a budget of its own of 64 MiB (of a gzipped file the newest 64 MiB are read),
so the large day file of one source (the IPS's own lines, tens of MiB) cannot use
up the budget the DHCP leases are searched with: `hps-log ips --lines 200 --grep
DHCPACK`, the call the browser makes, returns the newest 200 leases. When a source
reaches its budget before it has N lines, `truncated` is true and `scanned_back_to`
(also the text line `# stopped early: the scan limit was reached; searched back to
<time>`) says how far back the read got: every line newer than that time was searched
in every source, older lines were not. A narrower `--since` or `--grep` reads less.

`level` (error, warning, info) of a line is read from the text: the day files keep
no syslog priority. An event line says its own: urgent is error, warning is
warning, notice and info are info. In other lines "No space left", "failed",
"refused" and `state=CRITICAL` are errors; "warning", "degraded", "timed out"
warnings; a count ("0 failed", "fail=0") is neither.

```datatable
columns: Exit | Meaning
widths: 2cm | X
bold: 1
---
0 | Done. For attention: nothing needs attention.
1 | Failed.
2 | Usage.
4 | No such host, or no such tenant (no forwarder, or no lines yet).
10 | attention only: something needs attention.
11 | attention only: the events could not be read (absent, empty, unreadable, silent).
```

## Redaction

A line is never printed when it may carry a secret; its message becomes
`[redacted]` (its time and tag stay). The rule: any word of the line (runs of
`A-Z a-z 0-9 _`) matches the cluster-config secret-name rule
(`HPS::ClusterConfig::secret_name_re`: `secret`, `passw`, `token`, `credential`,
`psk`, `private`, or `key` as a whole word or a `_key_` part), or the line holds
a PEM marker (`-----BEGIN ...-----`), an operator token (`hpsop_...`) or 64 hex
digits in a row (a raw key). `--grep` matches after redaction, so it cannot be
used to probe a withheld line. A redacted line has level info, so `--min-level`
never shows one; an `attention` problem with a withheld text shows
`[redacted]`. The rule is deliberately wide: kernel lines such as "Key type
asymmetric registered" are withheld too. `hps-node journal` applies a narrower
function (`HPS::Log::is_secret_line`) to every line it prints, in text and in
`--json`, on the IPS: a line is withheld when it holds a PEM marker (`-----BEGIN`),
an operator token (`hpsop_`), 64 hex digits in a row, or a secret-named value, that
is a word matching the secret-name rule directly followed by `=` or `:` and a value
(`token=abc`, `TOKEN: abc`, `api_token = abc`, `"password": "x"`, `enc_key: abc`).
Prose that only mentions the word ("a Tang key server", "no token was needed") is
shown. A hyphenated tool name followed by a colon and text (`ssh-key: abc`) is
withheld, since the word before the colon is `key`.

# Watching

Operator watching a netboot (one node):

    tail -f $HPS_LOG/$NODE_IP/$(date +%Y-%m-%d).log

Operator following what matters, on the IPS:

    tail -f $HPS_LOG/events.log

`hps-issue-watch` follows every node's file the same way and turns the
`HPS-ISSUE` marker lines (and a few raw kernel and iSCSI lines) into entries of
the issue register: `docs/ISSUES.md`. Its `from=ips` rules read hps-monitor's
lines from `ips/hps/<date>.log`, which is why those lines stay there.

# Deploy on an existing IPS

The tree is read by the IPS from `HPS_SYSTEM_BASE`, so a new tree is in place
once it is mounted; the services below load their code and configuration at
start.

1. Restart the IPS so that it regenerates `rsyslog.conf` and `supervisord.conf`
   (`create_config_rsyslog` and `supervisor_configure_core_services` run at each
   start, and a program block that is already there is not added twice). That
   restarts rsyslogd (the new views and routing), hps-jobs, hps-monitor and
   hps-issue-watch (the new event lines and reminders), and starts
   `hps-log-rotate`. Without a container restart: regenerate both files, then
   `supervisorctl reread`, `update`, and restart `rsyslogd`, `hps-jobs`,
   `hps-monitor` and `hps-issue-watch`.
2. Existing files stay. Files written by the old routing (`ips/ctrl-exec-api/`,
   `ips/ctrl-exec-agent/`, `ips/ips-admin/`) are not written again and are
   gzipped and deleted by their date like any day file (7 days). A lab
   `events.log` and `metrics.log` in the old collector form
   (`<time> <event> <host> <tag> <msg>`) are still read: `hps-log` and
   `hps-metrics` understand both forms. The first pass of `hps-log-rotate` finds
   no state file, so it renames each view that exists to
   `<name>-<yesterday>.log` at once and gzips it 10 minutes later; a large old
   file is therefore compressed once and then ages out by its retention key. The
   per-host day files of the last week are gzipped except today's.
3. Until the monitor has restarted and logged its first heartbeat,
   `hps-log attention` exits 11 (`silent` or `absent`): that is the check that
   the emitters run, not a fault.
4. On the lab IPS the collector block that `lab/syslog-lab.pl` adds to
   `rsyslog.conf` (and re-adds after each start through `lab/syslog-all.sh`)
   writes `events.log` and `metrics.log` as well. With the product's rules the
   lines would be written twice. The block must shrink to the single `all.log`
   action; its `events_block` and the `LabEvent` template go. `all.log` stays as
   the one lab-only file with every message. The cron job that runs
   `lab/log-rotate.sh` trims `events.log` and `metrics.log` in place and would
   fight with the daily rename: retire it for those two files (its `all.log`
   rotation and day-file pruning are the lab's own and `hps-log-rotate` now does
   the day files).
5. The views take a line by its sender address as well (`Whose lines`), and a tenant
   forwarder is filed apart (`A tenant's forwarded lines`): both are in the file
   `create_config_rsyslog` generates, so both take effect at a boot server start
   (or after a regenerated `rsyslog.conf` and a restart of `rsyslogd`). Before it,
   the old rule stands.
6. Check: `ls $HPS_LOG` shows `events.log`, `metrics.log` and `audit.log`;
   `hps-log events --lines 5` shows marker lines; `hps-log attention` exits 0 or
   10 within an hour; `hps-log ips --grep DHCPACK` shows the leases;
   `hps-log-rotate run --dry-run` lists what the next pass would do.
