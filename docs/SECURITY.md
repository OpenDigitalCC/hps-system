# HPS security policy and threat model

This document is the security dimension's home: how to report a vulnerability,
the trust boundaries and threat model, and the current security posture. It is
a **skeleton** established at the open-source-regime baseline (8 July 2026) and
is expected to grow as the platform reaches a running state.

## Coordinated vulnerability disclosure

If you find a security vulnerability in HPS, please report it privately rather
than opening a public issue:

- Email the maintainer at the address in the repository metadata / `LICENSE`
  copyright line, with subject prefix `[HPS SECURITY]`.
- Include the affected component, a description, and reproduction steps where
  possible.
- Please allow a reasonable period for a fix before public disclosure.

There is no bug-bounty programme. Reports are handled on a best-effort basis
consistent with the open-source-steward posture in `docs/POLICY.md`.

## Trust boundaries

HPS provisions unattended machines over a network, so several boundaries are
inherent to the problem rather than defects:

1. **PXE / DHCP / TFTP.** By protocol, these are unauthenticated. Any host on
   the provisioning segment can request a DHCP lease and fetch the iPXE
   payload. The mitigation is network isolation: the provisioning network is a
   dedicated, isolated segment (see the container network notes and
   `docs/adr/0002`), not the general LAN.
2. **CGI boot manager and JSON API.** These parse client-supplied input (MAC,
   parameters) and are authenticated only by MAC address (`hps_origin_tag` /
   `X-HPS-MAC`), which is spoofable on the local segment. They must therefore
   never be exposed off the provisioning network.
3. **ctrl-exec (node setup/exec).** Post-enrolment node execution is over
   **mutual TLS** with per-node certificates issued by the IPS-hosted CA, and a
   per-node script allowlist (see *Node scripts under the executor*). This is the
   authenticated channel; it replaces the former MAC-trust node-join
   path. Enrolment is bound to provisioning state (`docs/adr/0002`).
4. **Keysafe secret store (`HPS::Keysafe`).**
   Keys are 32 random bytes from `/dev/urandom`, one file per host and name
   under `clusters/<cluster>/keysafe/` (directory 0700, files 0600, root only),
   never in the registry JSON, an image or a log. A directory or file that is
   group/world accessible, a symlink or owned by another uid is refused, never
   repaired silently. Keys reach a node only over ctrl-exec mTLS as the
   run's input (`input = raw`). Authorisation of destructive actions (pool
   create and destroy, pool detach and attach, zvol and workload destroy, host
   forget) is ctrl-exec's
   alone: its per-agent script allowlists and the operator API's auth hook
   decide who runs what (`docs/adr/0007`, owner ruling 2026-11-11). HPS keeps
   the refusals that protect data on their own merits: it wipes a disk that
   carries a signature only with an explicit `--wipe`, and refuses to destroy
   an exported or in-use zvol or a guest that is not shut off, or to forget a
   host that still holds a pool or a workload. `hps-storage <host> pool-detach`
   and `pool-attach` name the host, the pool, the action and the disk in the
   call itself (there is no signed approval to carry them; ADR 0007), and each
   refuses on the IPS and again on the node unless the pool is exactly what
   the verb needs (docs/STORAGE-FAULTS.md, "One disk out of a mirrored pool");
   the operator API logs the run with its arguments. The former Bash keysafe and its
   unauthenticated `keysafe_request_token` route are retired.

## Node identity at boot

A booting node is identified by its **MAC address on the dedicated
provisioning VLAN** (`$MAC`). The IPS looks the MAC up in the registry and
delivers that node's keys and identity from the registry; a MAC the registry
does not know is held (`STATE=HELD`) and boots only the audit image, never a
menu or an install. Once its audit is stored it waits at iPXE (a hold script that
carries only the MAC and the retry interval) until a role is assigned. Once running, the node authenticates with its ctrl-exec
identity (mutual TLS, per-node certificate issued by the IPS-hosted CA); the
MAC is not used as a credential after enrolment. No secret is part of a boot
image. Where the site requires it, MAC and port security are applied at the
switch, outside HPS.

