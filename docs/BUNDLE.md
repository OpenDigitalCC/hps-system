# The node bundle, the hook and the adapter

A host assigned the profile `STARTER` boots the distribution's own starter
(`docs/STARTER.md`), which has nothing of HPS in it. This page is how that
starter becomes a paired node, with no image built and no secret in anything it
holds. It is steps 2 and 3 of `plans/PLAN.md`. The pinned images that are still
built (`CONTAINER_HOST`, `BUILDER` and the audit image) are not touched: they boot,
pair and run the same actions as before. The converged and base images are no
longer built; a host whose record still names `CONVERGED` or `DEFAULT` boots the
pin it holds, which was built with them.

## The layer variant

A host whose registry `TYPE` has the word `BSL` (the bootstrap layer of a disk host), or whose `os_id` is `*:debian:*`, is served a
different bundle by the same two routes: the **layer bundle** (`node_bundle_tar <tree> layer`). It is built by the same deterministic
builder, fetched by the same `bootstrap.sh`, unpacked to `/run/hps/b/<id>/`, linked atomically at `/run/hps/bundle`, and its `init` is
the layer's (`bootstrap/init`) with `adapter/debian.sh`. The RAM boot gets there by the kernel-line hook of `debian_boot_hook`, the
Debian twin of the hook below. The bundle is also kept on the host's `hps-persist` and started from there on a disk boot with no
network; `hps-node bundle-refresh <host>` refreshes it like any other (host-type agnostic). What it holds, how it starts and how a fix
reaches a layer host are in `docs/BOOTSTRAP.md` ("The layer's bundle", "The disk boot", "How a script fix reaches a layer host").
Everything else on this page is the node bundle.

## In four lines

- The **bundle** is one archive the IPS builds from the tree's node scripts and
  serves; a node keeps it in RAM under `/run/hps`.
- The **bootstrap script** is the only thing the starter fetches by itself; the
  **hook** in the kernel line makes the stock starter run it, as root, at boot.
- At boot the bundle creates the `sysadmin` user, installs the role's packages,
  installs the ctrl-exec agent and its preset allowlist, sets up what a storage
  or compute node runs (step 3, "Storage and compute"), and pairs.
- Everything that differs between operating systems is the **adapter**: how to
  boot it, how to add a package, how to start a service.

## What the IPS serves

All of it is plain HTTP on the provisioning network, from the CGI
`/cgi-bin/boot_manager.sh`; none of it is secret and none of it is signed
(`STRATEGY.md`: whoever controls the IPS controls the cluster).

| `cmd=` | gives | built from |
| --- | --- | --- |
| `node_bootstrap` | the bootstrap script | `node-manager/bundle/bootstrap.sh` |
| `node_bundle` | the bundle, a `tar.gz` | the tree, on each request |
| `node_packages` | the store paths of this node's role, one per line | `lib/starter/<os>.roles`, resolved through the repository manifest |
| `node_sysadmin_keys` | the installation's sysadmin SSH public key(s) | `<config>/sysadmin_authorized_keys` |

The agent is not in the bundle: it is a **local package** of the IPS
repository (see "Local packages"), named in the node's package list, and the
node runs it by its store path.

### The bundle

`node_bundle_tar` (`lib/functions.d/node-bundle-functions.sh`) is one `tar`:

| in the bundle | from the tree |
| --- | --- |
| `init`, `role`, `bootstrap.sh`, `allowlist`, `adapter/`, `actions/bundle-refresh`, `lib/hps-log-journal` | `node-manager/bundle/` |
| `actions/<name>` | `node-manager/nixos-26/scripts/<name>`, as they are |
| `actions/hps-node` | `node-manager/plugins/hps-node/hps-node.sh` |
| `plugins/<check>` | `node-manager/nixos-26/plugins/`, the monitoring checks as they are ("Monitoring") |
| `apparmor/<profile>` | `node-manager/apparmor/`, the libvirt profile texts, which the flake check `apparmor-profiles` parses too ("AppArmor") |
| `lib/hps-pair` | `node-manager/nixos-26/boot/hps-pair.sh`, the existing pairing flow |
| `lib/hps-time`, `hps-iscsi-name`, `hps-md-event`, `hps-shutdown-storage` | `node-manager/nixos-26/boot/hps-*.sh`: the scripts the pinned images run as units, as they are |

It is built when a node asks, so a script changed in the tree is in the next
bundle a node fetches (and nothing is regenerated or restarted on the IPS). The
build is deterministic (sorted, fixed time and owner, not group- or
world-writable), so the same tree is the same bytes and the same bundle id; the
IPS log line `node bundle served: <id>` and the node's `/run/hps/bundle` link
both show the id (the first 16 hex digits of the sha256). The node actions are
not forked: an action under `nixos-26/scripts/` is the one script for pinned
images, NixOS starter nodes and Alpine starter nodes alike ("Alpine").

## The hook

A stock starter runs nothing of ours, so the IPS's kernel line makes it fetch
one script. The mechanism is systemd's own `systemd.run=` (nothing is added to
the image), with three companions:

```
systemd.run="/bin/sh -c '/run/current-system/sw/bin/curl -fsS --connect-timeout 10 --max-time 60 --retry 60 --retry-delay 2 --retry-all-errors http://<ips>/cgi-bin/boot_manager.sh?cmd=node_bootstrap | /bin/sh'"
systemd.run_success_action=none
systemd.run_failure_action=none
systemd.wants=kernel-command-line.service
```

`nixos_starter_hook` writes it. `systemd.run=` makes systemd's run generator
write a unit, `kernel-command-line.service`, that runs the command as root. What
the trial on the stock NixOS 26.05 starter (the lab VM's nested guest, 16
November 2026) showed:

- With `systemd.run=` alone the unit is written and **never started**: the
  starter's default target is `multi-user.target`, a link in `/etc`, and it wins
  over the target the generator makes. `systemd.wants=kernel-command-line.service`
  starts it with the normal boot.
- `run_success_action=none` and `run_failure_action=none` keep the node up
  whatever the script does. Without them the default is to power off.
- The unit's `PATH` has no coreutils (`id`, `cat` are not found), so the command
  uses absolute paths and the bootstrap script sets its own `PATH`.
- The network is not up when the unit starts; `curl --retry --retry-all-errors`
  waits for it (up to two minutes, then the unit fails and says why in the
  journal and on the console).
- **iPXE has operators of its own.** The first form of the command ended in
  `&& exec /bin/sh ...`; iPXE 1.21 read the `&&` as the end of the `kernel`
  command and failed with `exec: command not found` (the boot was tried through
  the real iPXE ROM, not only with `-kernel`). The line therefore has no `&&`,
  `||`, `;`, `$`, backslash or backtick, and one pipe. The double quotes and the
  single quotes reach the kernel as characters. A test (`test_p3_263`) checks
  the line for all of this.
- The long work does not hold the boot: the unit is wanted, not required, and
  the console login, SSH and everything else start in parallel.

The command line carries no secret and no key: the IPS address, the MAC, the OS
(`hps.os=x86_64:nixos:26.05`), the profile and the DNS domain. It is the same
kind of line the pinned images get.

## At boot, in order

`bootstrap.sh` (POSIX sh) reads `hps.ips=` from the kernel line (the first one,
never an argument), fetches the bundle, unpacks it to `/run/hps/b/<id>/`, points
`/run/hps/bundle` at it with one atomic rename and runs its `init`. Then `init`,
in the bundle, does these things. Each is idempotent and logged as `+ command`;
the output is on the console, in the journal (`journalctl -u
kernel-command-line`) and the main events on the IPS log.

1. **sysadmin.** Creates the user `sysadmin` in the OS's sudo group, installs
   its SSH key from the IPS, and makes sshd refuse root (`PermitRootLogin no`,
   no password login, `AllowUsers sysadmin`; the directives go first in
   `sshd_config` because the first value of a keyword wins, the starter's own
   file follows unchanged; `passwd -l root`). This is first so that a person can
   log in and look when anything later fails. No key is in any image: it is
   fetched; if the IPS holds none, `init` says so and the user cannot log in by
   SSH. The starter's serial-console auto-login of `nixos` is physical access,
   which is inside the boundary of `SECURITY-MODEL.md`.
2. **packages.** Asks the IPS for this node's package list and adds it from the
   IPS repository (`/packages/<os>/<release>/`) and nothing else.
