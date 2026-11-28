# ADR 0008: Node scripts run as root under one executor profile; the allowlist is the control

- Status: accepted (recorded after the fact; the decision is built)
- Date: 2026-11-28
- Tags: security, ctrl-exec, executor, nixos, node-profile

## Context

HPS node operations are shell scripts: `zpool`, `mdadm`, `virsh`, `targetcli`,
`ip`, `systemctl`. They are written to be the readable manual runbook, so that a
`ced run <script>` on a node and the same commands typed by hand at the console
as root do the same thing (`docs/SECURITY.md` "Node scripts under the executor").

The ctrl-exec executor runs each script under a profile. With the executor on,
the agent runs as `User=ctrl-exec-agent` under `PrivateDevices` with no
capabilities, and node operations fail for want of `/dev/zfs` and
`/proc/self/mounts`. The executor also drops every capability a profile does not
list, even for `run_as = root`: ZFS ioctls need `CAP_SYS_ADMIN` and `dmesg`
needs `CAP_SYSLOG`, so root with no capabilities saw "no pools available to
import" (`nix/modules/hps-ctrl-exec.nix`, the comment above `profiles.node`).

## Decision

Every HPS script on a NixOS node image is allowlisted under one profile, `node`:

- `run_as = "root"` and `no_new_privileges = "yes"`;
- a fixed list of 22 `CAP_*` names, the set the storage, compute and network
  actions need (the executor has no `all` value and takes at most 32 names);
- no `writable` list. Setting one makes the whole filesystem read-only except the
  listed paths, and the scripts write `/run/hps`, `/etc/zfs`, `/var/lib` and
  `/dev`, so no list could be both short and complete. Only
  `/etc/ctrl-exec-agent` and `/var/lib/ctrl-exec-agent` are read-only to every
  profile.

`default` stays the restrictive baseline (`run_as = root`, `no_new_privileges`, no
capabilities) for any script that names no profile. A script reaches `node` only
by being added to the allowlist in the image. The allowlist and each script's own
argument checks are the control, not the sandbox; the executor's private mount
namespace is the one difference from a console, and a script that needs a mount
to persist starts the unit that makes it (`hps-cnh-mount.service`).

## Consequences

- A node script that is wrong can do anything root with those capabilities can
  do on that node. What limits the damage is who may call it (ADR 0002, ADR 0007)
  and what the script accepts as arguments, not a per-script sandbox.
- A script and its manual use stay the same thing, so recovery by hand matches
  the automated path.
- Adding a script to the allowlist is a change of trust and is reviewed as one.
- Dropping a capability from the list is safe only after every script is checked
  for the call that needs it; adding one widens every script at once.
- Narrowing to a profile per script group, or applying a `writable` list, would
  change this decision and needs a new ADR that supersedes this one.

## What to watch

- The list is at most 32 names and carries `CAP_SYS_ADMIN`, `CAP_SYS_MODULE`,
  `CAP_SYS_PTRACE` and `CAP_SETUID`; a review of the node profile starts there.
- The `ips-admin` profile of the IPS's own agent is a separate profile
  (`docs/OPERATOR.md`); this decision is about nodes.