A machine has one identity, not one per port (IPS-15). The registry keeps the
host under the MAC it first booted from (`hosts/<mac>.db`, the host key). The
audit lists the machine's physical NICs and intake records them in the host key
`macs` (`[{mac, ifname, driver, speed}]`, the host key MAC first). Every MAC
lookup goes through one helper (bash `host_resolve_mac`, Perl
`HPS::Registry->resolve_mac`), so a boot from any recorded port reaches the same
host, state, role and address. Rules:

- Which interfaces count: loopback never; virtual interfaces (veth, bridge,
  bond, vlan, tap, dummy) never. The audit's `net.nics` (read from
  `/sys/class/net` by the audit image) marks `physical` when a bus device sits
  behind the interface. The locally administered bit is not used to decide: a
  VM's virtio NIC (`52:54:00:...`) has it set and is the machine's real NIC. An
  audit without `net.nics` is read from `net.link` by interface name.
- The MAC index is computed from the registry on each lookup (a scan of the
  host directories; a MAC that is a host key needs no scan) and is never stored,
  so it cannot go stale and nothing edits it by hand.
- A MAC held by two hosts is refused at audit intake (409, logged); a MAC is
  never moved between hosts silently. `hps-onboard forget` on the other host
  frees its MACs, then the audit is sent again.
