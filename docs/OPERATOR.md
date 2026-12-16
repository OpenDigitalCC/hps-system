# Operator access: every cluster manages itself

Every HPS cluster is run from its own IPS, through that IPS's own ctrl-exec.
An operator, a person or a lab, reaches a cluster only by calling that IPS's
ctrl-exec API with a credential the IPS issued, and runs the IPS's own tools
there. Nothing inside a cluster knows about anything outside it: no outside
dispatcher pairs with the IPS, and no outer HPS has access to it. Owner rulings
of 2026-11-11: "using inside c-e is better representation of how it would be
normally used - inside clusters are not aware of the outside world", and
"inside cluster should be fractal of outside".

## Fractal

The same IPS image, the same local agent, the same `ips-admin` scripts and the
same operator API exist at every level. The lab IPS, a nested cluster's inner
IPS (scale test `s1`, `s2`) and a real site are driven by the same calls:

```
hps-op --cred lab/secrets/s1-operator hps-onboard list
hps-op --cred lab/secrets/lab-operator hps-onboard list
```

Whatever works one level down works one level up, and on a real site.

## The pieces

| Piece | Where | What |
| --- | --- | --- |
| Local agent | the IPS, `program:ctrl-exec-agent` (supervisord, root, syslog) | the ctrl-exec agent `ips.<cluster DNS domain>` (one hostname rule, `docs/NAMING.md`), port 7446, listening on 127.0.0.1 only (`bind`) |
| `ips-admin` allowlist | `ips-admin/` in hps-system; agent `scripts.conf`, profile `ips-admin` | one thin wrapper per tool, all through `ips-admin/ips-admin-exec` |
| Operator API | the IPS's `ctrl-exec-api`, TLS on `operator_api_listen`:7445 | the API HPS already runs (unix socket for `hps-jobs`), with a TCP listener added for operators |
| Auth hook | `scripts/ctrl-exec-auth-hook.sh` (installed as `auth-hook-hps`) | an operator credential may run only `ips-admin` scripts on `ips.<domain>`; a credential bound to a tenant may run only `hps-tenant` and `hps-tenant-define`, for its own tenant |
| Credentials | `bin/hps-operator` on the IPS | issue (optionally for one tenant), list, revoke; the IPS keeps only a SHA-256 of each |
| Client | `bin/hps-op` anywhere with this tree and `ctrl-exec-cli` | runs one `ips-admin` script, prints its output, exits with its status |

## The local agent

At every IPS start with a configured cluster (`scripts/run-hps.sh`, step 4c,
`ce_ips_agent_bring_up` in `lib/functions.d/ips-admin-functions.sh`):

1. `/etc/ctrl-exec-agent` and `/var/lib/ctrl-exec-agent` are linked to
   `/srv/ctrl-exec/agent-conf` and `/srv/ctrl-exec/agent-state`, so the agent's
   key and certificate survive an image rebuild, like the dispatcher's.
2. The agent is installed from the dispatcher tarball (`install.sh --agent`)
   when `ctrl-exec-agent` is not on `PATH`.
3. `agent.conf` and `scripts.conf` are rewritten (HPS owns them):
   `port = 7446` (the IPS shares the host's network, where the host may run its
   own agent on 7443), `bind = 127.0.0.1` (the agent listens on loopback only;
   ctrl-exec 0.14.7) with `allowed_ips = 127.0.0.1` kept as defence in depth, `script_dirs` the `ips-admin`
   directory, and every `ips-admin` script under profile `ips-admin`.
4. If the agent has no certificate, or the dispatcher does not list it, the IPS
   pairs it with its own dispatcher: a 120 s pairing window, `request-pairing
   --dispatcher 127.0.0.1 --dispatcher-fingerprint <the dispatcher's own CA>
   --name ips.<domain> --background`, then the same non-interactive `approve`
   the node approver uses, guarded: only a pending request carrying exactly
   `ips.<domain>` and coming from 127.0.0.1 is approved (`approve <reqid> --ip
   127.0.0.1 --lookup-by ip --agent-port 7446 --read-timeout 900`); anything
   else is refused and left pending. The window is closed when the certificate
   has arrived. The read timeout (below) is also set on an agent already
   registered, at every start (`edit-agent ips.<domain> --read-timeout`).
5. `hps-operator export` restores the auth hook's credential digests from the
   keysafe.

The `ips-admin` profile (`run_as = root`, `no_new_privileges`) is applied only
when the image carries the ctrl-exec executor. The executor is built by
`install.sh --agent` from the 0.14.9 tarball when `gcc`, `libc6-dev` and
`libcap-dev` are in the image (hps-container's Dockerfile has them since
2026-11-30). In a container where systemd is not PID 1 `install.sh` installs no
unit and enables nothing; it only compiles `/usr/local/sbin/ctrl-exec-executor`.
HPS does the rest, at every start, only when that binary exists:

- `agent.conf` gets `executor_socket = /run/ctrl-exec-agent/exec.sock`
  (`ce_ips_agent_write_config`); the agent then hands every synchronous run to the
  executor. Async runs are refused while it is set (HPS makes none to this
  agent).