3. **agent.** Takes the ctrl-exec agent, with its executor, from the IPS
   repository by store path; creates the service user `ctrl-exec-agent` (not
   `sysadmin`, which has sudo); writes `agent.conf` with the profiles of the
   pinned images and `scripts.conf` (from `allowlist`); and starts two
   services: the executor (root) and the agent (the service user, no
   capability, the sandbox of ctrl-exec's own NixOS module). The agent starts
   when `agent.crt` exists.
4. **legacy bundle.** Fetches the older function bundle (`get_remote_functions`)
   into `/run/hps/functions.sh`, which the allowlisted `hps-node` plugin
   sources. Not fatal. It goes with the pinned images (plan step 7).

5. **role** (plan step 3). For a node whose registry `TYPE` is `SCH` or `TCH`: the
   log forwarding, the storage or compute services, the bridges and
   the power-off unit, before pairing. Its own section: "Storage and compute".
   The clock step is not one of them: `init` runs it first for every host, of any
   role, right after the OS compatibility step (the table below names it first).
   Before it runs, the stock image's own timesyncd, which starts in sysinit with
   the image's pool servers, is the clock; the bundle cannot change that without a new image.
6. **pairing.** Runs `hps-pair`, the existing pairing flow: the hostname from
   the registry (as `<name>.<domain>`), `ctrl-exec-agent request-pairing`, the
   report to the IPS, the approval, the certificate, and a restart of the
   agent. A refused pairing is exit 3, any other failure exit 1.
7. **role, after pairing.** The iSCSI initiator of a compute node, whose name is the
   FQDN that pairing has just set.

A failed step stops the sequence with the reason; sysadmin is already there. A
failed role step is the one exception: it is said and remembered, pairing goes
on, and `init` ends with exit 1 naming it.

### The preset allowlist

`node-manager/bundle/allowlist` is plain data: one action per line, `name
[key=value ...]`. It is the list of the pinned images
(`nix/modules/hps-ctrl-exec.nix`) plus `bundle-refresh`; a test keeps the two
the same. `agent-cert-adopt` is in both. `init` writes `scripts.conf` from it, each action pointing at
`/run/hps/bundle/actions/<name>`, so a refreshed script is the one that runs.
The agent assumes its dispatcher is compromised: it runs only what the list
names, with the arguments the action itself checks. There is **no action that
runs a command or script a dispatcher sends**, and a test says so.

The agent that takes requests from the network is not root. It is the user
`ctrl-exec-agent` with no capabilities and the unit sandbox of ctrl-exec's own
module (`ProtectSystem=strict`, `PrivateDevices`, a system call filter,
`MemoryDenyWriteExecute`, ...). Only the executor, a small root service the
agent talks to over a socket, raises privilege, per action and per profile: the
profiles in `agent.conf` are those of the pinned images word for word
(`nix/modules/hps-ctrl-exec.nix`; a test compares the capability list), so an
action runs as root with that capability set, `no_new_privileges`, in a
private mount namespace of its own, and with the agent's own configuration
read-only to it. This is the same arrangement as `docs/SECURITY.md` "Node
scripts under the executor". No compiler is on the node and none runs at boot:
the executor is a file in the package.

### Packages: the role-to-package mapping

`lib/starter/nixos.roles` is the mapping, as plain data:

```
*:   ctrl-exec-agent
SCH: targetcli-fb mdadm smartmontools xxd jq nagios-check hps-nagios-plugins
TCH: libvirt qemu-headless open-iscsi mdadm e2fsprogs tcpdump jq apparmor-parser apparmor-profiles nagios-check hps-nagios-plugins
```

A role is a word of the host's registry `TYPE` (`SCH,TCH` gets both lines);
`*` is every node. Each name is a name in `lib/starter/nixos.packages`.
`node_role_packages` resolves each through the repository's own
`manifest.json` (`roots`) and the node gets exactly what the repository holds; a
name the repository does not hold is an error that names it (the node reports
it and stops), never a silent omission. What the storage and compute scripts
need beyond the starter (smartmontools, xxd, tcpdump, jq) is in the lines above
since step 3 ("Storage and compute"). `jq`, `smartmontools`, `tcpdump` and `xxd` are
named in `nixos.packages` by the store path the pinned images use (upstream,
signed), so no search chooses among candidates.

**openssl and Perl JSON.** The agent needs both, and they are in its package's closure: the JSON module is the starter's own path (`perl5.42.3-JSON-4.10`), openssl is the bin output of the starter's own version (`openssl-3.6.5-bin`). Nothing is listed for them any more; a new agent build brings its own.

### The sysadmin key

`<config>/sysadmin_authorized_keys` on the IPS (the config base, for example
`/srv/hps-config`) holds the installation's public key or keys, OpenSSH
`authorized_keys` lines. The installer or the operator writes it (the
installation's key extraction is outside this step). The IPS serves only
well-formed lines without options in front (no `command=`, no `from=`), and the
node checks the same again. A public key is not a secret.

The operator keeps the file with `hps-cluster-config sysadmin-key`, run on the IPS:

```
hps-cluster-config sysadmin-key list
hps-cluster-config sysadmin-key add key.pub          # or: ... add -   (the key on stdin)
hps-cluster-config sysadmin-key remove <fingerprint-or-comment>
```

`list` prints the type, the SHA256 fingerprint and the comment of each key (the
fingerprint is computed by the tool, so `ssh-keygen` is not needed on the IPS).
`add` takes one line only: an `ssh-ed25519`, `ecdsa-sha2-nistp256/384/521` or
`ssh-rsa` key (RSA of at least 3072 bits; DSA is refused), valid base64 whose
embedded type matches the line, no options field, and nothing that looks like a
private key (a refused input is never echoed). A key already in the file, found by
comparing the key itself and not the comment, is refused. The file is written
whole and renamed into place, mode 0644. `remove` refuses to take the last key
unless `--allow-empty` is given, because nodes would then have no human access
at their next refresh. Lines other than keys (comments) are kept as they are.

Nodes take a change at the next `bundle-refresh` (`hps-run <host> bundle-refresh` for root on the IPS, `hps-node bundle-refresh <host>` for an operator,
no reboot) or at their next boot; a running node keeps the keys it has until
then.

### The init result

At the end of every boot (not a refresh) init reports to the IPS what the pinned images report (`cmd=host_init_result`,
keys `init_result`, `init_ok`): boot id, start and finish times and the steps with rc, seconds and message; a step
that stopped init is recorded as failed with the reason, a failed role step with its name. The record also names the
bundle, the OS and its release. `hps-onboard list --all` (INIT, LAST INIT) and `hps-onboard show` (Last boot)
read it, so a failed role step shows there and not only in the IPS log.

### Boot progress

The init result is sent when init ends, and the forwarded log starts after the packages step, so a boot that
stalls would say nothing. So `init` also reports each step as it happens, to `cmd=host_init_progress` (a POST
of JSON; `host_progress_intake`, `lib/functions.d/host-functions.sh`). It is a separate command and not
`host_init_result`, which replaces the host's `init_result` and `init_ok` and so must be sent once, at the end;
and not `log_message`, which takes any text from anyone. It is identified as `host_init_result` is: by the
connection (the node's MAC from its address), the caller must be a known host, and an `X-HPS-MAC` that names
another MAC is refused; POST only; the body is capped at 4 KiB (`HPS_PROGRESS_MAX_BYTES`), 413 above it.

What a report holds
: `phase` (`net`, `start` or `end`), `step` (the step's name, 40 characters), `rc`, `seconds`, the bundle id, for a
  failed step `tail`, the last five lines it wrote (200 characters each, 800 in all, a line that mentions a password,
  secret, token, credential or private key replaced by `[line withheld]`), and for `net` one line per NIC (16 at
  most, 120 characters each): name, MAC, state, IPv4 addresses. Nothing else, and nothing secret.

What the IPS does with it
: Every string is cut, reduced to printable ASCII without `%` and `\` (the log writer decodes both, so a node
  cannot write its own log lines), line breaks become ` | `, and the numbers are bounded. A body that is not a
  report is refused with 400. It logs one line, and stores nothing in the registry:
  `[$MAC] boot progress: sysadmin start (bundle ...)`, `... sysadmin ok (3s)`, `... packages FAILED rc=1 (12s): ...`
  (a warning), `[$MAC] boot network: enp1s0 $MAC UP 192.0.2.150/24`. `hps-log ips --grep $MAC` shows them.
  A node that is a known host can write many such lines; that is the same exposure as `host_init_result`.

On the node
: One request of at most four seconds (`curl -m`, and `timeout` around it; `HPS_PROGRESS_TIMEOUT`), no retry, every
  failure swallowed; after two requests that fail it stops sending, so an IPS that does not answer costs a few
  seconds in all and the boot goes on exactly as without it. A `bundle-refresh` sends none. init keeps a copy of
  its own stderr in `/run/hps/init.log` (RAM) from which the tail is taken; a step's lines also stay on the
  console and in the journal as before. `HPS_PROGRESS=0` in init's environment turns it off (tests).

The network line is sent once, before the first step, so it shows the NICs as the starter's NetworkManager left
them, before `other NICs` sets any aside.

A report that does not get through is not silent. The node says so on its console and in its journal
(`boot progress: the report 'start boot bridge' did not reach the IPS (1 lost so far)`), says once when it
gives up (`reporting given up after 2 failures in a row; one try every 30s`), and from then on tries
once every `HPS_PROGRESS_RETRY_EVERY` seconds (30) instead of never. The first report that gets through
after a loss is followed by one note, `boot note: reports: resumed, N lost`, so an IPS log that shows a
step start with no end can be told from a boot that stopped: a gap with that note was lost reports, a
start with no end and no later line was a stall. A step can also add facts as `note` reports
(`boot note: <step>: <text>`), which the other-NICs step does: what it waited for, what it set aside, and
the `report before:` and `report after:` notes of addresses, default routes and resolver (see "Other NICs, the report").

## The refresh and the upgrade

`bundle-refresh` is an allowlisted action with no arguments. It runs the
`bootstrap.sh` that is inside the bundle with `refresh`: the same fetch, from
the address on the node's own kernel line, then `init` again. Nothing a
dispatcher sends names the address or the file: a dispatcher credential can ask
for a refresh and cannot change what is fetched. The agent's configuration is
read-only to every action, so the action does the work in a transient systemd
unit (`systemd-run --wait --pipe`), outside the executor, and relays its output.

The one argument it takes is the word `status`: `bundle-refresh status` prints `BUNDLE id=<id>`, the id of the bundle the node runs (the directory
`/run/hps/bundle` points at), and changes nothing. A refresh restarts the node's agent and executor when the allowlist or their units changed, a
few seconds after `init` began, which can cut the call that asked for it ("executor closed before responding"); `hps-node bundle-refresh` reads
the id with `status` before the call and, after such a cut, again every 5 seconds for at most 90 seconds, and reports the refresh done when the node
runs another bundle (docs/OPERATOR.md). A node whose bundle is older than the word answers usage to it, which is read as "no id".

`agent-restart` is an allowlisted action (`node-manager/nixos-26/scripts/agent-restart`, profile `node`, in the node bundle,
the pinned images' module and the bootstrap layer's allowlist) for the other case: a package refresh installed a newer agent
and the running one is the old version. With no argument it prints `AGENT pid=<main pid> running=<X.Y.Z> installed=<X.Y.Z>`
(the running version is read from the main process's own executable, so it is the version that runs, not the one on disk),
schedules the restart as `agent-cert-adopt` does (a transient timer a few seconds later, after the call has answered; the node's
watch service on a node without systemd) and ends with `restart scheduled`. Scripts the agent is running finish
(`KillMode=process`). With `status` it prints the same first line and changes nothing. `hps-node agent-restart <host>
[--wait SECONDS] [--within SECONDS]` calls it, asks `status` every three seconds until the agent answers as a new process (another
main pid), and prints `AGENT-RESTART ok <host> old=<X.Y.Z> new=<X.Y.Z> installed=<X.Y.Z>`; no new process within `--within`
seconds (default 120) is exit 1 with what was waited for, and the old version is never reported as the new one.

`agent-cert-adopt` is an allowlisted action with no arguments (`node-manager/nixos-26/scripts/agent-cert-adopt`,
profile `node`, in the pinned images' module as well). A renewed agent certificate is staged on the node and adopted
when the agent next starts (`promote-cert` runs before start). The nodes have no timer and no unit that restarts the
agent; the boot server asks (`hps-ctrl-exec-maintain`, `docs/LOGGING.md` "ctrl-exec maintenance"). The action runs
`ctrl-exec-agent cert-staged`. When it exits non-zero the action prints `nothing staged` and exits 0. When it exits 0
the action schedules a restart of `ctrl-exec-agent` a few seconds later, after the call has answered (an agent cannot
restart itself while it serves the request), prints `restart scheduled` and exits 0. On NixOS the schedule is a
transient timer unit, the same command as `svc_restart_later` in `adapter/nixos.sh`
(`systemd-run --on-active=5 systemctl try-restart ctrl-exec-agent.service`). `svc_restart_later` is a function of the
adapters, defined for `init`, and an action cannot call it. On an OpenRC node the action cannot restart the agent
itself: the executor runs it in a private mount namespace with the agent's configuration read-only, where
`promote-cert` could not install the certificate. It makes `/run/hps/agent-restart.request` and waits until
`hps-refresh-watch`, which runs in the init namespace, has taken the file (15 seconds at most, else it removes the file,
says so and exits 1). The watcher then runs `rc-service ctrl-exec-agent restart` after five seconds, detached. Running
scripts of the agent finish on NixOS (`KillMode=process`). A node that booted before this action existed runs the older
watcher: `bundle-refresh` gives it the action and the new watcher script, and the running watcher process is replaced
at the next boot.

After a refresh, with **no reboot**:

- a script changed on the IPS is live (the agent runs each action through the
  `bundle` link);
- the allowlist is rewritten if it changed (the agent reloads it by itself);
- a package the node's role gained on the IPS is installed (`nix profile
  install` of a name the profile does not hold; what the node has is left alone). A package the
  profile holds under the same name at another path (the repository moved to a new release after
  the node booted) is **kept**, never replaced: libvirt and qemu are not swapped under running
  guests, and a second copy beside the old one would be a file conflict in the profile. The refresh
  logs one line for each, `kept <name>: <installed path>, the repository now has <new path>; taken at
  the next boot`, and a summary line, `<n> package(s) kept at the release this node booted on
  (<names>)`: such a node runs packages older than the repository until it boots again. A name is
  read from the store path (the hash, the version and an output such as `-bin` taken off; `jq-1.8.2-bin`
  is `jq:bin`); the paths are read from the profile's
  `manifest.json`. A first install on an empty profile installs every package. When `nix profile
  install` fails, init ends with `HPS-INIT-FAILED packages <nix's own error lines>` (no option value, no
  key text), and `hps-node bundle-refresh` shows that as the reason. No line init logs holds a cache key,
  an `--option` value or a store path of the nix command (the log line says `+ nix profile install (<n>
  package(s); options not shown)`; `run` shows `<value>` for every option value): the operator's views
  withhold a whole line that holds a word that looks like a secret, so a result must not share a line with
  the command. A refresh ends its package step with two marked lines, `HPS-INIT-SUMMARY kept=<n>
  installed=<n>` (counts only, always readable) and `HPS-INIT-PACKAGES kept=<a,b> installed=<c,d>` (the
  names; a name that looks like a secret withholds this line alone), and `hps-node bundle-refresh` answers
  `BUNDLE-REFRESH ok <host>: kept <n>, installed <n> (kept <names>) (installed <names>)`; `--json` has the same
  as `summary`. The node's own lines of a refresh (`kept <name>`, the summary) are in its journal
  (`hps-node journal`) and in this answer; they are not forwarded to the IPS log. The record the operator reads
  is the answer line, and `hps-log` shows the event line `bundle-refresh requested by <user>: kept <n>, installed <n>`
  (counts only);
- a node that is paired is not paired again;
- **a new agent version** is taken: the IPS lists the agent by store path, so a
  new version is a new path. The refresh fetches it beside the old one,
  rewrites the two unit files to point at it, and, because a unit changed,
  starts a timer unit (`systemd-run --on-active=5`) that restarts exactly the
  executor and the agent. The action has answered by then, so the agent is not
  killed in the middle of its own reply. Nothing else is restarted: guests,
  storage services, sshd and the rest of the node run on. An unchanged agent is
  not restarted by a refresh.

A base OS or a storage host therefore never needs a reboot for a new agent, a
new script or a new package of its role. (A new kernel still does.)

```
hps-run <host> bundle-refresh
```

An operator without root on the IPS does the same through the operator API, which opens `hps-node` and not `hps-run`:

```
hps-op --cred FILE --timeout 900 hps-node bundle-refresh <host> [--wait SECONDS] [--json]
```

It calls the node action `bundle-refresh` (no arguments) on any host that runs the agent with that action, prints the node's output
(a line that may carry a secret as `[redacted]`, by the rule `hps-log` applies) and ends with `BUNDLE-REFRESH ok <host>` or
`BUNDLE-REFRESH failed <host>: <reason>`. Exit 0 ok, 1 the node call failed, the host did not answer or its bundle has no such
action, 2 usage, 4 host not found. `--wait` pings the agent first. The node fetches its bundle during the call, so give `--timeout` on
the API call (the dispatcher's own run limit is 900 s). The agent may be restarted a few seconds after the call returns. One event
line records the act and the acting user.

## Local packages

A package that is not in nixpkgs (the ctrl-exec agent and others the
builder compiles) is a **local package**. Three lines:

1. A store path, built elsewhere (the builder), as a narinfo and a nar, goes into
   the IPS with `hps-starter add-local nixos --from <cache dir> <store path>`:
   its closure, minus what the repository already holds, lands in
   `<resources>/local/nixos/<release>/`.
2. `lib/starter/nixos.packages` names it by path (`NAME /nix/store/...`), and
   `hps-starter sync nixos` puts it in the repository beside the upstream ones,
   with the same manifest (size and sha256, so `verify` and the pruning treat
   it like any other file).
3. `lib/starter/nixos.roles` says which roles get it. It then arrives on a node
   like any package of the repository.

The repository has no signing key of its own, and STRATEGY.md keeps the
upstream signatures as they are, so a local package is a narinfo without a
`Sig:` line and a node installs it knowing so: upstream packages with their
signatures checked against the stock key, local ones in a separate call without
the check (`require-sigs false`), after the signed ones. A package with a
signature is never installed unchecked. Delivery from the IPS is plain
(`STRATEGY.md`).

The agent: the lab's Nix cache holds the build the pinned images use
(`ctrl-exec-agent-<version>`, with `bin/ctrl-exec-executor`; no compiler is
needed to use it). To change version: `add-local` the new path, change the
list line, `sync`; the nodes take it at their next refresh.

## The adapter

The per-OS part is exactly three things, and `node-manager/bundle/adapter/<os>.sh`
holds them for one OS:

| thing | NixOS | where |
| --- | --- | --- |
| how to boot it | the kernel line: the stock arguments, the hook, `hps.*` | the IPS, `nixos_starter_boot_lines` |
| how to add a package | `nix profile install` of store paths, substituted from the IPS repository only; the stock upstream key; `pkg_realise` for the agent, outside the profile | `pkg_add`, `pkg_realise` |
| how to start a service | a unit in `/run/systemd/system`, started; its port opened in the host firewall; a restart from a timer; a unit the OS ships linked to `/dev/null` | `svc_start`, `svc_reload`, `svc_restart_later`, `svc_mask`, `fw_open` |

Everything else in the bundle is OS-neutral: the user, the SSH key, the
`sshd_config` change (the starter's link into the store is replaced by a real
file), the agent, the allowlist, the pairing. The adapter also sets two
variables: where added packages' programs appear (`PKG_BIN`) and the sudo group.

**Alpine** (plan step 4) is `adapter/alpine.sh`: the same functions and variables, one
branch in `init`'s `case "$OS_NAME"`, and the IPS's own kernel line and repository
("Alpine"). `init` still refuses an OS it has no adapter for by name. Besides the
three things, `init` and `role` ask the adapter a few small questions, so that neither
file names an OS: what a line of the package list is and where that package is
(`pkg_kind`, `pkg_agent_dir`, `pkg_nagios_check`, `pkg_nagios_plugins`, `pkg_stamp`), the
account (`user_unlock`, `sudo_grant`), the name (`hostname_apply`), the programs the OS
lacks (`os_compat`), logs (`log_forward`), the md monitor (`md_monitor`), the ZFS hostid
(`zfs_hostid_set`), a stock service (`svc_ensure`), the package's iSCSI configuration
(`iscsid_conf_source`) and the variables `PKG_LINE_RE`, `ADAPTER_PATH_EXTRA`,
`GUEST_CONFINEMENT`, `QEMU_SECURITY_LINE`, `ENSURE_SERVICES`, `MOUNT_CONFIGFS`. A test
(`test_p3_268`) requires every one in both adapters.

## On the IPS: what makes a starter host pair

Nothing new in the pairing flow. `hps-onboard assign --profile STARTER` already
allocates the host's address and name (as for any host) and sets `NETWORK_BOOT`.
What was missing is the window: a boot of a starter host now clears the old
pairing record and notes the boot, and the window starts when the IPS has served
the host its kernel and initrd (the iPXE script asks `cmd=boot_fetched` after
its last `initrd` line, `ipxe_with_fetch_done`), as for the boot of a pinned
host (`ipxe_boot_nixos`). A host that never finishes the fetch has no window;
the hook's `cmd=node_bootstrap`, or the first `cmd=get_remote_functions` of a built image, starts it when the iPXE request was lost. The approver binds the request to the
registry host as for every node (state, source address, FQDN, window).

## Storage and compute

A node whose registry `TYPE` is `SCH` or `TCH` (or both) does what the storage and
compute profiles of the converged image did (those modules are no longer in the
tree; `hps-common.nix` is), from the bundle and not
from an image. The node scripts it runs are the same files; the boot scripts
those images start as units travel in the bundle as `lib/*`. This is plan step 3.
`init` sources `role` and calls two functions of it:

| when | step | what it does |
| --- | --- | --- |
| first, every host | clock | `lib/hps-time`: a timesyncd drop-in clears the image's own server list (`NTP=`), names the IPS alone (`NTP=<ips>`) and clears the fallback list (`FallbackNTP=`), and timesyncd is restarted; a wrong clock is stepped once from the IPS's HTTP date. No public pool is named from here on |
| | log forwarding | unit `hps-log-journal`: the journal of this boot, one RFC 3164 line per entry, to the IPS on TCP 514 with the journal's own facility and priority (`lib/hps-log-journal`; jq and the shell, no package); on the unit's stop (`KillMode=mixed`, `TimeoutStopSec=15`) the script reads on for a second, ends journalctl and sends what is left before it exits, as rsyslog drains its queue on the pinned images: a stop that signalled the whole pipeline dropped the last lines of a power-off (the shutdown unit's "done" and "Deactivated", sch-001 2026-11-28) |
| | host reserve | `actions/host-reserve-apply`, the allowlisted script itself: CPU, memory and IO kept for the host, the ZFS ARC cap, `min_free_kbytes` |
| | storage (SCH) | `zfs` and the LIO modules, `/etc/target` for targetcli's saved configuration, port 3260 in the firewall |
| | compute (TCH) | KVM module of the CPU vendor, `vhost_net`, `8021q`, `bridge`, `raid1`, `iscsi_tcp`; AppArmor (`role_apparmor`, "AppArmor"); the user `qemu-libvirtd`; libvirt's `qemu.conf`; the UEFI firmware linked into `/run/libvirt/nix-ovmf`; `mdadm.conf`; the units `virtlogd` and `libvirtd` |
| | bridges | `actions/net-bridge-ensure`, once, so they exist before any workload; its failure is a failed role step (below) |
| | monitoring | the plugin directory, the link to `nagios-check` and `checks.conf` (`role_monitor`, "Monitoring"); no unit |
| | power-off | the unit `hps-shutdown-storage`: guests, mirrors, targets, sessions and pools stop in that order while everything they need is still up (the guests group by group, the members of a group of one priority and storage role at the same time; `TimeoutStopSec=1800`, room for 10 groups of 120 s and 600 s for the rest); every guest's machine scope is ordered `Before=` the unit by the drop-in `machine-.scope.d/50-hps-order.conf` (a scope is `After=` libvirtd and machine.slice only, and systemd kills it the moment it stops: started before the unit, it stops after it; the Alpine adapter has nothing to do, a guest there is a child of libvirtd); it is the only thing that stops guests: the NixOS compute image disables nixpkgs' `libvirt-guests.service` (`systemd.services.libvirt-guests.enable = false`), which had no ordering against the unit and, stopping at the same moment, shut guests down in libvirt's domain order, storage hosts under their consumers (sch-001, 2026-11-27); it is `After=` `NetworkManager.service`, `network.target` and `network-online.target` (and networkd and resolved, where an OS has them): `After=` means it is stopped before them at shutdown, so the network is there for the iSCSI logouts and the IPS |
| after pairing | initiator (TCH) | `lib/hps-iscsi-name` writes the initiator name from the FQDN pairing set; `iscsid` with the package's own `iscsid.conf` and the fail-fast timeouts |

The units are written to `/run/systemd/system` by the adapter's `svc_start` and
started; nothing is in the image and nothing persists (the node's root is RAM).
Every directory outside `/run/hps` is written under `${HPS_ROOT}`, which is empty
on a node, so the tests can run the whole sequence. A step that fails is said on
the console, in the journal and on the IPS log (`error: role step failed: <step>`),
is never allowed to stop the boot or the pairing, and makes `init` end with exit 1
naming it. A role's package list that lacks a program is found by the step that
needs it, with the missing names (`missing programs: smartctl xxd`), not by the
first action that calls it.

What decides the role is the registry's `TYPE` (the same word the IPS uses to pick
the packages), read by `cmd=host_variable&name=TYPE`. A type that is neither `SCH`
nor `TCH` gets the agent and nothing else.

### What the pinned image did, and where the starter does it

The left column is what the converged image's storage and compute profiles set; the
pins built with them still hold it, and the tree no longer builds it.

| converged image | starter |
| --- | --- |
| `services.target` (LIO restore at boot) | `/etc/target` made; the saved configuration is in RAM and gone after a reboot, as on the pinned image (the IPS exports again after `hps-storage up`) |
| `networking.firewall.allowedTCPPorts = [ 3260 ]`, `[ 1215 10000 ]` | `fw_open` of the adapter, an `iptables` rule of the boot |
| `services.openiscsi` with `extraConfig` | the package's `iscsid.conf` plus the four fail-fast lines (`replacement_timeout` 15, `noop_out_interval` 5, `noop_out_timeout` 5, `login_timeout` 15), the same values `leg-resolve` writes per record (a test compares the two) |
| `boot.swraid` with `PROGRAM` and `AUTO -all`, the last-resort units suppressed | `/etc/mdadm.conf` with the same two lines, `PROGRAM` an sh wrapper (`/run/hps/md-event`) that gives the bundle's `lib/hps-md-event` a PATH; the monitor is the starter's own `mdmonitor.service`, which udev starts with the first array; the last-resort timer and service are linked to `/dev/null` for the boot; written on storage nodes too, or udev assembles a zvol that carries a mirror leg and the export is refused |
| `virtualisation.libvirtd` (`qemu_kvm`, `runAsRoot = false`, `verbatimConfig`) | `libvirtd` from the package, `/var/lib/libvirt/qemu.conf` with the same settings and the same unprivileged user, `KillMode=process` so that a restart of the daemon leaves the guests running |
| `security.apparmor` with the compute profile's AppArmor layer; `security_driver = "apparmor"` | the kernel line's `lsm=` and `apparmor=1`, the parser as a package, the same profile files, loaded before `libvirtd` starts (see "AppArmor") |
| `hps-monitor.nix`: `nagios-check` in the agent's scripts and `/etc/nagios-checks/checks.conf` | the allowlist entry, the plugin and the plugin directory, the same `checks.conf` (see "Monitoring") |
| libvirtd-config linking QEMU's firmware into `/run/libvirt/nix-ovmf` | the same links, made by the role step, for `vm-define` |
| `hps-kvm` (the vendor's KVM module) | the same decision, read from `/proc/cpuinfo` |
| `hps-host-reserve`, `hps-iscsi-initiator`, `hps-shutdown-storage`, `hps-time`, `hps-log-target` + rsyslog | the same scripts as units of the bundle (log forwarding by `hps-log-journal`, see below) |

### What is not carried

- **`hps-net` on Alpine.** The Alpine starter does not carry the boot bridge (see "The boot bridge"). The stock
  Alpine initramfs serves the boot NIC; a second NIC on a foreign LAN is not made unmanaged. The Alpine
  bundle starts `udhcpc` only on the interface that reaches the IPS and no network manager runs, so
  the bundle never touches another NIC (the adapter's `net_others_off` does nothing); what the stock
  initramfs's `ip=dhcp` does with several NICs is not shown in the repository and is to be measured
  on an Alpine node with a second NIC.
- **Headless QEMU** is plan step 5. The compute role names `qemu-headless`, a local
  package (`lib/starter/nixos.packages`; the stock `qemu-host-cpu-only` it replaces
  has a closure of 330 store paths and 1,487 MiB unpacked, with the GTK, SDL,
  PipeWire and ffmpeg libraries a headless guest never loads; libvirt's own closure
  holds no QEMU, so the stock one is not fetched). Whether a node's memory falls is
  measured on a nested node (`plans/step5`); the figures below are the stock QEMU's. A node keeps
  its added packages in RAM (the overlay on the starter's store): the `TCH` set
  measured 1,277 MiB of it in the step 1 check (273 paths the starter lacks), and
  step 3 adds `tcpdump` and `jq` on top. A 6,144 MiB node
  therefore has about 3.5 GiB left for the base, ZFS's ARC, the host reserve and the
  guests; 4,096 MiB is not enough for a compute node with a guest.

### The boot bridge

A pinned image makes the boot NIC a member of the bridge named by the host key `boot_bridge`
(`hps-net`, before networkd starts), so that guests can sit on the provisioning segment itself.
The NixOS starter does the same, from the bundle:

The kernel line
: `hps.bridge=br-NAME` when the host has `boot_bridge`, worded exactly as the pinned line does
  (`nixos_starter_boot_lines`); `hps.hostname=` for parity. Without the key nothing changes.

The step
: `role_boot_bridge` (`role`) calls the adapter's `boot_bridge_up <bridge> <mac>`, and `init`
  runs it first of all, after `os_compat` and before `step_sysadmin`. Why there: nothing has been
  fetched yet, the ctrl-exec agent is not running (it starts when pairing has given it a
  certificate), so no connection is open while the address changes; pairing then happens from the
  bridge, at the same address, which is the one the IPS's approver binds the request to
  (source address against the host's `IP`). If the step fails and rolls back, pairing is from the
  plain NIC at that same address. A failed step is a failed role step: said on the console and the
  IPS log, the boot goes on, `init` ends with exit 1.

How, on NixOS
: The stock starter's network is NetworkManager, not systemd-networkd (the IPS log of a starter node
  shows `NetworkManager-dispatcher` at every lease event, no `dhcpcd` line, no `networkd` unit, and
  `networkctl reload` failing with "unit dbus-org.freedesktop.network1.service could not be found", so
  `networkctl` does not work there and the step never calls it; the kernel line has no `ip=`, so the
  initramfs holds no lease).  This is read from logs, not from the image: the first thing to prove on a
  nested starter node is `systemctl is-active NetworkManager` and `nmcli device status`. The step checks
  `nmcli general status` itself and fails loudly, changing nothing, if NetworkManager does not answer. So `boot_bridge_up`
  uses NetworkManager's own profiles and moves no address by hand: a bridge profile with the boot
  NIC's MAC (`bridge.mac-address`) and DHCP, the stock client identity (nothing set, so the IPS's
  reservation by MAC gives the same address); a bridge-slave profile for the NIC; the stock profile of
  the NIC kept but not autoconnecting.

Safety
: It does nothing when the NIC is already a member of the bridge and the bridge has an address (a
  `bundle-refresh` run). It reads the NIC's address first, and waits `HPS_BRIDGE_WAIT` seconds (45) for
  that same address on the bridge. If it does not come, both new profiles are deleted, the stock profile
  is brought back, the address is waited for on the NIC (`HPS_BRIDGE_ROLLBACK_WAIT`, 30), and the step
  fails: `rolled back`, or `THIS HOST MAY BE UNREACHABLE` when even that did not bring it back.

Other NICs, the wait for the boot NIC
: Before it sets anything aside, `net_others_off` waits until the boot NIC (the one carrying `hps.mac`, or its
  bridge when the NIC is a port of it) holds an IPv4 address, any address, for at most
  `BOOT_NIC_ADDR_WAIT` seconds (`HPS_BOOT_NIC_ADDR_WAIT`, default 45: the boot NIC took 9 to 14 s to get a pool
  address after a conflict on s1 on 2026-11-27, and 45 s is also what the bridge step allows its lease). The
  reason: the stock starter asks DHCP on every NIC at once, and on a node whose NICs share a segment the
  other NIC may hold the only working address when init starts; disconnecting it first leaves the node with
  no address and the rest of init with no IPS. If the bound passes with no address on the boot NIC, nothing is
  set aside (every NIC keeps what it has), the step fails (`role step failed: other NICs`, in the IPS log and
  the init result) and init goes on, so the node stays reachable and the failure is visible. Either way the
  step reports what happened as boot notes: `waited 11s for the boot NIC enp1s0 to hold an address: ...`,
  `boot NIC enp1s0 had no IPv4 address after 45s; the other NICs are left as they are (now: enp1s0=none
  enp2s0=10.11.0.15/24)`, and at the end `set aside: enp2s0; now: enp1s0=10.11.0.15/24 enp2s0=none`.
  The boot server no longer offers the host's address to a second MAC (`docs/SECURITY.md`), so the boot NIC
  normally holds it from its first lease and the wait is zero. No lease is released explicitly when a NIC is
  set aside: the NIC is disconnected, flushed and set down as before, and its pool lease runs out.

Other NICs
: A starter host never keeps an address, a route or DNS from a NIC that is not the boot NIC, with a
  bridge or without one. NetworkManager's default is a DHCP profile on every wired port with a carrier,
  from the moment it starts; a pinned image prevents that before networking starts (`hps-net.sh` writes
  `Unmanaged` for every link but the boot NIC), which the bundle cannot, since it runs after. So
  `init`'s very first step, `role_other_nics` (the adapter's `net_others_off`), runs before the boot
  bridge, the sysadmin, the packages and the pairing, and takes back what NetworkManager may already
  have done. For every physical Ethernet device (the kernel's device link, type 1) that is not the one
  carrying `hps.mac` (and not a device that reports the same MAC):
  NetworkManager is told to leave it alone in a conf.d file of this boot,
  `/run/NetworkManager/conf.d/90-hps-other-nics.conf`, with a device section (`match-device=
  interface-name:<dev>`, `managed=0`) and a second one for the guests' taps (`vnet*`), then reloaded;
  the device is disconnected (a DHCP exchange in flight stops) and set `managed no`; its addresses and
  routes are flushed; and its link is set down, as a pinned node leaves it (an up link with no manager
  would take an IPv6 address and default route from a router advertisement). A port of a bridge or bond
  is not set down. The file holds where `nmcli device set ... managed no` alone does not: that is the
  daemon's memory, and a restart of NetworkManager or the device going away and coming back starts from
  the configuration again; a section of its own, because a later file that sets `unmanaged-devices`
  replaces the list (net-bridge-ensure writes its own file for its bridges). `/run`, not `/etc`: `/etc`
  is a link farm into the read-only store, and the node's root is RAM. Afterwards the step reads back
  that no foreign NIC has an address or DNS and that the default route is via the boot NIC (or the boot
  bridge); a default route a foreign NIC had taken is removed and the log says so. The boot NIC's own
  lease, route and DNS are not touched, and nothing is touched when no device carries the boot MAC (the
  step fails, saying so). Bridges, VLAN devices and taps are not physical devices and are never listed.
  The kernel line cannot do this earlier: the stock initrd holds no network daemon (no
  `systemd-networkd`, no `systemd-network-generator`, no NetworkManager) and the stock line has no
  `ip=`, so `ip=`, `BOOTIF` and `ifname=` are not read by anything in it, and NetworkManager reads no
  kernel word in the running system (the `rd.neednet` and `nm-initrd-generator` family belongs to dracut
  initrds); `net.ifnames` only renames. HPS adds no kernel word for this.

Other NICs, the window
: A spare port that holds no IPv4 address when the step starts is set aside before the wait for the boot NIC (the
  conf.d file names it, it is disconnected and its link is set down), so a lease it was still asking for during
  those up to 45 s is not taken. A spare port that already holds an address is set aside after the wait. What
  remains: from the start of the starter's NetworkManager until the first step of init runs, every port with a
  carrier asks DHCP, and a lease taken then is held until the step sets the port aside. No kernel-line mechanism
  closes that first part (see above). `report before:` shows it (a foreign address, default route, DNS server or
  domain on a spare port) and `report after:` shows that it is gone; a spare port that the step set aside before the
  wait appears in `report before:` with `none`. Alpine: the bundle starts `udhcpc` on the boot interface only and
  its adapter is unchanged; what the stock initramfs does with other ports is not measured.

Other NICs, the report
: Just before the step sets anything aside, and again after the last note of the step, the adapter sends one
  boot note of what is in force: `boot note: other NICs: report before: nics: enp1s0=10.100.1.11/24
  enp2s0=none enp3s0=10.140.0.149/24; default: via 10.100.1.1 dev enp1s0; via 10.140.0.254 dev enp3s0; dns:
  10.100.1.1 10.140.0.53; search: foreign.test`, and the same with `report after:`. The `nics:` list holds every
  physical NIC the step looks at (the boot NIC and the others) with all its global IPv4 addresses, comma
  separated, or `none`, and the boot bridge when there is one. `default:` is `ip -4 route show default`, one
  route after the other joined by `; `, or `none`. `dns:` and `search:` are the servers and domains of the
  node's resolver: the `nameserver`, `search` and `domain` lines of `/etc/resolv.conf`, which is where
  NetworkManager writes them on the starter; when that file names the local stub of systemd-resolved
  (`127.0.0.53`), the lists `resolvectl dns` and `resolvectl domain` give behind it. Whatever cannot be read
  (`ip` or `resolvectl` missing, `resolv.conf` unreadable) is reported as `unknown`; the report never fails the
  step. A note is cut at 900 characters and is one line of the IPS log (`hps-log ips --grep <mac>`). With
  a foreign DHCP server on a spare port, the note before shows whether its router, DNS server and domain were
  applied, and the note after shows whether they were taken away. After init the same facts are read with
  `hps-node net-status` (the sections `routes` and `resolver`). The Alpine adapter sets nothing aside and
  sends no report.

The storage and transit addresses (`net-up`)
: `hps-node net-up` gives a host its addresses on the storage VLANs and the transit network with the node
  script `net-vlan-address`, then builds the VXLAN networks that depend on them (`net-vxlan-ensure`). Like
  `net-bridge-ensure` it asks which network service runs (`systemctl is-active`) and keeps one intent for
  both. `systemd-networkd` active, or neither known (a pinned image): the `05-hps-vlan-<sub>.network` file,
  `networkctl reload`, then `ip link add`, exactly as before. `NetworkManager` active and networkd not (the
  starter): `networkctl reload` cannot work there (`unit dbus-org.freedesktop.network1.service could not be
  found`: the job failed with `networkctl reload exited 1` for every VLAN, 2026-11-27), so the script makes a
  NetworkManager connection profile `hps-vlan-<sub>` instead (type vlan, the parent NIC, the id, a static IPv4
  address, IPv6 off, the MTU, autoconnect), and brings it up with `nmcli connection up`. NetworkManager
  then owns the device, as it owns the boot bridge, and puts the address back when the parent flaps; a second
  run with the same address and MTU changes nothing, a changed one modifies the profile. `net-vxlan-ensure`
  keeps NetworkManager off the bridge and the VXLAN link it makes (`/run/NetworkManager/conf.d/
  92-hps-<bridge>.conf`, `nmcli device set <dev> managed no`), as `net-bridge-ensure` does for its bridges.
  Not shown without a real starter boot: that NetworkManager accepts a VLAN on a NIC that is a bridge port,
  and that it brings the profile back after the parent flaps.

The other networks' bridges
: `net-bridge-ensure`
 (the `bridges` role step, and the agent's action) builds the bridges and VLAN
  devices of the host's other networks with `ip`, and tells the node's network manager to leave them
  alone. It asks the init system which one runs (`systemctl is-active`) and says so in its log.
  `systemd-networkd` active (a pinned image): the `05-hps-<bridge>.network` Unmanaged files and
  `networkctl reload`, as ever. `NetworkManager` active (the starter): no networkd file and no
  `networkctl`; a conf.d device section for this boot, `/run/NetworkManager/conf.d/91-hps-bridges.conf`
  (`match-device=interface-name:...`, `managed=0`, the bridges and the VLAN devices on the boot NIC,
  not the boot bridge, which NetworkManager made and manages), written and reloaded before the first
  device is made, and `nmcli device set <dev> managed no` for each that exists. Neither active: the
  networkd files are written for a networkd that starts later, nothing is reloaded, and the log says
  so. The networks are taken in the host's `nets` order, each on its own: one the layout does not
  define, or that cannot be built, is named and skipped, the others are built anyway, and the exit is
  3 (a refusal) or 1 with a last line `FAILED: n of m network(s) not built: ...`. At boot that exit
  fails the `bridges` role step: the boot goes on, `init` ends 1 with `a role step failed: bridges`,
  and the IPS log has `error: role step failed: bridges`, as for any role step. A device made with
  `ip` that NetworkManager did not create is not given DHCP by default (its
  stock profile is a wired one; a bridge matches no profile), but whether it is left unmanaged or
  "external" is NetworkManager's own choice and not documented as stable, hence the explicit section.

Console
: The starter line has the pinned line's set, `console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8`,
  in that order (as on the pinned images, which nested nodes already run with). systemd's getty generator
  starts a getty on each serial console that is active, so ttyS1 (the DL360's iLO serial port) gets one where
  it exists. The kernel has one serial console and it follows the first `console=ttyS` word. A VM with one
  serial port names it with the host key `boot_console` (`docs/STARTER.md` "Seeing a starter boot"): the
  line then carries exactly one serial console, `console=tty0 console=<port>,115200n8`; with the key unset
  the line is as above.

Alpine
: No bridge. `lib/starter/alpine.caps` lacks `boot_bridge`, the Alpine adapter's `boot_bridge_up` says so,
  and `hps-onboard boot-mode` refuses an Alpine host that has `boot_bridge`.

### AppArmor

A compute node confines each guest's QEMU by an AppArmor profile, as the pinned
images do (`docs/CONFINEMENT.md` "AppArmor layer"). Four parts:

| part | where |
| --- | --- |
| **kernel arguments** | The stock starter kernel has AppArmor built in (the decompressed kernel of the 26.05 starter carries "AppArmor initialized") and its line has `lsm=landlock,yama,bpf`, which leaves it out. `nixos_starter_boot_lines` (the adapter's boot-arguments part, on the IPS) adds `apparmor` to the list before `bpf` and `apparmor=1`, so a starter node's line carries `lsm=landlock,yama,apparmor,bpf apparmor=1` as a pinned node's does. It is on every starter node, not only compute ones: with no profile loaded it changes nothing, and one line is simpler than one per role. Adding it to a node that already runs is the one kernel change that needs a reboot. |
| **packages** | `apparmor-parser` and `apparmor-profiles` (4.1.7, upstream, signed; the store paths of the pinned images) on the `TCH` line of `nixos.roles`. The parser's closure is small (about 2.3 MiB, with bash and glibc). `virt-aa-helper` needs nothing more: it runs `/sbin/apparmor_parser`, a link the role step makes to the package's parser. |
| **profile text** | `node-manager/apparmor/`: `libvirtd`, `virt-aa-helper`, `libvirt-qemu` (the guest abstraction) and `TEMPLATE.qemu`. One copy. The files hold `@@LIBVIRT@@`, `@@QEMU@@` and `@@APPARMOR_PARSER@@` where a store path goes. The flake check `apparmor-profiles` reads them and fills the markers in with `builtins.replaceStrings`; the bundle carries them as `apparmor/` and `role_apparmor` fills them in with `sed` from the paths of the node's own packages (`readlink -f` of `libvirtd`, `qemu-system-x86_64`, `apparmor_parser`). The node's libvirt is whatever the repository holds, not necessarily the pinned one's path, which is why nothing is written with a path in it. |
| **loading** | `role_apparmor`, the first thing `role_compute` does after the program check. |

`role_apparmor` in order: the kernel's `/sys/module/apparmor/parameters/enabled` must be
`Y` and `/sys/kernel/security/apparmor/profiles` readable; it writes the abstraction
to `/etc/apparmor.d/abstractions/libvirt-qemu`, `TEMPLATE.qemu` to
`/var/lib/apparmor.d/libvirt/` (libvirt's compiled-in `APPARMOR_DIR`; the adapter answers where, `aa_profile_dir`: on Alpine
`/etc/apparmor.d/libvirt/`, where that libvirt's `sysconfdir` puts it), the two
policies to `/etc/apparmor.d/hps/`, and `/etc/apparmor/parser.conf` with the Include
lines (`/etc/apparmor.d`, the profile's `etc/apparmor.d` that the `apparmor-profiles`
package fills, and the directory above the per-guest `libvirt/<uuid>.files` when it is not `/etc/apparmor.d`);
it links `/sbin/apparmor_parser`; it loads `libvirtd` and `virt-aa-helper` with
`apparmor_parser -r -K`; and it checks that the daemon's own profile
(`<libvirt>/sbin/.libvirtd-wrapped (enforce)`) is in the kernel's list, because
libvirt's driver probe looks for exactly that. Only then do `libvirtd` and the mirror
monitor start, so the daemon is confined from its first `exec`. `qemu.conf` carries
`security_driver = "apparmor"`, as the converged image's compute profile did.

**No quiet fall back.** If the kernel's AppArmor is off (a node booted before the IPS
issued the new line, or a kernel without it), if the parser fails or if the daemon's
profile is not in the list afterwards, the step prints `ERROR: AppArmor is not active
in this kernel ...` and `libvirtd is NOT started`, the role step "compute services" is
recorded as failed (the IPS log gets `error: role step failed: compute services`), and
`init` ends with exit 1. Pairing still goes on, as for any failed role step, so the
node can be looked at. The guests never run with the DAC model alone.

What the nix side keeps: the profile text is in the plain files, and the flake check
`checks.<system>.apparmor-profiles` parses those files with the store paths filled in. That
check is **unevaluated** (the host that wrote it has no Nix): `nix flake check` has to be
run where Nix is (the lab builder) before the next image build. The text is byte for byte
what the retired compute module held, so the check is expected to pass.

### Monitoring

`hps-monitor` on the IPS asks each paired node to run the allowlisted action
`nagios-check --all` and grades the lines it gets back; it asks every node the same
way (`bin/hps-monitor`), so a starter node is one more node once it answers. The
pinned image answers with the ctrl-exec plugin `nagios-check.pl` and
`/etc/nagios-checks/checks.conf` (`nix/modules/hps-monitor.nix`). A starter node:

| what | how |
| --- | --- |
| the action | `nagios-check profile=node` on the bundle's allowlist (the pinned image's own entry: same profile, no `input`). The bundle's `actions/nagios-check` runs the plugin through `/run/hps/nagios-check` with the arguments it was given and nothing else; the plugin takes check names or `--all` and refuses the rest. No link yet (a node whose role step failed) is a plain message and exit 3. |
| the plugin | `nagios-check`, a local package (the pinned image's build, from the lab's cache, one 13 KiB file whose only reference is Perl). Realised by its store path outside the profile, as the agent is, and linked to `/run/hps/nagios-check`. |
| the plugin directory | `/run/hps/nagios-plugins/`, one directory of real files (nagios-check refuses a plugin that resolves outside its directory). `check_disk`, `check_load`, `check_procs` and `check_mem` come from the local package `hps-nagios-plugins` (the build of `hps-monitor.nix`, which holds them next to the `monitoring-plugins` they were copied from). The usage checks (`check_cpu`, `check_net`, `check_diskio`, `check_fs`, `check_swap_use`, and `check_zpool`, `check_zpool_io` on a storage node and `check_vms` on a compute node) are the bundle's `plugins/` files, copied as they are with their one `# @HPS_PATH@` line replaced by a `PATH` of the program directories (the nix module replaces it with the store paths of its tools). |
| the checks | `/etc/nagios-checks/checks.conf`, written by `role_monitor`: the set `hps-monitor.nix` generates for the node's roles, line for line (a test compares each line with the module's). |
| what starts | Nothing. The pinned images run no timer or unit for monitoring; the IPS asks, and the checks run when it does. |

`check_vms` reports a paused guest (`PAUSED <vm> reason=...`), `hps-monitor` writes the
line into the IPS log, and the `guest-paused` rule of `lib/hps-issue-rules.conf` opens
the issue (`docs/ISSUES.md` "A paused guest"); the healer then runs `vm-resume`, which
was already on the bundle's allowlist. The missing piece on a starter node was the
reading, and it is now there. `hps-nagios-plugins` and `nagios-check` are put on the IPS
with `hps-starter add-local` (`plans/step3b-trial.md`). The packages'
closure beyond the repository (the `monitoring-plugins` libraries that `check_disk`
and the others link) has not been measured on a node; it adds to the RAM of every
storage and compute node.

### The waiting fixes

Three fixes were written for the pinned images and waited on branches
(`suspend-state`, `guest-resume`, `iscsi-failfast`). They are bundle content now:
the script side is in the tree, and so in the bundle, and the settings side is in
`role`. Each was ported with its tests; none was merged as a branch.

| fix | script side (bundle `actions/`) | settings side |
| --- | --- | --- |
| suspend state (`suspend-state`): `vm-save` mounts its state dataset | `vm-save`, `vm-restore`; the tests of `test_p3_257` and `test_p3_26` | none: the dataset's mountpoint is set by the script |
| paused-guest resume (`guest-resume`) | `vm-resume`, `vm-status` (`PAUSED <vm> reason=`), `vm-stop` (refuses a paused guest), `check_vms`; the IPS healer (`HPS::GuestHeal`, `IssueHeal`, the issue rules) and their tests | `vm-resume` and `vm-reassemble` (a paused guest on a mirror the kernel calls broken: forced stop, `mdadm --stop`, `mirror-assemble --drop-bbl`, start) are in the allowlist of the pinned images (`hps-ctrl-exec.nix`) and of the bundle; no setting |
| fail fast (`iscsi-failfast`) | `leg-resolve`, `mirror-*`: already on `main` (merged through `storage-faults`); the branch's copy is older and was not taken | the 15 s iSCSI timeouts in `iscsid.conf`, the `PROGRAM` and `AUTO -all` of `mdadm.conf` and the `hps-md-event` script, all by `role_compute` and `role_iscsi` |

The error policy and command size of `storage-faults` (`iscsi_max_sectors_kb`, the
`error_policy` of the guest disks) are in the scripts, and `min_free_kbytes` and the
ARC cap in `host-reserve-apply`: all in the bundle already.

### Cold start

A node boots from the IPS alone: the kernel, the initramfs, the bundle, the packages
and the guest images are all served by the IPS. What the node lost with its RAM (the
imported pool, the exports, the mirror, the guest) the operator verbs bring back
from the registry record: `hps-storage <host> up` imports and unlocks the pool and
exports the recorded targets again, and
`hps-workload start` assembles the mirror, defines the guest and starts it. Nothing in `init` or `role`
reaches outside the provisioning network (the agent's package, the role's packages
come from `/packages/` on the IPS; `curl` addresses only `hps.ips`). The
check is the egress proxy's log, which holds no line from the node's address during
the boot (`plans/step3-trial.md`).

## Operating it

| to | do |
| --- | --- |
| give the installation's sysadmin key, or change it | `hps-cluster-config sysadmin-key add key.pub` (`list`, `remove`), then `hps-run <host> bundle-refresh` (operator: `hps-node bundle-refresh <host>`) on each node, or the next boot |
| put a locally built package (a new agent) on the IPS | `hps-starter add-local nixos --from <cache> <store path>`, name it in `nixos.packages`, then `hps-starter sync nixos --only repository` |
| bring running nodes to the new agent | `hps-run <host> bundle-refresh` (operator: `hps-node bundle-refresh <host>`) on each (no reboot) |
| see what a node will get | `curl 'http://<ips>/cgi-bin/boot_manager.sh?cmd=node_packages'` from the node; or the IPS log `node packages served` |
| see the bundle a node runs | `ls -l /run/hps/bundle` on the node; the id is in the IPS log line `node bundle served` |
| change an action | change the file under `node-manager/nixos-26/scripts/`, then `hps-run <host> bundle-refresh` (operator: `hps-node bundle-refresh <host>`) |
| see why a node did not come up | the IPS log, `hps-log ips --grep $MAC` (`boot progress:` and `boot network:` lines, see "Boot progress"); its console (a VM: set `boot_console=ttyS0`); or `journalctl -u kernel-command-line` over SSH as `sysadmin` |
| see what a storage or compute node runs | `systemctl list-units 'hps-*' libvirtd iscsid` over SSH; the units are in `/run/systemd/system` and say what they run |
| see that guests are confined | on a compute node, `cat /sys/kernel/security/apparmor/profiles` lists the `libvirtd` and `virt-aa-helper` profiles, and `hps-run <host> vm-confinement-report <vm>` says `model=apparmor` with a `libvirt-<uuid>` label |
| see what the monitor gets from a node | `hps-run <host> nagios-check --all`, or `hps-monitor run --host <host>` on the IPS |
| add a program to a role | name it in `nixos.packages`, put it on the role line of `nixos.roles`, `hps-starter sync nixos --only repository`, then `hps-run <host> bundle-refresh` (operator: `hps-node bundle-refresh <host>`); `role` then finds it, or says `missing programs: ...` |

## Alpine

An Alpine node (`HOST_PROFILE STARTER`, `hps.os=x86_64:alpine:3.24`) runs the same `init`, the same
`role` and the same node scripts as a NixOS node; `test_p3_268` compares them byte for byte with the
tree's. What differs is the adapter, and the boot.

**The hook.** Alpine has no systemd and its stock initramfs has no "run this" argument. The stock
feature that fetches something over the provisioning network and acts on it is `apkovl=`: the
initramfs fetches the file, unpacks it into the new root and installs the packages its
`etc/apk/world` names from `alpine_repo=`. So the kernel line carries `apkovl=http://<ips>/cgi-bin/boot_manager.sh?cmd=node_apkovl/node.apkovl.tar.gz`
and the IPS builds the overlay on each request (`node_apkovl_tar`, from `node-manager/apkovl-alpine/`): a
world file (`alpine-base ssl_client bash curl openssh sudo shadow`), `etc/.default_boot_services` (the
marker that makes the stock init add its usual boot services), OpenRC's own `local` service in the
default runlevel, and `etc/local.d/hps-bootstrap.start`, which runs in the background, fetches
`node_bootstrap` from `hps.ips=` with the same retry the NixOS hook has, and runs it. The starter
files stay stock (and matched, "Alpine" of `docs/STARTER.md`); the overlay is configuration the IPS
delivers with the boot, holds no secret and no logic beyond that script, and is not in the bundle.
The URL ends in a name ending `.tar.gz` because the stock init unpacks by that suffix, and has no
`&` or `;` for iPXE. Everything it says goes to the console and to `/run/hps-boot.log` (no journal).

**What the adapter does.**

| thing | Alpine |
| --- | --- |
| how to boot it | `vmlinuz-lts`, `initramfs-lts`, `ip=dhcp modloop=none`, `alpine_repo`, `apkovl`, `hps.*` (`alpine_starter_boot_lines`) |
| how to add a package | `apk add` from `/packages/alpine/3.24/{main,community}`, the node's `/etc/apk/repositories` written to that and nothing else. Kernel packages (`linux-lts`, `linux-firmware-none`, `mkinitfs`, `zfs-lts`) with `--no-scripts` (mkinitfs's trigger would build an 80 MiB initramfs into RAM) and then `depmod -a`; local packages (`local/<name>` in the list) in their own call with `--allow-untrusted --repository .../local`; the agent with `--upgrade`, so that a new version is taken at a refresh |
| how to start a service | an OpenRC script in `/etc/init.d` (RAM), `supervise-daemon` when it restarts, a one-shot with `start()` and `stop()` for the dataset mount and the power-off quiesce; `User`, `ExecStartPre`, `ExecStop`, `Restart`, `EnvironmentFile`, `LimitMEMLOCK`, `RuntimeDirectory` and `After` are translated, the rest is written into the script as "not applied" |
| ports | no firewall on Alpine: `fw_open` says so |

Differences a person should know, all in the adapter or the packages:

- **sudo, not doas.** `doas` is Alpine's lighter default, but `sudo` is in `main` and keeps `sudo -n` the
  same on every OS. `sysadmin` is made with `useradd` (the package `shadow`), its password field set to
  `*` (a locked `!` account is refused by sshd on Alpine), `/etc/sudoers.d/hps-sysadmin`, and root locked.
- **The agent has no unit sandbox.** It runs as `ctrl-exec-agent` through `setpriv` with an empty
  capability and bounding set and `no_new_privs`; `ProtectSystem`, the system call filter and the rest
  of the NixOS unit have no OpenRC equivalent. The executor is root, as on NixOS.
- **bundle-refresh** has no `systemd-run` to escape the executor's private mount namespace, and `nsenter` into PID 1's namespace is refused (setns needs `CAP_SYS_CHROOT`, which the node profile lacks). The node runs `hps-refresh-watch`, an OpenRC service in the init namespace; the action makes an empty request file, waits and relays the output and exit status of the bootstrap. The same service takes the request of `agent-cert-adopt` (`agent-restart.request`) and restarts the agent a few seconds later.
- **`systemctl` and `udevadm`** are two small scripts in `/run/hps/bin` (`os_compat`): `start`, `stop`,
  `restart`, `try-restart`, `cat` over `rc-service`; `set-property` and `show` say they are not available.
  `udevadm settle` is an `mdev -s` and a second. The node scripts are not forked.
- **Time:** after `lib/hps-time` has stepped the clock from the IPS's HTTP date, busybox `ntpd` follows the
  IPS (`/etc/conf.d/ntpd`: `-N -p <ips>`), the source timesyncd has on NixOS (`time_sync`).
- **The lease:** `net_keep_lease` runs `udhcpc -b` on the interface that reaches the IPS, with a script
  (`/run/hps/bin/udhcpc-hps`) that does not flush the address when udhcpc starts, so that the IPS's
  one-hour lease is renewed.
- **The host reserve:** `host-reserve-apply` is the NixOS script, with the same figures from the same
  cluster keys. Its `systemctl set-property machine.slice` goes to the `systemctl` of `os_compat`, which
  writes cgroup v2 directly: `AllowedCPUs` to `cpuset.cpus`, `CPUWeight` to `cpu.weight`, `IOWeight`
  to `io.weight`, `MemoryMax` to `memory.max`, in `/sys/fs/cgroup/machine` (the partition libvirt uses
  without systemd); `systemctl show machine.slice` reads them back for `host-resources`.
  `host_cgroups` starts OpenRC's `cgroups` when v2 is not mounted. Whether libvirt puts each guest below
  that group is a check of the trial.
- **node-journal:** the same script and allowlist line; the `journalctl` of `os_compat` reads
  `/var/log/messages` (busybox syslogd) with the same arguments: `-n`, `-u` (the syslog tag),
  `-p` (the priorities up to it).
- **Logs:** busybox `syslogd -R <ips>:514`, the lines the IPS's rsyslog already takes.
- **ZFS hostid:** `hps.zfs_hostid=` on the kernel line, written with `zgenhostid` before the module loads.
- **dbus** is started and **configfs** mounted before targetcli and libvirt.

**Guest confinement: AppArmor, as on NixOS, with a libvirt that has the driver.** The stock Alpine
kernel has AppArmor built in (`CONFIG_SECURITY_APPARMOR=y`) but its built-in `CONFIG_LSM` leaves it
out, so the kernel line carries `lsm=landlock,lockdown,yama,loadpin,safesetid,integrity,apparmor
apparmor=1` (`alpine_starter_lsm_args`). Alpine packages the userland (`apparmor`,
`apparmor-profiles` 4.1.7, the parser and the abstractions). Alpine's own **libvirt 12.3.0 is built
without the AppArmor driver**: `libvirt-daemon`, `libvirt-common-drivers` and `libvirt-qemu` hold no
`virt-aa-helper`, and `libvirt.so` and the QEMU driver have no AppArmor security driver (only the
generic `virCommandSetAppArmorProfile` symbol). So the compute role needs the local package
`libvirt-apparmor`, the AppArmor build of libvirt (plan step 5; it is on the local-package list and so
in `missing_local` until it is added; Alpine's own `libvirt-daemon` is not in the repository, so a
compute role cannot be installed from it by accident). `role_apparmor` is the NixOS one: the profile
texts of `node-manager/apparmor/` with the markers filled from the node's packages (the adapter's
`aa_roots`, `aa_sed_args`: all under `/usr`, the daemon's profile for `/usr/sbin/libvirtd` and not the
nix wrapper's name; libvirt's helpers where the Alpine build keeps them, `--libexec=/usr/lib/libvirt`, so the helper is
`/usr/lib/libvirt/virt-aa-helper` (`aa_helper_path`) and its profile is named by that path; the per-guest profiles and
`TEMPLATE.qemu` in `/etc/apparmor.d/libvirt/`, the directory that libvirt build compiles in (`aa_profile_dir`); QEMU's own
`libexec/qemu-bridge-helper` stays where Alpine's QEMU puts it), the parser from the `apparmor` package, the profiles loaded before `libvirtd`
starts, `security_driver = "apparmor"` in `qemu.conf`. It refuses, with no fall back, when the libvirt
has no `lib/libvirt/virt-aa-helper` (the message names `libvirt-apparmor`) or when the kernel's AppArmor
is not active: `libvirtd` is not started, the step "compute services" fails and `init` ends 1. There
is no setting that accepts an unconfined guest.

**Local packages (built).** The Alpine builds of `ctrl-exec-agent` (the Perl tree and the C
executor), `nagios-check` and `hps-nagios-plugins` come from the builder as static binaries and
apks (`docs/BUILDER.md` "Local packages"). The NixOS builds in the lab's cache are glibc binaries with
`/nix/store` interpreters and do not run on Alpine, so the executor is built static (musl,
no libc dependency) and put in apks that carry the files where the adapter looks: `/usr/bin/ctrl-exec-agent`,
`/usr/bin/ctrl-exec-executor`, `/usr/bin/nagios-check`, `/usr/lib/hps-nagios-plugins/`. An
Alpine node with the three in `local/` pairs: on the nested lab, Alpine nodes installed them, paired and answered
`node-facts` through the agent (`docs/STARTER.md` "What works").

`libvirt-apparmor` (the AppArmor build of libvirt) is built by the recipe `alpine/recipes/libvirt-apparmor` through the
builder's Alpine chroot (`builder-apk-build`, `docs/BUILDER.md` "Local packages: the Alpine chroot"): Alpine's own `APKBUILD` of
12.3.0 at a pinned aports commit, patched for `-Dapparmor=enabled -Dsecdriver_apparmor=enabled` (upstream's profile texts
off, so `node-manager/apparmor/` stays the one source), release `-r100`. Its apks keep Alpine's names; `libvirt-apparmor` is the
meta package that depends on exactly the rebuilt set, which `hps-starter sync alpine` serves from the local repository in the
place of the stock packages of the same names (`docs/STARTER.md` "Alpine"). **Built and installed:** the builder's Alpine chroot
built the set (eight apks), a compute node installed it with `apk` and no error, loaded the profiles before `libvirtd` started, and a
guest ran on it confined under AppArmor in enforce mode (`docs/STARTER.md` "What works"); the pins were recorded on 2026-11-17
(`alpine/recipes/libvirt-apparmor/PINS`, aports commit ef3daca558b1).

## Not in this step

The IPS-side sysadmin key extraction by the installer; headless QEMU, which brings the compute node's RAM down (plan step 5); and
`hps-net` on starter nodes (see "What is not carried"). The monitoring checks are
on storage and compute nodes only: a starter node of another `TYPE` has no
`checks.conf` and the IPS's `hps-monitor` gets the action's plain message from it.