- An unknown MAC still becomes a new HELD host.
- dnsmasq gets one `dhcp_addresses` line per host, for ONE of its MACs
  (`mac,ip,name`): the one the host last network-booted from (`boot_mac_last`),
  and the host key MAC while none is recorded (`host_reserved_mac`). The host's
  other MACs still resolve to the host, but have no reservation and are answered
  from the pool. A machine with two ports up on the provisioning VLAN at once
  (the stock starter's NetworkManager asks DHCP on every port) therefore has the
  address on the port it booted from and a pool address on the other, and
  address conflict detection never fires. (Until 2026-11-27 the line listed every
  MAC, so both ports were offered the address, the boot port lost it to a conflict
  and dnsmasq then disabled the reservation for ten minutes: the node never
  paired.) `dns_hosts` is per host and is unchanged.
- The reservation follows the port that boots. When a network boot arrives from
  another recorded MAC of the host, the iPXE init handler records it as
  `boot_mac_last` and queues the root job `dhcp-follow` (the web server cannot
  signal dnsmasq or end a lease, ADR 0006), which sends the previous port's
  DHCPRELEASE (dnsmasq will not give an address another client still holds a
  lease on), rebuilds the DHCP and DNS files and reloads dnsmasq (SIGHUP, no
  restart), and the handler waits for it, bounded (`HPS_DHCP_FOLLOW_WAIT`, 20 s),
  before the boot goes on to the kernel. An ordinary boot from the reserved port
  changes nothing and reloads nothing.
- Only a MAC the registry already records for the host (its key or a recorded
  `macs` entry) can become its reserved MAC: `boot_mac_last` is written only for
  such a MAC, and `host_reserved_mac` ignores any other value. An unrecorded MAC
  becomes a new HELD host of its own and takes nothing from another. A MAC can
  still be claimed by a machine that forges it, as before (the provisioning VLAN
  is the boundary, below); the any-port property is unchanged.
- The kernel parameter `hps.mac` stays the MAC that booted, so the
  `uplink: boot` network role follows the port actually used; the host key
  `boot_mac_last` records which port booted last. `hps-onboard show` lists all
  the MACs and accepts any of them.

The provisioning VLAN is the security boundary for this identity. Physical
breach – someone plugging a device into the provisioning network, or cloning
a node's MAC address – is **out of scope** for HPS; it is a physical and
network-security matter for the site.

## Threat model (STRIDE)

A structured pass over the trust boundaries above. Each item is either
mitigated, accepted-with-isolation, or an open hardening item.

**Spoofing.** MAC-based identity on the CGI/API surface is spoofable
(accepted; mitigated by segment isolation). ctrl-exec mTLS provides strong
identity post-enrolment (mitigated). The enrolment window is the exposure —
the registry-bound approver limits it (`docs/adr/0002`); an HMAC single-use pairing
ticket from `HPS::Keysafe` is the planned hardening if ever needed.
The enrolment window of a netbooted node starts when the boot server has served it its boot
image (`pair_window_at`; a host that never finishes the fetch gets no window) and lasts
`CTRL_EXEC_PAIR_WINDOW` seconds (default 300); ADR 0002, amendment 2026-12-09.

**Enrolment of a host HPS does not boot.** One other case pairs an agent: a machine
registered by hand (`hps-onboard add`, `STATE=UNMANAGED`, role `BSL`). It has no boot script, so
its window is one an operator opens (`hps-onboard pair-open <host>`, 60 to 600 seconds, one
pairing). The approver's other bindings are the same as for a netbooted node: the request's
source address is the registered address, its name is the host's FQDN, the host is not already
paired in this window. With no open window the answer is refused (`no_window`), never a
reboot request. The exposure is a LAN attacker answering from the registered address inside
an operator-opened window; the operator opens the window only when the machine is about to
run `agent-setup`, and a used window approves nothing more. The package set `agent-setup`
installs is verified by sha256 against its manifest, and apt is not allowed to fetch from
a mirror. See ADR 0002, amendment 2026-12-01.

**Tampering.** Config lives in a file-per-key JSON registry with locking; the
integrity of downloaded distro/package artefacts is checked with gpg where
signatures are available (partial — coverage is an open item). ctrl-exec runs
scripts with no shell and an allowlist, preventing argument-injection
tampering of node operations.

**Repudiation.** rsyslog centralises logs from the IPS and nodes; ctrl-exec
logs each run with a request id. Audit completeness is an open item.

**Information disclosure.** Cluster secrets and keysafe keys (`clusters/<cluster>/keysafe/`, 0700 root) live under the config tree; the SBOM and any
security artefacts are handled per the open-source-steward distribution
posture. No customer data is processed. Secrets in the tree should be reviewed
against least-exposure at each close-out.

**Denial of service.** The provisioning services are single-container and not
rate-limited; DoS resistance relies on segment isolation. An authoritative
DHCP server under host networking is a specific risk if the container is ever
attached to a non-isolated network — verify the interface binding before first
start.

**Elevation of privilege.** On Alpine nodes the agent has no unit sandbox (it
runs through `setpriv` as an unprivileged user with no capability and
`no_new_privs`), and scripts run under the same root executor and profile `node`
as on NixOS (`docs/BUNDLE.md`, the Alpine adapter). See *Node scripts under the
executor*.

5. **Operator access (the IPS's own ctrl-exec API; `docs/OPERATOR.md`).** A
   cluster is run only through its own IPS. The IPS's local ctrl-exec agent,
   `ips.<domain>`, listens on 127.0.0.1 only (`bind`, with `allowed_ips`
   as defence in depth) and
   is paired by the IPS itself, approving only a request carrying that name
   from 127.0.0.1. Remote operators reach the API only when the cluster key
   `operator_api_listen` names an address of the IPS: TLS on that address
   (self-signed certificate for the IP, pinned by the operator), never a
   loopback or wildcard bind. An operator credential is a 256-bit random
   token, shown once; the IPS keeps its SHA-256 (keysafe, and a 0640 digest
   file for the hook, which runs as the API user). The auth hook lets a
   credential run only the `ips-admin` scripts on `ips.<domain>` and ping that
   agent: never a node agent, another script, two hosts or a stored result.
   A credential bound to a tenant is narrower still: it may run only `hps-tenant`
   and `hps-tenant-define`, and only with its own tenant as the first argument
   (decoded from `ENVEXEC_ARGS_JSON`); `hps-tenant` then acts only on workloads
   carrying that tenant. A tenant's definition is held to an allow list (no host,
   pool, path, priority or HPS internal) and to its allocation, which only the
   operator sets (`hps-tenant-admin`, never open to a tenant credential); the
   definition is the run's input and is never logged (`docs/TENANTS.md`).
   A full operator may issue, list and revoke tenant-bound logins through the
   API (`hps-tenant-login-issue`, `hps-tenant-admin login-list`, `login-revoke`)
   and nothing wider: `hps-operator` stays root-only on the IPS, so no operator
   mints a full operator remotely; a login always has a tenant with an
   allocation; a revoke needs the login to be bound to exactly the named tenant
   and answers a full operator's or another tenant's name as an unknown one. The
   issued login file is allowlisted `output=confidential` (ctrl-exec returns it
   and stores and logs none of it) and no HPS log line carries it; who issued
   and revoked is a record (`ENVEXEC_CALLER_NAME`), never an authorisation
   (`docs/OPERATOR.md`).
   Every operator run is logged (operator, source, script, arguments). The
   `ips-admin` wrapper accepts only plain-token arguments (no metacharacters,
   no file names) and gives a tool stdin only for the four `input=raw` scripts,
   so the request context the agent writes to stdin (with the caller's token)
   never reaches a tool. Secrets (a BMC credential) travel only as ctrl-exec
   confidential input. HPS's own callers are unchanged: root on the unix
   socket, and `ced`, told from an API caller by `ENVEXEC_CALLER` (an operator
   call must also arrive on `ENVEXEC_LISTENER=tls`). The dispatcher sets
   `api_forward_token = no`, so the operator's token reaches the hook but never
   an agent. Needs ctrl-exec >= 0.14.7; with an older dispatcher the hook has no
   caller field, refuses operators (fail closed) and bring-up leaves the
   operator API off. With ctrl-exec >= 0.14.9 the hook also names the operator:
   on an allow for an operator call it prints one line, `caller=<name>`, on
   standard output (nothing else is ever written there, and nothing on a deny),
   and ctrl-exec gives the name to the script as `ENVEXEC_CALLER_NAME`, which
   the tools record as who asked. The name is a record only: no tool compares it
   with a tenant or an operator to allow anything, and no request field, argument
   or input can set it (ctrl-exec takes it from the hook's output alone and the
   agent exports it). Authorisation stays with the hook and each tool's own
   checks. ctrl-exec before 0.14.9 ignores the hook's output.

## State ownership

One system group, `hps`, owns the IPS state. The web user (`www-data`, to
which lighttpd drops for the CGI) is a member. Every writer runs with `umask 002`, and every
directory under the config base and the log base is setgid with group `hps`,
so the CGI can write the registry that root created and the reverse.
`supervisor_fix_state_permissions` re-asserts this at each start. The group is
a convention of the image, not of the host: HPS never relies on a host group
id. keysafe (`clusters/<cluster>/keysafe/`) is the exception: root-only
(0700), the CGI never reads keys, and the permission pass skips any path named
`keysafe`.

## Privileged actions on the IPS

The web user holds no dispatcher and no keysafe access. The CGI asks for a
privileged action by writing a job file into `clusters/<cluster>/jobs/new/`;
`bin/hps-jobs`, a root process under supervisor, runs it from a fixed table of
nineteen kinds (`%KINDS` in `lib/perl/HPS/Jobs.pm`): `pairing-window-open`, `pairing-window-ensure`,
`pairing-window-close`, `pairing-list`, `pairing-approve`; `storage-up`,
`storage-down`, `storage-trim-check`, `storage-status`; `net-up`; `workload-create`,
`workload-start`, `workload-stop`, `workload-status`, `workload-autostart`, `workload-autostart-retry`; `dhcp-follow`
(two MACs of a host: the DHCP reservation moves to the port it booted from, run in the fast lane); `pins-prune`; and
`state-push` (no arguments: `hps-state push`, which reads every file of the state set, keys included, and sends it to the
disk hosts over ctrl-exec; it needs root, which is why it is a job and not a call of the web user; a timer, `hps-state-sync`,
and the creation of a key queue it). `hps-jobs` validates the arguments again. Anything that can
write that queue (group `hps`) can request those actions, so group membership is
trusted as the web user is. Destroying a workload is not a queue
kind (owner ruling 2026-11-11, ADR 0007): it runs only as `hps-workload
destroy`, by root on the IPS or an operator through the operator API. See `docs/adr/0006-ips-privilege-split.md`.

## The copy of the IPS state

`hps-state push` sends the state of the IPS to the disk hosts (a paired registry host whose `TYPE` holds `BSL`) over the ctrl-exec
channel: mutual TLS, a per-agent allowlist (`bootstrap/allowlist`), and only the IPS can start a run. The state holds the keysafe, so a
disk host holds every pool key and credential in the cluster: that is the design (`docs/STATE.md`), as the pool keys are held by the IPS
already, and the state volume of a disk host is meant to be encrypted (`docs/STATE-KEYS.md`; the wiring comes with the bootstrap image). The push runs as root, from the `state-push` job or in the
process that creates a key; it refuses when it cannot read the whole set. The receiving script refuses unless its state volume is mounted, so
a copy never lands in the clear on the root filesystem of the bootstrap layer.


## Node scripts under the executor

Node scripts run as root with capabilities through the ctrl-exec executor;
the allowlist and the per-script arguments are the control, not the sandbox.
On NixOS images every HPS script is allowlisted under the profile `node`
(`run_as = root`, `no_new_privileges`, a fixed list of `CAP_*` names; no
`writable` list, so the filesystem is as on the console, with one difference:
the executor runs each script in a private mount namespace, so a mount a
script makes ends with it and is not seen by the next script. A script that
needs a mount to persist starts the unit that makes it, as `cnh-disk-prepare`
does with `hps-cnh-mount.service`, and reads mounts from PID 1's table with
`findmnt -N 1`). The scripts are the
readable manual runbook, so a `ced run` of `$SCRIPT` on `$NODE` does what the
same commands do by hand as root, and recovery by hand matches it. A script
reaches the profile only by being added to the allowlist in the image; `default`
stays the restrictive baseline for anything that names no profile. The control
directories of the agent stay read-only to every profile.

## Guest confinement

A guest is a QEMU process that runs as the unprivileged `qemu-libvirtd` user
with the seccomp sandbox, cleared capabilities and no namespaces, and, on top, an
AppArmor profile of its own that libvirt's `virt-aa-helper` generates when the guest
starts (`docs/CONFINEMENT.md`): QEMU may read and map the store, execute only its
own binaries and write only that guest's disks, log, pid and monitor socket.
`security_driver = "apparmor"` makes libvirtd fail to start rather than run
guests under the DAC model alone.

This is the same on a node booted from the stock starter (`docs/BUNDLE.md`
"AppArmor"). The kernel line the IPS issues carries `lsm=landlock,yama,apparmor,bpf
apparmor=1`; the profile text is one set of files read by the pinned images' nix
module and carried in the bundle; the role step loads the profiles and checks the
daemon's own profile is in the kernel's list before `libvirtd` starts. If the kernel
has no active AppArmor the compute role step fails with an error that says so and
`libvirtd` is not started: a starter node never runs guests unconfined by
default. The profiles come from the IPS with the bundle, over the provisioning
network, like every script (`STRATEGY.md` "Trust"). The parser and the abstractions
are upstream packages with their signatures checked.

## Verification method

Threat-model items are checked at close-out with the security tooling in
`rules/nonfunctional-close.md` (shellcheck security warnings, `gitleaks` /
`trufflehog` secret scans, the strict SBOM drift gate). OWASP ASVS Level 1 is
the intended verification companion once the platform runs end to end.

## Open hardening items (tracked)

- ctrl-exec privileged executor adoption for per-script sandboxing: the IPS's
  own agent runs the `ips-admin` scripts under the executor when the image has
  it (`docs/OPERATOR.md` "The local agent"), and as root without one on an older
  image. Proof on a real boot server is outstanding.
- gpg signature coverage for all downloaded artefacts.
- a second enrolment factor (an HMAC pairing ticket from `HPS::Keysafe`) on ctrl-exec pairing.
- audit-log completeness review.