- supervisord runs `program:ctrl-exec-executor` (`ctrl-exec-executor serve
  <socket> agent.conf scripts.conf root`, root, priority 50 so it starts before
  the agent; `root` is the agent's user, the one peer the socket accepts). Its
  log lines are audit lines (tag `ctrl-exec-executor`).
- each script then runs under the profile: as root, no new privileges, a private
  mount namespace in which `/etc/ctrl-exec-agent` and `/var/lib/ctrl-exec-agent`
  are read-only, and only `PATH`, `HOME`, `USER`, `LOGNAME` and
  `ENVEXEC_CALLER_NAME` in its environment (`ips-admin-exec` already reads the
  HPS paths from `hps.conf`).
- the executor gives a script no capability its profile does not list, even as
  root, and only the groups `/etc/group` gives root. Root with no capability
  cannot open a socket or a file it neither owns nor shares a group with. So the
  profile lists `CAP_CHOWN`, `CAP_FOWNER` and `CAP_FSETID` (a rewritten file goes
  back to its owner and group; mode and setgid on state another writer made), and
  bring-up puts root in the groups `ctrl-exec` (the API socket, mode 0660) and
  `hps` (the registry, its locks and the logs) (`ce_ips_agent_root_groups`). A
  group that does not exist is named in the log and skipped.

An image without the executor is written as before: no `executor_socket`, no
program, the profile declared and not applied, and bring-up logs which of the two
it is. The container must be able to create a mount namespace (the HPS container
runs `privileged`); if it cannot, every run fails closed with a message naming
the executor.

## The `ips-admin` scripts

| Script | Calls | Narrowed to |
| --- | --- | --- |
| `hps-onboard` | `bin/hps-onboard` | - (every verb, among them `offered`, `adopt`, `ignore`, `unignore` and `roles`: a plain-token argument each, `--dry-run`, `--json`, `--ignored`, `--override-eligibility`; `offered` and `roles` are reads and stay open while the state is frozen) |
| `hps-cluster-config` | `bin/hps-cluster-config` | arguments only (no `apply FILE`: no argument names a file) |
| `hps-cluster-config sysadmin-key` | `bin/hps-cluster-config` | `list` and `remove <comment>` work as arguments; `add` needs a file or stdin, so it is run on the IPS (a fingerprint contains `/` for some keys, so remove those by comment) |
| `hps-cluster-config-apply` | `bin/hps-cluster-config apply -` | `--dry-run`, `--json`; the `key = value` lines are the run's input (`input=raw`) |
| `hps-bmc` | `bin/hps-bmc` | `status`, `sensors` (read-only: fans, temperatures and power), `storage` (read-only: the array controllers, logical and physical drives of an iLO), `list`, `set`, `select`, and the power verbs `on`, `force-off` and `console` (`off`, `reset`, `pxe-once`, `identify`, `credential` and `device` stay closed; a clean power-off is `hps-node power-off`) |
| `hps-bmc-credential` | `bin/hps-bmc credential` | the user and password lines are the run's confidential input (`input=raw`) |
| `hps-node` | `bin/hps-node` | `net-apply <host> [--dry-run] [--json] [--wait SECONDS]` runs `net-bridge-ensure` on a host that is up, for the networks its `nets` key lists, and exits with the script's own status (0, 5 a held-back untagged drop, 3, 1); `confinement <host> [--json]` is the check that no guest runs unconfined (read-only, `vm-confinement-report`, exit 3 names an unconfined guest); `journal <host> <unit> [--lines N] [--json]` reads one unit's journal on a node (read-only, `node-journal`; no unit allowlist, see `docs/QUICKREF.md`); the unit is a plain token to the gate; `capture <host> <interface> <seconds> [dhcp\|all]` samples the frames on one bridge, bridge port or VLAN interface (read-only, `net-capture`, at most 120 seconds and 200 lines); `net-replug <host> [--dry-run] [--json] [--wait SECONDS]` puts the taps of running guests back on their bridge (`net-guest-replug`; exit 0 when nothing failed, 1 when a NIC failed, see "A guest cut off from its bridge") |
| `hps-storage` | `bin/hps-storage` | `pool-detach <host> <pool> <disk-id>` and `pool-attach` (one disk out of a mirrored pool and back; the disk is a bare by-id name; `docs/STORAGE-FAULTS.md`), and `adopt-pool <to-host> --from <from-host> [--apply]` (the cluster VM of a disk host takes over the pool of its bare machine; a dry run unless `--apply`; `docs/BOOTSTRAP.md` "Taking over the host's pool"), and `controller show <host>` and `controller release <host> --slot N --drives A,B --confirm-drives A,B [--apply]` (the HPE Smart Array controller: a read, and two named drives released to the OS; dry run unless `--apply`; `docs/STORAGE-CONTROLLER.md`) |
| `hps-workload` | `bin/hps-workload` | - (its `define` has no definition to read here: the run's stdin is `/dev/null`, and it answers `no definition: the JSON definition is the input`; the tool for a definition is `hps-workload-define`, below) |
| `hps-workload-define` | `bin/hps-workload define <name>` | one workload name, `--dry-run`, `--replace` (of a workload that exists it is an edit: `docs/WORKLOADS.md`; no new admission), `--json`; the JSON definition is the run's input (`input=raw`) |
| `hps-issues-input` | `bin/hps-issues` | `resolve`, `note` or `open` with the text taken from the run's input (`input=raw`): `--by -`, `note <id> -`, `--summary -`; a whole sentence, any characters (docs/ISSUES.md) |
| `hps-pins` | `bin/hps-pins` | - |
| `hps-ips-check` | `bin/hps-ips-check` | - |
| `hps-cluster-launch` | `bin/hps-cluster-launch` | not an `ips-admin` script and not an operator API verb: the launch from a definition file is a local route (`hps-menu-local launch`, run in the boot server container), because the path of a file does not pass the plain-token rule; `hps-cluster-launch-input`, the form that would take the file as input, is not built (docs/CLUSTER-LAUNCH.md) |
| `hps-monitor` | `bin/hps-monitor run` | `run` |
| `ips-syslog-forward` | `bin/hps-syslog-forward` | `<ipv4> <prefix>`, `off`, `show` |
| `hps-repo` | `bin/hps-repo` | - (`seed` from the IPS's own cache only: a URL has a `/`; `--profiles a,b`) |
| `hps-state` | `bin/hps-state` | `generation` (no argument), `targets [--json]`, `status [--json]`, `push [--target HOST]... [--json]`, `freeze [--reason TEXT-TOKEN]`, `thaw` (no argument) and `replica-setaside HOST [--apply]` (one host name or MAC; a dry run unless `--apply`): the generation counter and the copy of the IPS state to the hosts of the bootstrap layer, the freeze of a cutover and the setting aside of a replica of a higher generation (docs/STATE.md, "Through the operator API" and "The freeze"). `push` is queued as the `state-push` job and waited for (`bin/hps-state-push-queued`). The receiver verbs (`receive`, `promote`, `archive`, `verify`), `manifest` and every `--root` or `--chunk-size` are refused: they belong on a bootstrap host. Open while the state is frozen: every verb except `replica-setaside --apply` |
| `hps-segment` | `bin/hps-segment` | `create <name> [--tenant T] [--over NET] [--json]`, `remove <name> [--json]`, `list [--tenant T] [--json]`, `show <name> [--json]`: the VXLAN segments of the cluster (docs/TENANTS.md, "Segments"); an operator's tool, never open to a tenant credential. While the state is frozen only `list` and `show` are open |
| `hps-dns-upstream` | `bin/hps-dns-upstream` | `show [--cluster NAME] [--json]`, `generate [--cluster NAME] [--dry-run] [--json]`: the cluster as the DNS upstream of its routers (docs/NETWORKING-DNS.md); an operator's tool, never open to a tenant credential. While the state is frozen only `show` is open |
| `hps-log` | `bin/hps-log` | `host`, `ips`, `events`, `audit`, `attention`, `dns`, `tenant`, `source`, `sources`, `usage` (read-only: the newest syslog lines of a host, of one source address (`source <ipv4>`) or of the IPS, the source addresses the IPS holds lines of and the host each belongs to (`sources`), the DNS query log (`dns --outside`: names outside the cluster's domain), the lines a tenant's forwarder sent (`tenant <name> [--host H]`; cluster key `syslog_tenant_forwarders`), the event lines, the audit records, and `attention`, whether anything needs attention in the last hour (exit 0 nothing, 10 attention, 11 could not read), and `usage [--json]`, what the log tree holds per class (files, bytes, oldest date) with the retention in force; secret lines redacted; `--min-level warning` (or `error`) for the warnings and errors only; docs/LOGGING.md) |
| `hps-metrics` | `bin/hps-metrics` | `last`, `series`, `usage` (read-only: hps-monitor's latest result and utilisation series per host, and what uses the cluster, per guest, in one call; docs/MONITORING.md) |
| `hps-key-servers` | `bin/hps-key-servers` | `list [--json]` (read-only: the key servers (Tang) the disk hosts of the bootstrap layer are wrapped for, each with whether it answers now (`GET <url>/adv` gives HTTP 200, checked from the boot server, 3 second timeout, and when), the hosts whose volume is wrapped for it, and per host its volume open or closed, its threshold, how many servers answer for it as the host sees them and from the boot server, and whether the volume opens at its next start. The host's view is `state-key-remote status` over ctrl-exec, the one fixed call `hps-bootstrap state-key HOST status` makes; a host not paired or not answering is named, not guessed. A server named in the cluster key `keyserver_recovery` has the role `recovery`: normally not running, so its not answering is expected. No key and no `state.jwe` is read; this is the source of the hps-browser's key server rows; docs/STATE-KEYS.md) |
| `hps-maintenance` | `bin/hps-maintenance` | `open --reason TOKEN [--scope all\|HOST[,HOST...]] [--until TIME]`, `close [--id ID]`, `show [--json]`: the declared maintenance window, a record that a stop is planned that changes no behaviour of the cluster (see "Maintenance windows"). `open` and `close` write the registry and are refused while the state is frozen; `show` works frozen |
| `hps-starter` | `bin/hps-starter` | `list`, `verify` (read-only: the starter and package repository this IPS holds, and whether every file still matches its manifest; never `sync` or `add-local`, which fetch or write; docs/STARTER.md) |
| `hps-issues` | `bin/hps-issues` | `list`, `show`, `open`, `resolve`, `note`, `retry` (the issue register: what the IPS found wrong, what it healed, what needs a human; texts as words after the options; docs/ISSUES.md) |
| `hps-tenant` | `bin/hps-tenant` | `<tenant> list`, `<tenant> status|start|stop|restart|create|destroy|show-definition <workload>`, `--json`, `destroy --forget`, `stop|restart --force`: the workloads whose tenant is exactly `<tenant>` and nothing else; one of the two scripts a tenant credential may run (docs/TENANTS.md) |
| `hps-tenant-define` | `bin/hps-tenant <tenant> define <workload>` | the tenant, then one workload name, `--dry-run`, `--replace` (of a machine that exists it is an edit, `docs/WORKLOADS.md`; admitted by the same script and arguments, no new allowlist entry), `--json`; the JSON definition is the run's input (`input=raw`); held to the allow list and to the tenant's allocation (docs/TENANTS.md); the other script a tenant credential may run |
| `hps-tenant-admin` | `bin/hps-tenant-admin` | `set <tenant> --mem-mib N --vcpus N --disk-gib N --workloads N --net NAME... [--host H] (--disk-host A --disk-host B | [--disk-host A] --single-copy)`, `show <tenant>`, `list`, `unset <tenant>`: the allocation of each tenant, with where its disks go: two disk hosts (mirrored), or one copy when single copy is chosen; and `login-list [<tenant>] [--json]`, `login-revoke <tenant> <name>`: the tenant-bound logins; an operator's tool, never open to a tenant credential (docs/TENANTS.md). The verb must come first; `login-issue` is refused here |
| `hps-tenant-login-issue` | `bin/hps-tenant-admin login-issue` | `<tenant> <name>`, no option: issues a login bound to the tenant (which needs an allocation) and prints the login file; allowlisted `output=confidential` so ctrl-exec never stores or logs it; never open to a tenant credential (docs/TENANTS.md) |
| `hps-console-password-reset` | `bin/hps-console-password reset` | no argument: makes a new password for the HPS Console web login (account `hpsconsole`, docs/OPERATOR-MENU.md), stores its hash in the replicated state (`hps-config/console-web.hash`), sets it on the account and prints it once on standard output (`user =` and `password =` lines); allowlisted `output=confidential` so ctrl-exec never stores or logs it; writes state, so it is refused while the state is frozen; not open through `hps-bootstrap ips-op`; never open to a tenant credential |
| `hps-bootstrap` | `bin/hps-bootstrap` | the hosts of the bootstrap layer, from a boot server that is not the developer's machine (docs/BOOTSTRAP.md). Admitted verbs: `deploy`, `update`, `disk-show`, `state-key`, `key-server`, `cluster-vm`, `host-vm-add`, `host-vm-change`, `host-vm-remove`, `host-vm-start`, `host-vm-stop`, `host-vm-resume`, `host-vm-list`, `host-vm-console`, `ips-net`, `ips-image`, `ips-seed`, `ips-carry`, `ips-resources`, `ips-status`, `ips-log`, `ips-op`, `ips-float`, `ips-state-target`, `image-list`, `image-prune`, `image-export`, `image-import`, `build --dry-run` or `build --rebuild-check`, and `sync --dry-run`. A host VM that libvirt paused is an open `host-vm-paused` issue (`hps-issues list`, docs/ISSUES.md), whose summary names `host-vm-list` and `host-vm-resume`. Refused with a line that says why: `ips-standdown` (it is run in the container of the old boot server, on its own machine), a real `build` and a real `sync` (long and heavy: run them on the boot server), `ips-op --input` (its form is `hps-bootstrap-ips-op-input`) and every option that names a path on the boot server: `--debs`, `--tree`, `--out`, `--work`, `--resources`, `--keyring`, `--extra` and `--ips-image-archive` (the refusal names the option). Each verb takes only the options of its own usage, by exact name (no abbreviation). Beyond the token rule, a key server URL of the exact form `http://<IPv4>[:port]` or `http://<name>.local[:port]` is the value of `deploy --key-server` and the words after `state-key HOST servers`, and nowhere else; the words after `ips-op HOST VERB` are the verb's own and meet the container's gate with the rule of `ips-op` (a token or an IPv4 CIDR). While the state is frozen only the reads and the dry runs are open: `disk-show`, `image-list`, `ips-status`, `ips-log`, `host-vm-list`, `host-vm-console`, `state-key HOST check\|status`, `key-server HOST status`, `build --dry-run\|--rebuild-check`, `sync --dry-run`, a verb that is a dry run unless `--apply` given without `--apply`, and `ips-op HOST VERB ...` when `VERB ...` would be open on a frozen gate; the call that is refused prints the freeze line and nothing runs. The caller's name reaches the tool in `ENVEXEC_CALLER_NAME` and the audit line carries `caller=<name>`, as for every tool |
| `hps-bootstrap-ips-op-input` | `bin/hps-bootstrap ips-op HOST --input VERB` | `HOST VERB [ARG ...]` with `VERB` one of `hps-workload-define`, `hps-issues-input` and `hps-cluster-config-apply`; the gate puts `--input` after the host. The input is the run's input (`input=raw`), at most 256 KiB, read by `hps-bootstrap` from its standard input and sent on as the input of the layer script `ips-op-input`; it is never an argument and never logged (docs/BOOTSTRAP.md, "Operator verbs in the container"). `hps-bmc-credential`, `hps-tenant-define`, `hps-tenant-login-issue` and `hps-bootstrap-ips-op-input` itself stay refused. Never open while the state is frozen |

`ips-admin-exec` passes the arguments through (the tools validate their own)
but only as conservative tokens: 1 to 256 characters of `A-Z a-z 0-9 _ . , :
= @ + -`, no `..`, and a `/` only inside an IPv4 CIDR such as `10.0.0.1/24` or,
for `hps-storage` only, in exactly the dataset forms `hps-storage` itself
accepts: `<pool>/enc`, `<pool>/enc/<name>` and `<pool>/enc/vm/<name>` (the
pattern `^[a-z][a-z0-9_.-]*/enc(/(vm/)?[A-Za-z0-9_-]+)?$`, `HPS::Storage`'s
`$DS_RE`); for `hps-cluster-config set keyserver_recovery`, key server URLs;
for `hps-bootstrap` only, a key server URL of the exact form
`http://<IPv4>[:port]` or `http://<name>.local[:port]` as the value of
`deploy --key-server` and as a word after `state-key HOST servers`; no leading
`/`, no empty part, no other directory; at most 64
arguments. A shell metacharacter, a space, a quote or a newline never
passes, and no argument can name a file. A value that does not fit (a
description with spaces, a URL, a JSON layout) goes through
`hps-cluster-config-apply`, whose input is not an argument; a workload
definition goes through `hps-workload-define` the same way. The tool runs in an
empty private directory with stdin `/dev/null`, except for the six `input=raw`
scripts (`hps-cluster-config-apply`, `hps-bmc-credential`, `hps-workload-define`,
`hps-issues-input`, `hps-tenant-define` and `hps-bootstrap-ips-op-input`). Without `input=raw` the agent writes the request context (the caller's
token included) to the script's stdin: it never reaches a tool. Each call logs
two syslog lines, tag `ips-admin`: the tool and its arguments, then its exit
status. The input is never logged.

Nodes are never driven directly: an operator drives them through the IPS tools
(`hps-node`, `hps-storage`, `hps-workload`), which use the IPS's dispatcher as
they always do.

## Operator credentials

On the IPS, as root:

```
hps-operator issue <name>     # prints the credential, once
hps-operator issue <name> --tenant <t>   # a credential bound to one tenant
hps-operator list [--json]    # names, issue times and tenants
hps-operator revoke <name>
hps-operator ca               # the API certificate, if the credential lacks it
```

A credential is a random token (`hpsop_` and 64 hex digits, 256 bits). The IPS
keeps only its SHA-256, in the keysafe (stored secret `operator-<name>`), and
cannot show the token again. The auth hook runs as the API's user (`ctrl-exec`),
which cannot read the root-only keysafe, so `issue` and `revoke` also rewrite
`/etc/ctrl-exec-dispatcher/hps-operators` (`<name> <sha256>` lines, and
`<name> <sha256> <tenant>` for a tenant credential, root:ctrl-exec 0640); the
keysafe is the record and `hps-operator export` rebuilds the file from it. A
revoked credential is refused from the next call.

There are two kinds of credential. A full operator credential (`issue <name>`)
may run every `ips-admin` tool of that cluster. A tenant credential
(`issue <name> --tenant <t>`) is bound to one tenant, a name of 1 to 32 of
`a-z 0-9 -` starting with a letter, and may run two tools, `hps-tenant` and `hps-tenant-define`, for that
tenant (docs/TENANTS.md); `hps-tenant-define` takes the definition of a workload as the run's input. The tenant is not a secret: it is kept in the keysafe
record beside the digest (`{"sha256", "issued", "tenant"}`), and the digest
handling is the same for both kinds. A record whose tenant is not a valid name
is no credential at all: it is not listed and not exported, so a damaged record
never turns into a full operator. A line of `hps-operators` with two fields is a
full operator, so an installation that predates tenant credentials keeps
working.

`issue` prints a credential file to keep, mode 0600, on the operator's machine:

```
name = <name>
agent = ips.<domain>
url = https://<operator_api_listen>:7445
token = hpsop_...
-----BEGIN CERTIFICATE-----
(the API certificate)
-----END CERTIFICATE-----
```

A tenant credential file has one more line, `tenant = <t>`, after `name`. `hps-op`
reads past it and a file without it works as before; the line is for the person
holding the file, and the IPS enforces the binding from its own record.

### What an operator can and cannot do with credentials remotely

`hps-operator` is root on the IPS only and is not an `ips-admin` script, so that no
operator can mint another full operator remotely. Through the operator API, with a
FULL operator credential:

- can: issue a login bound to a tenant (`hps-tenant-login-issue <tenant> <name>`),
  list the tenant-bound logins (`hps-tenant-admin login-list [<tenant>]`) and revoke
  one of exactly that tenant (`hps-tenant-admin login-revoke <tenant> <name>`). The
  tenant must have an allocation. The issued file is `output=confidential`: ctrl-exec
  returns it in the synchronous reply and stores and logs none of it; `hps-op` prints
  it on the operator's terminal and keeps nothing (save it with `> file`, mode 0600).
  The call is logged with its arguments and the caller's name, never the file.
- cannot: issue a full operator, or any login without a tenant, by any spelling of the
  arguments; list, revoke or replace a full operator's credential (the same answer as
  for a name that does not exist); revoke a login of another tenant; read a token or
  digest back; export or rebuild the hook's file.
- a tenant credential cannot run any of this: the hook lets it run `hps-tenant` and
  `hps-tenant-define` only.

A nested boot server therefore gets its first FULL credential at the console
(`cnh-ips-operator-init`, see Gaps), and every tenant login after that from the
outside, with no root access to it.

## The operator API

The cluster key `operator_api_listen` (group `operator`, default empty) is the
address of the IPS on which the ctrl-exec API listens for operators. Empty: no
TCP listener and no remote operator, as before. Set: at the next IPS start
`ce_api_bring_up` sets `api_port = 7445`, `api_bind`, `api_tls_cert` and
`api_tls_key` in `ctrl-exec.conf`. The certificate is self-signed for that IP
(`/etc/ctrl-exec-dispatcher/hps-api-tls.crt`, subjectAltName `IP:<address>`,
10 years, renewed 30 days before expiry or when the address changes; then
every operator needs `hps-operator ca` again); the operator verifies the API
against it. The address must be one of the IPS's own; a loopback or wildcard
address is refused and the listener stays off. The unix socket stays as it was.
To apply a change without restarting the IPS, run `hps-operator-api-apply` as
root on the IPS: the same bring-up, a check that `api_bind` is now the address
(exit 3 when the IPS left the listener off), then `supervisorctl restart
ctrl-exec-api`.

The hook (`scripts/ctrl-exec-auth-hook.sh`):

- unix socket: root only (unchanged; the job runner and `hps-run.sh`);
- the dispatcher CLI `ced`: allowed (unchanged). ctrl-exec 0.14.7 tells the
  hook who is asking: `ENVEXEC_CALLER` is `cli` for `ced` and `api` for a
  request the API serves, and `ENVEXEC_LISTENER` is `unix`, `tcp` or `tls` for
  an API caller (empty for `ced`). Both are set by ctrl-exec's code path, never
  from the request, so a local API caller that also appears as 127.0.0.1 is not
  taken for `ced`;
- the caller name: with ctrl-exec 0.14.9 or later an allowed operator call makes the hook
  print one line, `caller=<operator name>` (the name `hps-operator issue` was given, for a
  full and for a tenant credential), and ctrl-exec gives it to the tool as
  `ENVEXEC_CALLER_NAME`. The tools then record that name where they record a person:
  the `by` of a workload create, destroy, set and forget and of a tenant allocation,
  `hps-issues` filed, resolved, noted and retried by, `hps-onboard accept-move`, the
  job queue (`caller` in the job file and the `caller=` of the runner's start line),
  `hps-tenant`'s log lines (`(operator <name>)`) and the `ips-admin` syslog lines
  (`caller=<name>`). Root on the unix socket and `ced` name no caller, so a tool
  records who it did before (`SUDO_USER`, then `USER`, then a fixed word). The name is a record,
  never an authorisation. Before ctrl-exec 0.14.9 nothing changes: the hook's output is ignored
  and the tools record as before;
- an API caller must arrive on the TLS listener (`ENVEXEC_LISTENER=tls`); on
  any other listener it is denied. It must present a live operator credential (the request
  `token`). It may pass the API's pre-route check, ping `ips.<domain>`, and run
  an `ips-admin` script on `ips.<domain>`; nothing else (no node agent, no
  other script, no second host, no stored result). Each operator run is logged
  at `auth.notice`, tag `hps-auth-hook`: `OPERATOR run operator=<name>
  source=<ip> user=<claimed> agent=ips.<domain> script=<script> args=<JSON>`.
  Denials are logged as `DENY ...` with the reason.
- a credential bound to a tenant (a third field in `hps-operators`) may pass the
  pre-route check and ping `ips.<domain>`, and may run exactly two scripts,
  `hps-tenant` and `hps-tenant-define`, on `ips.<domain>`, and only when `ENVEXEC_ARGS_JSON`, decoded as
  JSON, is a non-empty array of strings whose first element is exactly its
  tenant. The value is decoded, never matched as text: leading or trailing JSON
  whitespace and a JSON-escaped spelling of the tenant (`\u0061cme` for `acme`)
  decide by what they decode to, and `acme-evil`, ` acme` and `acme\n` are not
  `acme`. An empty array, a value that is not an array, a nested array, an
  element that is not a string, text that does not decode and a value over 64 KiB
  are denied. Everything else the credential asks for is denied with code 3 and
  a `DENY` line naming `operator=` and `tenant=`; an allowed run is logged as
  `OPERATOR run operator=<name> tenant=<t> ...`. The hook fails closed in every
  tenant branch: a third field that is not a tenant name, a fourth field, an
  unreadable file and a missing `perl` all deny. The hook only binds the caller to
  its tenant; `hps-tenant` then authorises each workload by its own label. A full
  operator credential may also run `hps-tenant` and `hps-tenant-define`, for any
  tenant, and `hps-tenant-admin`, which no tenant credential reaches. The run's
  input (the definition) is never a variable of the hook, so no hook line can carry
  it. The reasons the hook gives avoid the words `hps-log` withholds (`t/329`).
- an older dispatcher (ctrl-exec < 0.14.7) sets neither variable. The hook then
  fails closed for operators (no caller is ever taken for an operator, so remote
  operator access does not work) and keeps HPS's own callers working: root on
  the unix socket, and `ced`, recognised by its parent process, which is not the
  API's request handler (the only remaining use of `/proc`). Bring-up also logs
  an error and leaves the operator API off.

## The client

```
hps-op [--ips URL] --cred FILE [--input] [--timeout S] [--json] <tool> [args...]
```

It runs `ctrl-exec-cli --url <url> --ca <the credential's certificate> run
ips.<domain> --script <tool> --json -- <args>`, with the token in the client's
environment (`CTRL_EXEC_TOKEN`, never an argument), and prints the tool's
stdout and stderr; its exit status is the tool's. When the call itself did not
complete the exit status says which way: 70 the call failed (the client could not run or
reach the API, or the API refused the token; nothing is known about the tool), 71 the
call was answered with no result (no result in the reply, or a result without a usable
exit status). 2 is usage or a refused credential file. The ips-admin tools use none of
70 and 71, so a caller can tell a tool's own failure (1 and the other tool codes) from a
failure of the call; `--json` prints the reply behind either. `--input` sends stdin as the
run's confidential input, for `hps-bmc-credential`, `hps-cluster-config-apply`,
`hps-workload-define`, `hps-issues-input` and `hps-bootstrap-ips-op-input`:

```
printf '%s\n%s\n' "$user" "$password" | hps-op --cred FILE --input hps-bmc-credential tch-003
hps-op --cred FILE --input hps-cluster-config-apply < s1.conf
hps-op --cred FILE --input hps-workload-define w1 < w1.json
hps-op --cred FILE --input hps-bootstrap-ips-op-input bsl-001 hps-workload-define w1 < w1.json
printf '%s\n' 'peer answering, checked by hand' | hps-op --cred FILE --input hps-issues-input resolve 20261112-001 --by -
```

A reason for `hps-issues resolve` that is a sentence goes this way only. The plain tool `hps-issues` takes tokens (letters, digits
and `_ . , : = @ + -`, no space), so a sentence given as an argument is refused with `argument N is not a plain token`; the
refusal now names `hps-issues-input`. `--input` goes before the tool name (`lab-op --input hps-issues-input resolve ID --by -`),
the text is the standard input of the call (up to 4096 bytes, newlines made spaces, a text that looks like a secret refused), and `-`
stands in its place.

A credential file readable by group or others, a plain `http://` URL, or a
credential without a certificate (and no `--ca`) is refused.

## A read-only browser view

`hps-browser` is a separate component with its own README: a live web view of
every cluster it is given. It shows whether each IPS is reachable, its last good
poll and its self-check, a tile for each machine the IPS has detected and a detail
panel for one machine. It reads only through each IPS's operator API, by running
`hps-op` with that cluster's credential and calling read verbs of the `ips-admin`
tools, so it holds no state the IPS does not have and changes nothing. It has no
operator login: it listens on `127.0.0.1` unless its configuration says
`lan_without_login`.

## Storage and workloads through the operator API

`hps-storage` and `hps-workload` are `ips-admin` tools, so an operator on an
inner IPS creates and destroys pools, zvols and workloads through that IPS's
operator API, with no step on the IPS itself. HPS asks for no approval of its
own (ADR 0007, owner ruling 2026-11-11): the operator credential and the auth
hook are the authorisation, and every run is logged (`OPERATOR run ...`, then
the `ips-admin` start and end lines). For example:

```
hps-op --cred FILE hps-storage sch-001 status
hps-op --cred FILE hps-storage sch-001 create s1 --disk ata-SSD_A --disk ata-SSD_B --dry-run
hps-op --cred FILE hps-storage sch-001 create s1 --disk ata-SSD_A --disk ata-SSD_B --disk ata-SSD_C
hps-op --cred FILE hps-storage sch-001 measure --dry-run
hps-op --cred FILE hps-storage sch-001 measure
hps-op --cred FILE hps-storage sch-001 destroy s1
hps-op --cred FILE hps-workload destroy t0 --dry-run
hps-op --cred FILE hps-workload suspend t0 --dry-run
hps-op --cred FILE hps-workload resume t0
hps-op --cred FILE hps-workload migrate t0 --to tch-002 --dry-run
hps-op --cred FILE hps-workload migrate t0 --to tch-002
hps-op --cred FILE hps-onboard forget 525400000009
hps-op --cred FILE hps-onboard forget 525400000009 --force
hps-op --cred FILE hps-onboard assign 525400000009 --type CNH --profile CONTAINER_HOST --os x86_64:nixos:26.05 --pin PIN --host-key boot_bridge=br-prov
hps-op --cred FILE hps-onboard set-key 525400000009 --host-key boot_bridge=br-prov
hps-op --cred FILE hps-onboard unset-key 525400000009 --host-key boot_console --dry-run
hps-op --cred FILE hps-onboard reservations --json
hps-op --cred FILE hps-onboard boot-mode 525400000009 --starter --dry-run
hps-op --cred FILE hps-onboard boot-mode 525400000009 --pinned
hps-op --cred FILE hps-onboard accept-move 525400000009 --dry-run
hps-op --cred FILE hps-onboard accept-move 525400000009
```

`--host-key NAME=VALUE` (repeatable) on `hps-onboard assign`, and `hps-onboard set-key`,
set an allowlisted host key: today `boot_bridge=br-NAME`, which a compute
host needs to carry VMs on the provisioning network (`docs/CLUSTER-CONFIG.md`),
and `boot_console=ttyS0` to `ttyS3`, the serial port that carries a netboot's
console (`docs/STARTER.md` "Seeing a starter boot").
`assign` writes it before the first converged boot; after `set-key` the node
needs a reboot. Any other key is refused. When `assign` gives a `TCH` or `BASE` host
no `boot_bridge` and the cluster layout has a network with `uplink` `boot`, it sets the
key to that network's bridge and prints a line saying so (`docs/CLUSTER-CONFIG.md`).

`hps-onboard unset-key <mac> --host-key NAME [--host-key ...] [--dry-run]` removes one of those
two keys again (the names `set-key` may set, and no others; no `=VALUE`), so the host goes
back to the default of that key. A key the host does not have is reported as not set.
`--dry-run` prints what would be removed and writes nothing; the node needs a reboot, as
after `set-key`.

`hps-onboard label-add <host> LABEL`, `label-remove <host> LABEL` and `labels [<host>] [--json]` (a MAC or a registry host name such as `tch-001`; an unknown name or one that more than one host has is refused) give a host labels, each `name` or `name=value`
(for example `gpu`, `nvme`, `location=rack-a`), and list them. A host's labels are two sets: those the operator set (host key `labels`) and those
the audit derived (host key `labels_audit`; today `gpu=<model>`, one for each model of display-class device of a GPU vendor in the PCI list the audit recorded, for example
`gpu=nvidia-a100-pcie-40gb`, and nothing else is probed; a host audited before keeps the bare `gpu` until its next audit or until `bin/hps-audit-labels <mac>` is run for it). The operator may add any label; a label that only the audit gives cannot be removed here (exit 3), because every audit derives it again.
A tenant's allocation lists the labels it may ask for (a bare `name` there stands for every value of it) and its definitions name the ones they need (`docs/TENANTS.md` "Labels"). A change of a label
takes effect at the next define: it moves and stops nothing that is defined.

```
hps-op --cred FILE hps-onboard label-add 525400000009 location=rack-a
hps-op --cred FILE hps-onboard label-remove 525400000009 location=rack-a
hps-op --cred FILE hps-onboard labels
```

`hps-onboard accept-move <mac> [--dry-run] [--json]` removes the way-back records of a host
(`boot_mode_previous`, `system_pin_previous`) once it has booted and paired since its move, so the
pins they name lose that reference. It deletes no pin and refuses (exit 3) a host that has not been
seen to work since the switch (`docs/STARTER.md`, "Accepting the move"). It is an open `hps-onboard`
verb; its event line names the user the tool runs as (`unknown` when none is set).

`hps-onboard reservations [--json]` reads the DHCP reservations the boot server generated
(`services/dhcp_addresses`) and prints, per host, its name and address, the MAC that holds the
reservation (the one the host last booted from, else its host key MAC), its other recorded MACs
(answered from the pool, so they never hold the host's address), and whether the file on disk
agrees with the registry: `ok`, `differs` (the file reserves the address for another MAC or
name, so the file is stale), `missing`, `no-file` or `no-address` (no HOSTNAME or IP, so no
line is made). Exit 0 when every line agrees, 1 when one differs or is missing. It is read only:
it regenerates and reloads nothing.

`hps-onboard forget` refuses a host with a pool, storage exports or workloads
recorded. `--force` forgets a host with a pool recorded anyway and discards the pool
entry with it (one `discarded` line); exports and workloads still refuse.

Zvols and exports take the dataset as an argument (`<pool>/enc/vm/<name>` for
a guest disk), which `ips-admin-exec` passes for `hps-storage`:

```
hps-op --cred FILE hps-storage sch-001 zvol-create c1/enc/vm/probe-a 1G
hps-op --cred FILE hps-storage sch-001 export c1/enc/vm/probe-a \
  --iqn iqn.2026-01.example.c1:probe-a --initiator iqn.2026-01.example.c1:tch-001 \
  --portal 192.0.2.10
hps-op --cred FILE hps-storage sch-001 unexport iqn.2026-01.example.c1:probe-a
hps-op --cred FILE hps-storage sch-001 revoke iqn.2026-01.example.c1:probe-a --initiator iqn.2026-01.example.c1:tch-001
hps-op --cred FILE hps-storage sch-001 vdev-online c1 virtio-c1-sch-001-d3
hps-op --cred FILE hps-storage sch-001 zfs-set c1/enc/vm/probe-a sync=disabled logbias=throughput
hps-op --cred FILE hps-storage sch-001 zvol-destroy c1/enc/vm/probe-a
hps-op --cred FILE hps-storage sch-001 pool-detach c1 ata-SSD_B
hps-op --cred FILE hps-storage sch-001 pool-attach c1 ata-SSD_B --wipe
```

`pool-detach` takes one disk out of a pool that is one mirror of exactly two healthy disks; the pool stays online on the other with
no redundancy (`status` says so and an issue stays open), and `pool-attach` is the way back (`docs/STORAGE-FAULTS.md`, "One disk out
of a mirrored pool": what is checked, what is left on the detached disk, which needs `--wipe` later).

`create` measures the disks and the new pool unless `--no-measure`; `measure` does it
for a host whose pool exists (`docs/CLUSTER-CONFIG.md` "I/O budget").

`zfs-set` changes only `sync` and `logbias`, on `<pool>/enc` or a zvol under
it; its `<prop>=<value>` tokens are plain tokens to the gate. New zvols take
the cluster keys `storage_zvol_sync` and `storage_zvol_logbias`
(`docs/CLUSTER-CONFIG.md` "Zvol write properties").

Give each disk as its bare `/dev/disk/by-id` name (`ata-...`, `nvme-...`,
`wwn-...`): `ips-admin-exec` passes no `/` outside an IPv4 CIDR, so the
`/dev/disk/by-id/` prefix is refused there (`hps-storage` accepts both forms
from a root shell). `create` takes 1 to 4 disks: one disk makes a plain
single-vdev pool, the normal storage-host shape (each SCH holds one disk; the
mirror runs across the storage hosts, one md leg per SCH, `docs/WORKLOADS.md`);
2 to 4 make one mirror of them all.
A disk that carries a pool label or a filesystem or partition signature is
refused unless `--wipe` is given, which wipes exactly the named disks; a
mounted disk, a disk with a holder or a member of an imported pool is refused
even with `--wipe`. Run `--dry-run` first: it prints the node calls and
changes nothing. A long `create` returns its output within the IPS agent's read
timeout (`ips_admin_read_timeout`, default 900 s).

Every pool carries one encrypted dataset, `<pool>/enc`: ZFS native encryption
(`aes-256-gcm`) with a raw 32-byte key from the keysafe, and every guest disk is a
zvol under it, so a pool cannot be created without encryption. The pool layout and
the dataset names stay visible. `--wipe` clears the ZFS label and the filesystem
signatures of the named disks (`zpool labelclear`, `wipefs`); that is metadata only
and does not erase the data. `destroy` and `hps-onboard forget` leave the key in the
keysafe, a pool created again on the same host reuses it, and `hps-storage <host>
forget-key` is the only command that deletes it (ADR 0005).

### Suspending a workload across a host reboot

`hps-workload suspend <name> [--vm <vm>]` saves each guest's memory to a file
on its compute host's pool and stops it; `hps-workload resume <name> [--vm
<vm>]` brings it back where it left off, also after the host rebooted. A long
CPU job survives a planned reboot this way. `--dry-run` prints the node calls.
A large guest takes minutes each way (about 10 minutes for 40 GB on the lab
pool). `start` and `stop` of a suspended VM refuse and point to `resume`;
`destroy` removes the saved state. See `docs/WORKLOADS.md` "Suspend and resume".

### Draining a host before a reboot

`hps-workload drain <host> [--dry-run]` marks a compute host not placeable and
stops or suspends its running guests by class (on a host with no storage pool
a guest that cannot be suspended is stopped, moved to another host the placement
chooses and started there, a tenant's within its allocation and an operator's workload among every usable host with room and its networks, the most free memory first;
`--dry-run` shows where each would go, and `undrain` does not bring it back); `hps-workload undrain
<host>` brings back exactly those and clears the mark. Both pass the
`ips-admin` gate as they are (the host is a plain token), so `hps-op --cred
FILE hps-workload drain sch-001 --dry-run` works. Exit 0 drained, 5 guests
still running (not ready for reboot), 3 refused; a host with no running guest
also exits 0 (`nothing-to-do` in `--json`). See
`docs/WORKLOADS.md` "Drain and undrain".

### Defining and creating a workload

A workload's definition is the file `workloads/<name>.json` in the cluster's
config directory (`docs/WORKLOADS.md`). An operator writes it with
`hps-workload-define <name>`, the definition being the run's input; it is
checked exactly as `create` checks a definition, the name must equal the
definition's `name`, an existing definition is replaced only with `--replace`,
and never while the workload exists (destroy it first). `hps-workload
show-definition <name>` prints the stored JSON. For example, a workload `w1`
on an inner cluster `c1`, one VM whose disk mirrors a local zvol on `tch-001`
with a LUN exported by `sch-001` (the `mgmt` network is in the cluster's
`network_layout`):

```
cat > w1.json <<'JSON'
{"name": "w1", "project": "c1",
 "vms": [{"name": "w1-app", "memory_mib": 2048, "vcpus": 2,
          "image": "debian-13-generic-amd64", "nets": ["mgmt"],
          "disks": [{"name": "root", "size": "20G",
                     "legs": [{"host": "tch-001", "pool": "c1"},
                              {"host": "sch-001", "iqn": "iqn.2026-01.example.c1:w1-root",
                               "portal": "192.0.2.10"}]}]}]}
JSON
hps-op --cred FILE hps-storage sch-001 zvol-create c1/enc/vm/w1-root 20G
hps-op --cred FILE hps-storage sch-001 export c1/enc/vm/w1-root \
  --iqn iqn.2026-01.example.c1:w1-root --initiator iqn.2026-01.example.c1:tch-001 \
  --portal 192.0.2.10
hps-op --cred FILE --input hps-workload-define w1 --dry-run < w1.json
hps-op --cred FILE --input hps-workload-define w1 < w1.json
hps-op --cred FILE hps-workload show-definition w1
hps-op --cred FILE hps-workload create w1 --dry-run
hps-op --cred FILE hps-workload create w1
hps-op --cred FILE hps-workload start w1
```

To change it later: `hps-workload destroy w1`, then `hps-workload-define w1
--replace` and `create` again. The same holds for a VM's guest `seed`
(`docs/WORKLOADS.md` "A guest seed"): the seed travels inside the definition
(the `hps-workload-define` input), `create` writes it onto the fresh disk
(`vm-seed-write`, the seed as that node run's input), and cloud-init reads it
once, so a changed seed needs destroy, define `--replace` and create.

A machine of the cluster itself may be given a whole disk of its compute host (`"disks": [{"name": "data", "host_disk": "<name under /dev/disk/by-id/>"}]`) or no disk at all when it boots from the network. HPS never writes to such a disk; the node refuses a disk that is mounted, held, in a pool or an md array, a partition, or already given to another machine, at create and before every start, naming why (`docs/WORKLOADS.md` "A whole disk of the host, and a machine with no disk"). `hps-workload status` shows it as `host disk <name>: <id>`, with whether the host still has it.


The base is registered like any host, with the role word `BASE` alone (`hps-onboard assign <mac> --type BASE --profile STARTER --os x86_64:nixos:26.05`). It runs the machines of the cluster itself (those that boot from the network, with a whole disk of the host or none), holds no pool, and is never chosen for a tenant's machine: `hps-tenant-admin set` refuses it as `--host` or `--disk-host`, placement, move and drain leave it out, and `hps-workload capacity` lists it apart. After it boots and pairs its machines start without anyone there, storage hosts before compute hosts (`docs/WORKLOADS.md` "The base").

### Listing workloads, images and free guest memory

`hps-workload list [--project P] [--json]`, `hps-workload images [--json]` and
`hps-node resources <host>` (its `COMMITTED` line) are read-only and open
through the `ips-admin` gate like `status`:

```
hps-op --cred FILE hps-workload list --project odoo-test
hps-op --cred FILE hps-workload images --json
hps-op --cred FILE hps-node resources sch-001
```

In the `hps-node resources` output the `GUESTS` line says both: `memory_mib` is the memory the running guests have now and `memory_max_mib` the sum of the maximums they can be ballooned up to (a machine defined with `memory_max_mib`); the `COMMITTED` line counts the figures now of every defined guest, so `GUESTS memory_mib` and `COMMITTED` agree for machines that run, and `memory_max_mib` is checked against the `host_memory_max_ratio` ceiling, not against the host's guest memory.

`hps-node journal <host> <unit>` is read-only too and open through the gate; a unit name with dots and
dashes (`libvirt-guests.service`) is a plain token, a path or a shell character is refused there. Every
line it prints passes the redaction `hps-log` applies (`docs/LOGGING.md`, "Redaction"), on the IPS:

```
hps-op --cred FILE hps-node journal tch-004 libvirt-guests.service --lines 50
```

`hps-node disks <host> [--json]` reads the disks of an assigned, running NixOS host as it has them now, with no outage and no change: it is
read-only and open through the gate. `hps-onboard show <host>` prints the audit of the host's first held boot, and a drive released or added
later (a controller changed to HBA mode, a disk pulled) is not in it; `hps-node disks` is the read for that. Per disk it prints the by-id name,
size and model as the audit does, then the serial, whether it is rotational, the partition table, what is on it (filesystem and md signatures,
pool labels) and what uses it now (a mount, an array, an imported pool, a machine). It does not store anything: the audit that
`hps-onboard show` prints is as it was. `--json` prints `{host, collected_at, disks[{name, by_id, best_by_id, size, model, serial, rotational,
pttype, content, in_use}], rc, stderr}`. A host whose image has no `node-disks` (it has not refreshed its bundle: `hps-node bundle-refresh <host>`)
is told so and exits 1. A layer host (TYPE BSL) is read with `hps-bootstrap disk-show <host>`.

```
hps-op --cred FILE hps-node disks sch-001
```

The node script reads each text it collects (the output of `lsblk -O -J` of a real host is hundreds of kilobytes) through files, never as a command
argument, and prints nothing but the document: no trace of the commands it ran.

`hps-node bundle-refresh <host>` is the operator form of `hps-run <host> bundle-refresh`: the node fetches its current bundle
(`docs/BUNDLE.md`). It changes the node, not the registry, and records one event line naming you. The call lasts as long as the fetch,
so give `--timeout`:

```
hps-op --cred FILE --timeout 900 hps-node bundle-refresh tch-004
```

A refresh that changes a NixOS node's allowlist or its agent restarts the node's agent and executor while the call runs, and the call is cut
(`executor closed before responding`). That cut is the refresh working, so the verb does not report it: it reads the bundle id the node runs
(`bundle-refresh status`, `BUNDLE id=<id>`) before the call and again after the cut, every 5 seconds for at most 90 seconds in all, and ends
`BUNDLE-REFRESH ok HOST: ... (the node restarted its agent and cut the call; it runs bundle ID)` when the node runs another bundle, with no alert
line. A node that told no id before (its bundle is older than this word) counts as refreshed when it now answers the word. It ends
`BUNDLE-REFRESH failed HOST: ... did not report another bundle id within 90s` and raises the alert only when the node does not. Any other failure
of the call is reported at once. `--json` adds `cut`, `verified` and `bundle_id`.

`hps-node confinement <host>` is read-only and open through the gate, on a pinned or a starter node; its exit
status is the check (0 every running guest confined or none running, 3 at least one not, 1 it could not be read):

```
hps-op --cred FILE hps-node confinement tch-004
```

`hps-node capture <host> <interface> <seconds> [dhcp|all]` is read-only and open through the gate: a bounded
sample (1 to 120 seconds, 200 header lines) of the frames on one bridge, bridge port or VLAN interface of a node,
from the node script `net-capture`. It is how an operator sees what a guest's tap carries without a shell on the
node. The call waits for the capture, so the operator call takes a `--timeout` above the seconds:

```
hps-op --cred FILE --timeout 150 hps-node capture sch-001 br-prov 120 all
```

`hps-node carry-in <cnh-host> [--dry-run] [--no-restart] [--no-ctrl-exec] [--wait SECONDS]` is open through the gate (it is a
verb of `hps-node`, which the gate passes whole; the value after `--image` may hold `/`, as an image reference
does). It carries the current hps-system tree of the IPS into the inner boot server on a container host of the
cluster and restarts that inner boot server on it, with no pin or node image: `docs/CONTAINER-HOST.md`
"Carrying new code to an inner boot server" has the steps, what each result line proves and what a retry does.
The call can take minutes (the fetch, the restart and the wait for the answer), so give `hps-op` a `--timeout`
above the verb's `--wait` plus the run limit of a node call:

```
hps-op --cred FILE --timeout 1500 hps-node carry-in cnh-001 --dry-run
hps-op --cred FILE --timeout 1500 hps-node carry-in cnh-001
```

`status <name> --json` carries each VM's DHCP-lease addresses. See
`docs/WORKLOADS.md` "Finding workloads, images and addresses".

### Reading a guest's console

`hps-workload console <name> [--vm <vm>] [--lines N]` prints the tail of a
VM's serial console log (`vm-console-log` on its compute host; read-only). It
is open through the `ips-admin` gate like `hps-workload status` (every
argument a plain token), so an operator reads a guest's console with no
network path to the guest:

```
hps-op --cred FILE hps-workload console w1 --vm w1-app --lines 20
hps-op --cred FILE hps-workload console w1 --json
```

The scale test's board (`lab/scale/board.pl`, lab-only) reads each probe's
`PROBE` line this way.

## Adopt, audit, role

A machine that boots from the IPS and is not in the registry is handled by the cluster key `onboard_new_machines` (`offer` or `audit`; `docs/CLUSTER-CONFIG.md`).

`audit` (the answer when the key is unset)
: The machine is registered HELD and boots the audit image at once, limited by `audit_max_concurrent`. This is the behaviour before the key existed.

`offer` (written by `cluster-bootstrap.sh` into a cluster it creates; `--onboard-new-machines audit` writes `audit` instead, and `--audit-max-concurrent N` writes `audit_max_concurrent`)
: The machine is registered OFFERED, with the time first seen, the address it asked from and a request count. It is answered with a hold script that prints `HPS: <mac> is offered; waiting for the person to adopt or ignore it (retry in N s)`, sleeps `hold_retry_seconds` and asks again. It is not audited. One `notice` event line (`node`, `offered`) is logged at the first request.

States and moves
: OFFERED to HELD by `hps-onboard adopt <mac|all>`; OFFERED or HELD to IGNORED by `hps-onboard ignore <mac>`; IGNORED to OFFERED by `hps-onboard unignore <mac>`. Each machine moves on its own, so two adopts are independent and `all` adopts every offered machine. `hps-onboard forget` removes an offered or ignored record. A move not listed is refused with exit 3 and a line saying why.

Ignored
: Every boot request of an IGNORED machine is answered with the way back to its own disk: the firmware is handed the boot (UEFI leaves the script with a failure status, BIOS with a plain exit), the answer an installed host gets. Nothing is written per request; one log line a day is written.

Audit and role
: After an adopt the machine is audited as before. `hps-onboard roles <host>` then lists every role (`sch`, `tch`, `base`, `cnh`, `bld`, `bsl`, `tch-docker`, `drh`) with `eligible`, `available`, `why` and the file and line of the rule, from the facts of the audit (disks, hardware virtualisation, memory, NICs, GPUs). A storage host needs a whole disk, a compute or base host needs `vmx` or `svm`, a layer host needs a boot disk of 25.5 GiB or more, a Docker host and a DRH are not available (the DRH is not designed yet). A machine with no current audit is refused.

Assign under `offer`
: `assign` refuses an OFFERED or IGNORED machine, a machine with no audit, and a role the audit rules out (exit 3). `--override-eligibility` assigns the role anyway and logs it. Under `audit` the check is a note only, so a running cluster assigns as before.

Hardware labels
: Each audit sets labels in the reserved `hw-` namespace on the host: `hw-virt`, `hw-disks=N`, `hw-nvme`, `hw-nic10g`, next to the existing `gpu=<model>` (a discrete GPU). They are rewritten at every audit, show in `hps-onboard labels`, and `label-add` and `label-remove` refuse the `hw-` names.

```
hps-op --cred FILE hps-onboard offered --json
hps-op --cred FILE hps-onboard adopt 525400000009 --dry-run
hps-op --cred FILE hps-onboard adopt all
hps-op --cred FILE hps-onboard ignore 525400000009
hps-op --cred FILE hps-onboard unignore 525400000009
hps-op --cred FILE hps-onboard roles 525400000009 --json
```

## A host HPS does not boot: register it, open its window, run `agent-setup`

A plain Debian 13 machine that HPS does not netboot (a "bootstrap layer" host, role `BSL`) can
have a ctrl-exec agent paired with the IPS. On the IPS, as an operator:

```
hps-onboard add <mac> --type BSL --hostname bsl-001 --ip 10.99.1.40     # or --type BSL,BASE
hps-onboard pair-open bsl-001 --seconds 300
hps-onboard show bsl-001            # Pairing window: OPEN, <n> s left
```

`add` registers the host with `STATE=UNMANAGED`, `added_by`, `added_at`, and regenerates the DHCP
reservation and the DNS name. It is refused for a MAC already in the registry, a name or an
address another host, a DHCP reservation, a workload NIC or an unexpired lease holds, an address
outside the provisioning network, and any type but `BSL` or `BSL,BASE`. `BSL,BASE` (either order) is the bootstrap layer host that also carries the base's machines: its pairing queues the `workload-autostart` job that a plain `BSL` host does not get (`docs/BOOTSTRAP.md`). The host is never offered a network
boot. `pair-open` is refused for every other state with the line that such a host pairs when it
boots. The window is 60 to 600 seconds (default 300), belongs to that host and serves one pairing.

## A base host that becomes a bootstrap layer host: retype it, release its workloads

A machine that network-boots the starter as TYPE `BASE` and runs its machines as workloads is deployed as a bootstrap layer host (`BSL,BASE`) that
runs them as host VMs. Its record is changed in place; it is not forgotten and added again, which would lose the BMC keys, the audit and the
agent registration. The order of the whole move is in `docs/BOOTSTRAP.md`, "Moving a base host to the layer". The two verbs of the operator:

```
hps-workload stop W; hps-workload release W --dry-run; hps-workload release W
hps-node power-off HOST
hps-onboard retype HOST --type BSL,BASE            # a dry run: every key, old and new, and what is kept
hps-onboard retype HOST --type BSL,BASE --apply
```

`release` removes the workload record and the libvirt definition of a machine whose every disk is a whole disk of the host (or that has none), and
keeps the stored definition, the disks, the host record and the reservations. `retype` sets `TYPE` and `STATE UNMANAGED` as `add` does, keeps what is
still true of the machine and resets the pairing, the init results and the OS and profile of the starter, which it records in `retype_prev`.
`retype` refuses a host that has workloads recorded on it (it names them), a host that is not known to be powered off (`hps-node power-off` records
it; without that record say `--powered-off`: the product cannot read the power of a machine) and any change other than `BASE` to `BSL,BASE` and back.
`hps-onboard retype HOST --type BASE --apply` is the way back while the host has no host VMs: the host network-boots the starter as before. Both are
open through the operator API like their neighbours.

Several hosts can have a window open at once: a window is the host's own record, and the dispatcher's
pairing listener is one shared process that can neither tell its remaining time nor be extended.
`pair-open` therefore makes the listener last to the end of the longest window open: it starts it when
it is off, leaves it when HPS noted that it lasts long enough, and otherwise restarts it for the longest
remaining window, after waiting up to 20 s (`CTRL_EXEC_PAIR_RESTART_WAIT`) for an approved pairing to be
handed over to its agent (a restart would lose it); if one is still being handed over it makes no
restart, takes back this host's window and says so (exit 6 of the hook): run it again in a minute. A
pairing leaves the listener on while another host's window is open and unused. Through the job runner
(not root) the listener is only started, as before. The pairing listener reads `dispatcher.key`, which ctrl-exec keeps `0600`
for its own user: a caller that cannot read it (the ips-admin profile of the IPS's agent is uid 0 with three capabilities and no
`CAP_DAC_OVERRIDE`, which is what `hps-onboard` runs under) asks the job runner for the whole of it, the job `pairing-window-ensure`,
which runs the hook's `pair-window` as full root. The key's mode is never changed.

On the machine (as root, with the bootstrap kit unpacked, `docs/STATE.md` "The bootstrap kit"; the boot server writes it at every start with `bin/hps-bootstrap-kit`):

```
agent-setup --ips 10.99.1.1 --mac 52:54:00:aa:bb:cc --name bsl-001.lab.hps \
    --packages-url http://10.99.1.1/packages/bsl-base/1
```

It installs the package set from the IPS's own HTTP (every file checked against its manifest,
apt allowed no mirror), installs the ctrl-exec agent, writes its allowlist, requests pairing and
waits for the IPS's answer. `agent-setup --status` says what is installed and paired. A refusal
with reason `no_window` means no window is open: run `pair-open` again and repeat the command.
`hps-onboard forget <mac>` removes the host and its agent registration.

The answer codes of a pairing request (`reason` in the JSON body) are `paired` (200),
`pending`, `unknown_request`, `no_request` (503, retry), `outside_window` (410, a netbooted node
reboots: it asked after its window, which starts when the IPS has served it its boot image, or before one started), `refused`, `reboots_exhausted` (403) and, for a host registered by hand, `no_window`
(403: open its window).

## The copy of the state to the bootstrap hosts

`hps-state generation | targets | status | push [--target HOST]... [--json] | freeze [--reason TEXT-TOKEN] | thaw | replica-setaside HOST [--apply]`
through the operator API shows and drives the copy of the IPS state to the paired hosts of type `BSL` (docs/STATE.md "Through the operator API"
and "The freeze"). `push` is run by the root job runner, not by the API's own profile, because it reads the whole state set. `freeze` and `thaw`
stop and end every change of the state for a cutover; `replica-setaside` moves a replica of a higher generation than the boot server's on one host
to the archive, so that the next push is taken as a first copy (a dry run unless `--apply`, refused while the state is frozen). The receiver verbs and anything with `--root` are not open here: they belong on a bootstrap host.
## Changing a host's switch port from access to trunk

A running host's switch port is moved from an access port (one VLAN, untagged) to a trunk (several
VLANs, each tagged). The host carries provisioning on a tagged sub-interface of its boot NIC
(`<bootnic>.<vlan>`) next to the untagged one, so the switch can be changed at any moment: before,
during or after it, the host keeps its connection to the IPS. The layout fields are in
`docs/CLUSTER-CONFIG.md` ("Provisioning on a trunk port"). Every step below can be repeated.

What this version does not do: a host still BOOTS untagged. At every boot `hps-net` builds the
provisioning bridge on the boot NIC with no tag, the kernel command line carries no VLAN, and
firmware and iPXE send and expect untagged frames. A port whose untagged frames no longer belong
to the provisioning VLAN (the switch's native or untagged VLAN is another one, or none) therefore
cannot netboot the host: it will not get a DHCP answer or an image. A host that is up and paired
carries on over the tagged path; a host that reboots on such a port does not come back until the
port is changed back or the untagged frames are put on the provisioning VLAN. Do not reboot a
host on a trunk whose untagged frames are not the provisioning VLAN. Keep the native VLAN of the
trunk on the provisioning VLAN, or leave it unset only for hosts that will not reboot meanwhile.

Do not put the same VLAN on the trunk as the provisioning VLAN both tagged and as the untagged
(native) VLAN: the host's bridge joins its two ports, and a switch that connects the tagged and
the untagged side of one VLAN gives the frames a loop. Use one or the other, then `drop`.

The host's `nets` key must name the provisioning network (`hps-onboard nets <mac>` shows it;
`--attach prov,...` replaces the list), since `net-bridge-ensure` builds the networks that list names.

1. In `network_layout`, give the provisioning network the tagged VLAN and leave the untagged
   side as it is:

   ```
   "prov": {"cidr": "10.100.1.0/24", "bridge": "br-prov", "purpose": "provisioning",
            "uplink": "boot", "vlan": 110, "untagged": "keep"}
   ```

   Set it with `hps-cluster-config set network_layout '<the whole object>'`; the validator
   refuses a `vlan` another network already uses, and `untagged` without a `vlan`.

2. Apply it to the host, as an operator (no root shell on the IPS is needed):

   ```
   hps-node net-apply <host> --dry-run
   hps-node net-apply <host>
   ```

   `net-apply` runs the node script `net-bridge-ensure` on the host, which reads the host's `nets`
   key and the cluster's `network_layout` from the IPS itself, and prints one line per network the
   host's `nets` lists, as the node reports it. It reads the script's own exit status from the run's
   result (a plain `ced run` exits 1 for every exit but 0) and exits with it: 0 done, 5 the untagged
   drop was refused and held back (below), 3 a network was refused, 1 failed. `--dry-run` lists the
   networks and what the layout says of each and calls nothing; a name in `nets` that the layout does
   not hold is refused before any call. The script makes `<bootnic>.110`, gives it the bridge's MTU,
   brings it up and adds it to `br-prov` as a second port. The boot NIC stays a port, the bridge's
   address is never touched. The node applies it at every boot as well; `net-apply` is for a host
   that is up. Through the operator API it is `hps-op --cred FILE hps-node net-apply <host>`.

3. The person responsible changes the switch port to a trunk. Nothing is needed from HPS at that
   moment.

4. Read the result, as an operator:

   ```
   hps-node net-status <host>
   ```

   The section `=== boot bridge ===` says, for example:

   ```
   bridge br-prov ports: eth0 (untagged), eth0.110 (tagged, vlan 110)
   boot server 10.100.1.1 (52:54:00:aa:bb:01) learnt on: eth0.110 (tagged, vlan 110)
   ```

   `learnt on: eth0.110` means the boot server's frames now reach the host through the tag, so the
   switch change has taken effect. `learnt on: eth0 (untagged)` means they still arrive untagged
   (the switch is not changed yet, or not on this port); `not learnt` means the bridge has seen no
   frame from the boot server lately (the line is the forwarding table as it is now; nothing is
   probed). A read straight after the change may need a moment of traffic.

5. When the tagged path is carrying the host, take the boot NIC out of the bridge: set
   `"untagged": "drop"` in the layout and apply again (`hps-node net-apply <host>`).
   The script probes the boot server once and takes the boot NIC out of the bridge only when the
   boot server's MAC is learnt on the tagged port and not on the boot NIC. It then probes again
   over the tagged port, and puts the boot NIC back at once when the boot server does not answer.
   When it will not drop, it says why and changes nothing:

   ```
   network prov: untagged DROP REFUSED: provisioning still arrives untagged: the boot server
   52:54:00:aa:bb:01 is learnt on eth0, not on eth0.110; eth0 stays in br-prov, nothing changed
   ```

   or `the boot server was not seen`. `hps-node net-apply` shows that line under the network and
   exits 5 for it (the script's own status, `results[0].exit` 5): everything else was applied, the
   host is as it was. 0 is done, 1 a command failed, 3 a network was refused; a 1 or a 3 is
   reported ahead of a 5. Repeat the step after the switch has been changed, or when
   `net-status` shows `learnt on: eth0.110`.

   `networkd` or NetworkManager may put the boot NIC back into the bridge when the link goes down
   and up (the switch change itself does that): the host is then at `keep` again, which is safe.
   Apply again to drop it again.

The way back:

1. `"untagged": "keep"` in the layout and apply: the boot NIC is put back into the bridge (this
   is refused if the boot NIC holds an address of its own or belongs to another bridge).
2. The person responsible changes the switch port back to an access port.
3. Take `vlan` (and `untagged`) out of the provisioning network and apply: the tagged port is taken
   out of the bridge and `<bootnic>.110` is deleted. This is refused, with the reason, while the
   boot NIC is not a port of the bridge: removing the tagged port then would cut the host off, so
   go through step 1 first.

Other VLANs of the trunk need nothing new: they are ordinary `vlan` networks (`<bootnic>.<vlan>`
in a bridge of their own) and live next to the provisioning VLAN on the same boot NIC.

## A guest cut off from its bridge

A guest's tap device is a port of its bridge only for as long as the bridge device lives. When the bridge
is taken down and made again (on a NetworkManager host, each failed activation of the boot bridge
profile does it, for example when the boot server was away for longer than the DHCP lease), every tap
falls off it: the guest runs and cannot reach anything. `hps-node net-status <host>` then shows the
bridge with `members: eno49` and no `vnetN`. The cluster shows it:

```
hps-issues list
<id>  open  warning  guest-nic-off-bridge:sch-001:web seen=1 guest-nic-off-bridge fix=net-replug guest=web host=sch-001
```

The issue is opened by the `guest_nics` check (`check_guest_nics`, `docs/MONITORING.md`) and its summary
names the verb that repairs it:

```
hps-node net-replug <host> --dry-run
hps-node net-replug <host>
```

For every running guest and every NIC whose source is a bridge, the node script `net-guest-replug` checks
that the tap is a port of that bridge; when it is not, it puts it back (`ip link set <tap> master <bridge>`)
and restores the NIC's VLAN port settings on a VLAN-aware bridge (the call `vm-start <guest> --vlans-only`,
which reads the `<hps:nic>` metadata `vm-define` wrote and sets what `vm-start` sets). One line per NIC,
`NIC <guest> <tap> <bridge> ok|replugged|failed <why>`, then
`NET-REPLUG <host> checked=<n> replugged=<n> failed=<n>`, then the verb's own line
`<host>: net-replug done|failed (exit N)`. It is idempotent (a second run finds every NIC `ok`) and
changes no bridge, address or route. Exit 0 when nothing failed, 1 when a NIC failed (a tap that does not
exist, a bridge that does not exist, `ip` refusing, or the VLAN settings not restored) or the node
answered nothing. `--dry-run` calls nothing; `--json` prints `{host, result, rc, nics[], summary, lines,
stderr, by}`. Through the operator API it is `hps-op --cred FILE hps-node net-replug <host>`. The issue
resolves itself at the next monitor tick that shows the guest on its bridge; an issue of a guest that was
stopped or removed is resolved by hand (`hps-issues resolve`).

To stop it happening again, `hps-node net-apply <host>` sets `ipv4.dhcp-timeout` to infinity on a
host whose boot bridge profile lacks it (`docs/VM-LIFECYCLE.md`, "A VM on the provisioning segment"); the
line it prints names what was set and says the running device takes it at its next activation.

## Maintenance windows

A maintenance window is the record that a stop is planned. It is a record and
nothing more: it changes no behaviour of the cluster. No issue is suppressed,
nothing is stopped or started by it, and no check reads it. A reader, such as
the browser, shows it, so a planned stop is not shown as a fault.

```
hps-maintenance open --reason dl360-move --scope all --until 2026-12-14T20:00Z
hps-maintenance open --reason sch-001-disks --scope sch-001,sch-002
hps-maintenance close [--id 20261214-001]
hps-maintenance show [--json]
```

`open` takes a reason of 1 to 64 characters of letters, digits and `_ . -`, a
scope (`all`, the default, or registry host names separated by commas; a name
that is not a registry host is refused and nothing is written) and an optional
`--until`, a UTC time in the future with the trailing `Z`, to the minute
(seconds are accepted). It is refused while a window is open. `close` closes the
open window; with `--id` it closes that window only. `show` prints the open
window, or says that none is open and prints the last closed one; a window whose
`until` time has passed is still open in the record, and `show` says
`(past its until time)`. The exit codes are 0 ok, 2 usage, 3 refused, 4 not found.

Each of `open` and `close` prints one line and logs one event line
(`kind=maintenance`, `state=open` or `closed`, notice):

```
MAINTENANCE open id=20261214-001 reason=dl360-move scope=all since=2026-12-14T17:00:00Z until=2026-12-14T20:00:00Z
MAINTENANCE closed id=20261214-001 reason=dl360-move since=2026-12-14T17:00:00Z closed=2026-12-14T19:30:00Z
```

The window is kept in two cluster keys, each one JSON object, `maintenance_window`
(the open one; absent when none) and `maintenance_last` (the last closed one):

```
{"id":"20261214-001","reason":"dl360-move","scope":"all","hosts":[],"opened_at":"2026-12-14T17:00:00Z","opened_by":"lab","until":null,"closed_at":null,"closed_by":null}
```

`scope` is `all` or `hosts`; `hosts` is the sorted list of host names when the
scope is `hosts`, else empty; `until` is a time or `null`; `closed_at` and
`closed_by` are `null` while the window is open. The id is the date and the
serial of that day, `001` for the first. `show --json` prints
`{"open": OBJECT|null, "last": OBJECT|null}` on one line.

Both writes go through the registry, as every write does: they move the state
generation and refuse while the state is frozen (`docs/STATE.md`, "The freeze").
A window is opened before a freeze and closed after the thaw. Through the
operator API `open` and `close` are open to a full operator credential, `show` as
well; a tenant credential runs only `hps-tenant` and `hps-tenant-define`. While
the state is frozen the gate lets `show` through and refuses the other two.

## Optional: forward the IPS's syslog

`ips-syslog-forward <ipv4> <prefix>` (`bin/hps-syslog-forward`) forwards
everything this IPS's rsyslog receives or logs to a collector over TCP 514,
host names as `<prefix>.<hostname>`, so one collector can hold several
clusters. It is an operator action and off by default: the cluster does
nothing of the kind by itself. It is kept in the cluster keys
`syslog_forward_host` and `syslog_forward_prefix`, so it survives a restart
(`create_config_rsyslog` writes it before the routing rules); `rsyslogd` is
restarted at once. `ips-syslog-forward off` stops it, `show` prints it. The lab
uses it to gather its clusters' logs on the lab IPS (it replaces
`lab/syslog-lab.pl --upstream`).

The other direction, a tenant's own collector forwarding to this IPS, is the cluster key
`syslog_tenant_forwarders` (`<address>=<tenant>`, `hps-cluster-config set`): the lines of that address are
filed under `tenant/<tenant>/` and read with `hps-log tenant <tenant>`; they never reach the cluster's views
(`docs/LOGGING.md`, "A tenant's forwarded lines"). It takes effect at a boot server start.

## ctrl-exec 0.14.7 is required

Operator access and the `ips-admin` agent use four things ctrl-exec 0.14.7
delivers (R-036). Bring-up reads the installed version
(`ctrl-exec-dispatcher --version`) and, when it is older or unreadable, logs an
error naming the requirement and leaves the operator API off:

- agent.conf `bind = 127.0.0.1` for the IPS's own agent;
- `ENVEXEC_CALLER` and `ENVEXEC_LISTENER` for the auth hook;
- a per-agent read timeout (`approve --read-timeout`, `edit-agent --read-timeout`)
  for the IPS's own agent only: the cluster key `ips_admin_read_timeout`
  (seconds, an integer 60..3600, default 900), applied at pairing and at every
  start, so a long tool run (publish, storage) returns its output. Node agents
  keep the dispatcher's global `read_timeout`;
- `api_forward_token = no` in the dispatcher's ctrl-exec.conf, written by
  bring-up, so the operator's token (the request `token`) is not passed on to
  the agents. The API's own auth hook still receives it.

### Upgrading ctrl-exec

A boot server container that is restarted keeps its binaries, so a newer
`packages/ctrl-exec/ctrl-exec-latest.tar.gz` used to be ignored once ctrl-exec
was installed. At every start, `ce_dispatcher_bring_up` and
`ce_ips_agent_bring_up` now compare the installed version (`ctrl-exec-dispatcher
--version`, `ctrl-exec-agent --version`) with the tarball's, read without
installing it: the top directory name `ctrl-exec-X.Y.Z/`, confirmed against the
tarball's `VERSION` file.

- Tarball newer: the dispatcher and the API (`install.sh --dispatcher`, `--api`)
  and the agent (`install.sh --agent`) are installed, with one log line
  `ctrl-exec dispatcher upgrade: 0.14.7 -> 0.14.9` (`agent` for the agent).
  `install.sh` keeps `agent.conf`, `scripts.conf`, the dispatcher config and the
  certificates.
- Equal or older: nothing. HPS never downgrades.
- A version that cannot be read (the tarball's, or the installed binary's): nothing,
  with one warning.
- A failed install: an error line names the roles and both versions and bring-up
  carries on with what is installed. `install.sh` copies over the existing install
  file by file, so a failure partway leaves the old binary on PATH, possibly with
  some new library files beside it; the next start retries, or run the tarball's
  `install.sh --dispatcher` / `--api` / `--agent` by hand. Only when no dispatcher is
  left on PATH at all does bring-up fail, as it does for a missing one.

This runs before supervisord starts (`scripts/run-hps.sh` brings ctrl-exec up in
steps 4b and 4c, then execs supervisord in step 6), so the API and the agent
start on the new binaries and nothing running is replaced or restarted. The
dispatcher is a CLI and a one-shot per call.

The same applies to an inner boot server on a container host (the nested case). Its bring-up is this
one, run inside the container, and its `packages/ctrl-exec/ctrl-exec-latest.tar.gz` is the file under
`/var/lib/hps-ips/srv/hps-resources/` on the container host. `hps-node carry-in <cnh>` puts the outer
boot server's served release there (a regular file under the `latest` name, as a full `hps-cnh-publish`
lists it) and restarts the inner boot server, so the inner one upgrades itself at that restart and
nothing else is needed; `--no-ctrl-exec` carries the tree alone. The result says which version was
carried and which version the running container reports afterwards
(`CARRY-IN ctrl-exec <cnh>: carried=... before=... after=... upgraded=...`); a container host whose image
predates `cnh-ips-show` asking the question gives `ctrl_exec=unchecked`, and nothing is claimed about
it. `docs/CONTAINER-HOST.md` "Carrying ctrl-exec" has the lines and what they prove.

## Gaps

- Without an executor in the image the `ips-admin` profile is not applied. The
  image of 2026-11-30 and later (gcc, libc6-dev, libcap-dev) builds it when the
  agent is installed or upgraded from a 0.14.9 tarball, and HPS then enables it
  (see "The local agent"). A container created from the new image has no ctrl-exec
  yet, so its first start installs the agent from the tarball and builds the
  executor. A container that is only restarted keeps the agent it has, without an
  executor; bring-up reinstalls the agent only when the tarball is newer than the
  installed one, so run the tarball's `install.sh --agent` once in such a container
  (the build needs gcc, so the container must be recreated from the new image
  first).
  Not yet proven on a real boot server: that the executor can create its mount
  namespace in that container, and that every ips-admin tool runs under the
  profile.
- A call to the IPS's agent waits at most `ips_admin_read_timeout` (900 s by
  default, at most 3600). A tool run longer than that carries on on the IPS,
  but its output does not reach the operator; the `ips-admin end` line in the
  IPS's syslog has its exit status. ctrl-exec has no per-script read timeout.
- The first credential of an IPS is issued at that IPS (`hps-operator issue`
  as root). For an inner IPS on a container host that is the CNH's bootstrap
  step `cnh-ips-operator-init <address>:7445 <label>` (`docs/CONTAINER-HOST.md`),
  done once, like a technician at the console: it sets `operator_api_listen`,
  restarts the API and returns the credential as confidential output; nothing
  gives an outer HPS standing access.
