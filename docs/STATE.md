# The IPS state: the generation counter and the copy

The IPS keeps its state as plain files. This document describes what that state
is, the counter that says which of two copies of it is newer, the MANIFEST that
says a copy is whole, and `hps-state`, the tool that makes and receives a copy.
It is step 12 of `plans/steps-12-14-design.md`. The first batch made and checked the
copy between two directories; the second batch (this one) makes the boot server send
it to the other disk hosts over ctrl-exec, on a timer and at once when a key is
created. What protects it at rest, and how a disk host is registered and paired, come
in later batches (see "What is not built").

## The state set

Given the state root (in the IPS container `/srv`), the set that is copied is:

- `hps-config/`, without any directory named `jobs`, `services` or `.lock` (at
  any depth), without lock files (names ending `.lock`, such as
  `.GENERATION.lock` and `.<name>.run.lock`) and without the temporary files the
  writers leave while they write (`<file>.<pid>.tmp`, `.tmp.<pid>.<hex>` in the
  keysafe, `<file>.tmp.<pid>`, `<file>.tmp-<pid>`, `.tmp-<file>.<pid>`). Every
  other file and directory is carried, including the ones beside `system.db`,
  `os.db` and `clusters/`, except `tftp/` (the boot loaders, copied from the image
  and the pins at every start), the `known_hosts-<mac>` files in a `bmc/` directory
  (written by ssh) and the sender's own files named below;
- `ctrl-exec/conf/`, all of it;
- `ctrl-exec/state/`, all of it except `ctrl-exec/state/runs` (run records, tens
  of thousands of files that change constantly) and `ctrl-exec/state/locks`.
  `agents/`, `pairing/` and any other entry directly under it are carried;
- `hps-config/GENERATION` is part of it, and `MANIFEST` is added by the pack.

Regular files, directories (also empty ones) and symbolic links are carried. Any
other kind of file in the set (socket, device, fifo) makes the pack fail with its
path named. A link whose target leaves the tree (an absolute target, or one that
climbs out of the state root) also fails the pack, because the receiver refuses
such a link. Hard links are carried as separate files.

The jobs, the generated `services` tree, the logs, the issue lock and the
resources are not state that a copy carries: jobs and services are rebuilt, logs
are forwarded by syslog and resources are delivered separately, by a manifest
made at the call. Two tools do it. `hps-cnh-publish` makes a manifest of the
files an inner boot server on a container host needs (its files are carried as
regular files, `latest` links included). `hps-bootstrap ips-resources` delivers
named sets to the state volume of a disk host of the bootstrap layer, with
links kept as links and only what is current or referenced (docs/BOOTSTRAP.md,
"Resources"). Neither is part of `hps-state`. Issues (`clusters/<name>/issues/`) are carried and every write
of one moves the counter.

Two kinds of file are the sender's own record of its copying and are left out of the
set, so that the copy of one generation has one content however many targets were
sent to: the host key `state_generation` (`clusters/<name>/hosts/<mac>.db/state_generation.json`)
and the marker `<file>.pending` of a key whose copy is not confirmed (in a `keysafe`
directory).

## The generation counter

A plain non-negative integer in the file `hps-config/GENERATION`, the directory
that holds `system.db` and `clusters/` (`HPS_CONFIG_BASE`, default
`/srv/hps-config`). Perl reads it with `HPS::Generation::current`, Bash with
`hps_generation_read` (`lib/hps-state.sh`), the command line with
`hps-state generation`.

- A missing file reads as 0. A file that is there and is not a plain
  non-negative integer (digits and at most one newline) is an error that names
  the file; it is never read as 0 and never overwritten.
- An increment takes its own lock (`.GENERATION.lock` beside the counter,
  `flock`, shared by Perl and Bash), reads, adds one and writes by temporary file
  and rename in the same directory. The file keeps the mode and owner of the one
  it replaces; a new one is mode 0664 with group `hps` when run as root and the
  group exists (the rules of `lib/hps-state.sh`). Two writers never lose an
  increment.
- The increment happens after the write it counts has succeeded. A failed write
  does not increment. A failed increment (including a damaged file) is a
  warning through the logger and does not fail the write.
- A write that changes nothing may still increment; only the order matters. A
  host key written through `host_set` counts twice (the key and `UPDATED`).

What moves it:

- every registry write and unset in Perl (`HPS::Registry::_db_set` and
  `_db_unset`, so host, cluster, system and OS registries are all covered) and
  `host_remove`;
- every registry write, delete and destroy by the Bash code behind
  `json_registry` (`lib/hps-registry.sh`; `host_registry`, `cluster_registry`,
  `system_registry` and `os_registry` call it), and `os_config_undefine_section`;
- every keysafe write: a key or cluster secret that is created, `put_secret`,
  `delete_key`, `delete_secret` and `repair_permissions` when it changed
  something;
- every workload definition write (`define`, `set_class`, `set_tenant`) and
  removal (`forget_definition`);
- every BMC record: these are host and cluster registry keys (`bmc_*`,
  `power_devices`) and keysafe secrets, so they are covered by the rows above.

A registry directory outside the config tree is not state and does not move the
counter.

- every write of an issue (`HPS::Issues::_write`, which `open_issue`, each repeat
  sighting, `note`, `set_state`, `retry`, `update` and `resolve` all use; nothing removes
  an issue). An issue register outside the config tree is not state;
- the sysadmin keys file `hps-config/sysadmin_authorized_keys` (`HPS::SysadminKey`
  add and remove);
- `hps-state freeze` and `hps-state thaw` (the file `hps-config/FREEZE`), once each ("The freeze");
- the verifier of the HPS Console web login, `hps-config/console-web.hash` (a hash, mode 0600), written by
  `bin/hps-console-password` (the first start, the migration of the old plain file, `hps-console-password-reset`), once
  per write, and never while the state is frozen (docs/OPERATOR-MENU.md);
- the files ctrl-exec writes itself under `ctrl-exec/conf` and `ctrl-exec/state` (a
  pairing, an approval, a renewed certificate, the operators file). No HPS writer can
  count them, so `HPS::State::count_external` does: it takes the path, mode and sha256
  of every entry of that part of the set (not the times: a touch is no change), and when
  they differ from the ones it took last time (kept in `hps-config/.ctrl-exec-fingerprint`,
  which is not in the set) it moves the counter once. It is called before every push and
  by every pass of `hps-state-sync`; the first call moves the counter once.

One generation therefore has one content: a copy packed twice with no counted write
between has the same content hash, and a write that changes a file of the set moves the
counter. The writers are all counted or left out of the set (see "The state set"):

- left out, and why: `tftp/` (copied from the image and the pins at every start by
  `supervisor_populate_tftp`, so a new IPS makes its own); `bmc/known_hosts-<mac>` (written
  by ssh, which no code of HPS can count; the new IPS learns the BMC's host key again);
  `jobs/`, `services/` and the lock and temporary files (rebuilt or private to a writer);
  the sender's own records `state_generation.json` and `<key file>.pending` and the
  `.ctrl-exec-fingerprint`;
- not in the set at all: the logs and the resources.

What does not move it: jobs (`HPS::Jobs`), logs, the generated `services` tree and the
other files that `HPS::DhcpGuard`, `HPS::Workload::Net` and the DNS and DHCP generators
write (all under `services/`, which is not in the set), lock files and temporary files.

## The freeze

`hps-state freeze [--reason TEXT-TOKEN] [--root DIR]` stops every change of the state on a running boot server, and
`hps-state thaw [--root DIR]` ends it. It is how a cutover to another boot server keeps the changes made between the last copy and the
stop of the old boot server from being lost (docs/BOOTSTRAP.md, "The single-host cutover"). The reason is 1 to 64 of letters, digits and
`. _ @ -`. Both verbs are open to the operator gate (`hps-op ... hps-state freeze`, `hps-state thaw`), take no other option there, and
are idempotent (`already frozen since ...`, `not frozen`).

- The freeze is the file `hps-config/FREEZE` (text: `since=<epoch>`, `by=<name>`, `reason=<token>`), written by a temporary file and a
  rename. It is in the state set, so the copy of a frozen boot server carries it. The freeze moves the generation once, after the file is
  in place, and the thaw moves it once after the file is removed; one generation therefore has one content, and the first generation that
  holds the file is the frozen generation. Before it writes the file the freeze counts what ctrl-exec wrote itself (`count_external`), so
  the push that follows has nothing left to count.
- A `FREEZE` file that cannot be read still means frozen (`since 1970-01-01T00:00:00Z by unknown`).
- Every refusal is one line, `refused: the state is frozen since <UTC time> by <name> (reason <token>): hps-state thaw ends the freeze`,
  written by `HPS::Freeze` (Perl) and `hps_freeze_line` (Bash, `lib/hps-state.sh`): one text.
- While frozen the generation does not move. Nothing of the config tree changes, directories and lock files included: a refusal comes
  before the write and before the creation of a lock directory. The test of completeness is `t/545-state-freeze.t` (every entry point
  below, driven while frozen, the generation and a checksum of the config tree compared before and after) and
  `scripts/tests/test_bsl4_14_freeze_registry.bats` (the Bash registry).
- Reads work. The push of the state works and reaches the frozen generation: the record of a push (`state_generation`, written by
  `host_set_uncounted`) is no state and is not refused. `hps-state status` on the boot server says `frozen: since <time> by <name>
  (reason <token>)`, whether every target holds the frozen generation, and per target `level with the frozen generation` or `not level
  with the frozen generation`; `--json` carries `frozen` (`since`, `since_iso`, `by`, `reason`), `level` and a `level` per target, all
  absent when the state is not frozen. Level means the target holds the current generation (the check the push makes on the content is
  its own). The sync pass (`hps-state-sync`) queues the push while frozen as it does otherwise; it opens and resolves no issue, which is
  left to the first pass after the thaw, since the pass recomputes them.
- A freeze survives a restart of the boot server: it is a file in the state tree. It is also in the replica, and `ips-seed --from-replica`
  copies it as it is, so the container on a new host **starts frozen**. It serves, boots the nodes it knows, and changes nothing until
  `hps-state thaw` is run on it (through the operator gate: `hps-op ... hps-state thaw` with the credential of the cluster, which the
  replica carries). The seed says `the replica is frozen` and records `replica_frozen=yes` in `ips-seed.meta`. Thawing on the new host is
  a named step of the runsheet, and the thaw is a counted write there, so the new boot server's generation is one above the frozen one. A frozen start writes neither the float key nor `ips_active_host`
  (`bin/hps-ips-float-start`); the verb `hps-state thaw` runs that program once the freeze is ended, with the layer host from
  `HPS_LAYER_HOST` or from `/run/hps-layer-host`, which the container's start keeps. A failure of it is one line on stderr and the thaw
  still exits 0.
- A thaw on the old boot server after a way back is the same verb.

Where the state is changed, and what each does while frozen (the choke points are few: the writers all end in these):

Entry point | Frozen | Reason
:--- | :--- | :---
`HPS::Registry::_db_set`, `_db_unset`, `host_remove`, `os_set` (the OS id file) | refuses | the one Perl write path of the system, cluster, host and OS registries; covers `host_set`, `cluster_set`, `hps-cluster-config set` and `apply`, `hps-onboard`, every Perl caller. A registry directory outside the config tree and `host_set_uncounted` are let through
`json_registry set`, `delete`, `destroy` (`lib/hps-registry.sh`), `os_registry set` (before its OS id file) and `os_config_undefine_section` | refuses, exit 4 | the one Bash write path; covers `host_registry`, `cluster_registry`, `system_registry`, `os_registry`. The refusal comes before the lock directory is made. `host_registry set` returns the refusal (it returned the status of its log line before)
`HPS::Keysafe` `_create_key` callers, `put_secret`, `delete_key`, `delete_secret`, `copy_key`, `repair_permissions`, and the creation of a keysafe directory | refuses (kind `refused`) | a key is created on first use; a boot server that is frozen creates none
`HPS::Workload::_write_definition` and `forget_definition` | refuses | the definitions of workloads (`define`, `set_class`, `forget`); the record of a workload is a cluster registry key and is covered above
`HPS::Issues::_write` | refuses | every issue write (open, a repeat sighting, a note, a state change, the resolution)
`HPS::SysadminKey::_write_lines` | refuses | the sysadmin keys file
`HPS::Jobs::submit` and the runner (`bin/hps-jobs`, `take_one`) | refuses every kind but `state-push`, `storage-status`, `workload-status`, `pairing-list`, `pairing-window-close` | a new job is refused where it is asked for; a job queued before the freeze is finished at once as refused (exit 2, the line in its result) and is not run after the thaw, it is asked for again. A pairing is refused too: a node cannot be paired while frozen
`HPS::IssueWatch::loop` | pauses | no log line is read, no issue opened, no heal attempted; the lines wait in the log and are read after the thaw. One line is logged when it pauses
`HPS::IssueHeal::tick` | does nothing | a heal acts on a node and then writes the issue
`HPS::Workload::Autostart::autostart` and `retry` | refuse (outcome `frozen`, exit 1, the line as the reason) | a guest started and then recorded would be written after the freeze; a dry run still plans
The operator gate (`ips-admin/ips-admin-exec`) | refuses every call but those it lists as reads (`hps-state` all verbs, `hps-log`, `hps-metrics`, `hps-ips-check`, `hps-starter`, `hps-key-servers`, `hps-issues list|show`, `hps-onboard list|show|reservations`, `hps-cluster-config questions|show|get|export|sysadmin-key list`, `hps-node net-status|resources|disks|journal|confinement`, `hps-storage HOST status|zvol-list`, `hps-workload list|status`, `hps-pins list|verify`, `hps-repo status`, `hps-segment list|show`, `hps-dns-upstream show`, `hps-bmc status|sensors|storage|list`, `hps-tenant T list|status|snapshots|volumes`, `hps-bootstrap` reads and dry runs: `disk-show`, `image-list`, `ips-status`, `ips-log`, `host-vm-list`, `state-key HOST check|status`, `key-server HOST status`, the verbs that are a dry run unless `--apply` without `--apply`, and `ips-op HOST VERB` for a `VERB` that is open here), exit 2, the line, the tool not run | a list of what is open: a verb that is not named is refused, so a tool that changes a node and then writes the registry does not act on the node first
The boot manager (`http/cgi-bin/boot_manager.sh`, `cgi_frozen_refuse`) | refuses `set_status`, `config_host`, `host_allocate_networks`, `host_audit`, `node_audit`, `host_init_result`, `boot_failed` with 503 and the line, before anything is written | what a node tells the boot server is not recorded
The iPXE init of the boot manager (`ipxe_init_handler`) | **allowed**: a known host boots as always; the boot is not recorded (`last_boot_at`, `powered_off_at`, `boot_mac_last` are not written, the DHCP reservation does not follow); a host the registry does not know is refused with the line and not registered; `REINSTALL` is refused | a node that boots during a freeze must still boot. What the boot would have recorded is bookkeeping and is lost, not queued: nothing replays it after a cutover
The audit admission of a held node (`audit_started_at`) | allowed to try, refused by the registry; the audit boot goes on | the caller ignores the failure of that write, so the slot limit of audits is not counted while frozen
`count_external` (the files ctrl-exec writes) | allowed | it counts what exists; a pairing or a certificate ctrl-exec itself changes while frozen moves the generation, and the push then carries it

Nothing queues: a refused change is refused and the caller learns it. A queue would hold changes on the old boot server that a cutover loses.

What is not established: whether every script a node runs at boot tolerates the 503 of a refused report (the read path is unchanged and tested; the node scripts are not run here); that
ctrl-exec itself writes nothing in `ctrl-exec/conf` and `ctrl-exec/state` while frozen (it is outside HPS: a change there is counted by
`count_external` and moves the generation); a writer in the state set that does not move the counter and is not refused by name
(`issues/.watch-state.json`, written by the watcher, which does not run while frozen; no other was found in `lib/perl` and `bin` by a search
for write-opens, and the search does not cover every way a file can be written); a tool run directly as root on the boot server (not through the gate or the runner) may act on a node before its first registry write is refused.

## The MANIFEST

The last member of the copy. A text file of entry lines then five trailer lines;
the full format is at the top of `lib/perl/HPS/State/Receive.pm`.

```
HPS-STATE-MANIFEST 1
d - 0755 1000 1000 - hps-config
f 7 0664 1000 1000 <sha256> hps-config/GENERATION
l - 0777 1000 1000 system.db/ACTIVE_CLUSTER.json hps-config/active-link
generation 7
content <sha256 of the entry lines and the generation line>
sender ips-a
created 2026-12-01T06:00:00Z
sha256 <sha256 of every byte above this line>
```

Each entry is `kind size mode uid gid hash-or-target path`: kind `f`, `d` or `l`;
the size of a file; the mode in four octal digits (with the setuid, setgid and
sticky bits); the numeric owner and group; the sha256 of a file or the target of
a link; the path relative to the state root. Fields are separated by one space;
the path, the target and the sender are percent-encoded (every byte other than
letters, digits and `._/@+=,:-`), so a path with spaces is not ambiguous. A path
with a newline is refused by the pack. Entries are sorted by path with no
repeats.

The content hash is the sha256 of the entry lines and the generation line only,
not the sender and not the creation time, so two packs of one state have one
content hash whatever second they were made in. The last line covers all of it.

The pack builds it from the staged copy, never from the live tree.

## The copy

### Pack

1. Read `GENERATION`.
2. Copy the set into a private staging directory beside the state root (same
   filesystem), keeping numeric owners, modes and times where the process may.
3. Read `GENERATION` again. If it changed, discard the staging copy and begin
   again, at most five times; then fail with "the state did not hold still".
4. Build `MANIFEST` from the staged copy.
5. Make one tar stream of the staging directory with `MANIFEST` as the last
   member and numeric owners, and cut it into chunks of 512 KiB (the default; `make_pack` refuses a `chunk_size` over
   700,000 bytes). A chunk is sent base64-encoded as the raw input of one ctrl-exec
   run, and ctrl-exec refuses an input over 1,048,576 bytes: a 512 KiB chunk is about
   700 KiB of base64. The receiver still accepts a chunk of up to 1 MiB decoded.
6. Remove the staging directory in every outcome.

A state whose counter has never moved has no `GENERATION` file; the copy then
carries one that says 0.

### Send

`HPS::State::push(root => DIR, send => $code, sender => NAME)` takes a
transport, a code reference called as `$send->($action, \@args, $input_bytes)`
that returns a hash with `ok` and `text`. It calls `begin <generation> <chunks>
<stream sha256> <content sha256>`, then `chunk <generation> <index>` for each chunk with the chunk
base64-encoded as the input (indexes from 0), then `commit <generation>`. Any
refusal stops the push and is returned with the receiver's text. When `begin`
answers "already held" the push stops with `held => 1`, success, without sending a chunk.

### Receive

`hps-state receive --root DIR <action> ...`. The receiver's root holds `live/`,
`replica/`, `incoming/` and `archive/`.

- `begin`: removes everything in `incoming/`, makes
  `incoming/<generation>.partial`, records the chunk count, stream hash and content hash.
  Refused when `live/.holder` exists (this host holds the IPS; the real test of
  holding comes with step 14) and when the generation is lower than that of
  `replica/current`. An equal generation with the content hash of the copy held is
  answered "already held", nothing written, exit 0, whatever time the pack was
  made. An equal generation with a different content hash is refused ("the two
  states have the same generation and differ"): that is the sign of a split.
- `chunk`: stores one chunk. Refused: an index out of range, a chunk for a
  generation with no `begin`, a chunk over 1 MiB decoded, bad base64, an index
  already held with other content. The same chunk twice is accepted.
- `commit`: refuses unless every chunk is there and the stream hash matches;
  lists the stream and refuses any entry that is not a file, directory or link,
  any path that is absolute or holds `..`, any path below a link and any link
  whose target leaves the tree; unpacks into `incoming/<generation>.tree`; checks
  every entry on disk against `MANIFEST` (kind, size, mode, uid, gid, sha256 or
  link target), that nothing is on disk that `MANIFEST` does not list, that the
  hash line is right, and that its generation is the one named at `begin` and the
  content of the carried `hps-config/GENERATION`, and that the content hash named
  at `begin` is the one in the MANIFEST and the one computed from its entries. Only then does it move the tree
  to `replica/gen-<generation>`, write `replica/gen-<generation>.meta`, switch
  `replica/current` by renaming a new link, and remove generations older than the
  two newest.
- `setaside <held generation> <boot server generation>`: moves a replica that is ahead of the boot server that now serves (see "A replica
  that is ahead"). Refused unless `replica/current` holds exactly the held generation and that generation is higher than the boot server's,
  and, as for the other actions, when `live.holder` or `live/.holder` exists. It moves `replica/gen-<held>` to
  `archive/<UTC time>-gen<held>-setaside` (a rename on the one volume, nothing copied, nothing deleted), and any other `replica/gen-<K>` with
  K above the boot server's generation in the same way, writes `archive/<name>.meta` in the form of the float's archives (`how=setaside`,
  `rule=person`, the held content hash and sender, the size), moves `replica/gen-<K>.meta` into it, then removes the link `replica/current`.
  The link goes last, so that a stop in between leaves a replica that is held and not a replica that is half moved.
- Every refusal removes the incoming tree of that generation, leaves
  `replica/current` as it was, exits non-zero and prints one line that names the
  cause.
- Owners: tar extraction as root restores the numeric owners. As another user it
  cannot, and the check against `MANIFEST` then refuses unless the owners already
  agree. That is the wanted behaviour.

### The other verbs

- `hps-state generation [--root DIR]`: the counter.
- `hps-state manifest [--root DIR]`: the MANIFEST a pack would make now (the
  state root defaults to `/srv`).
- `hps-state verify --root DIR <tree>`: checks a tree (for instance
  `replica/current`) against its own `MANIFEST`; exit 0 only when whole.
- `hps-state status --root DIR [--json]`: the generation of `live/` (if any), of
  `replica/current` and the one before with when each was received, and any
  `incoming` leftover.
- `hps-state promote --root DIR`: keeps `live/` when its generation is not lower
  than that of `replica/current`; otherwise moves `live/` to
  `archive/<UTC time>-gen<N>` and copies `replica/current` to `live/`, verifying
  the copy against `MANIFEST` before the switch. With no `live/` it copies. With
  no replica it changes nothing and says so. The old `live/` is moved before the
  copy is renamed into place, so for an instant there is no `live/`.
- `hps-state archive --root DIR [--keep N]`: moves `live/` to
  `archive/<UTC time>-gen<N>` and prints the list of archives. `--keep N` removes
  all but the N newest archives; without it nothing is removed.

The receiver verbs (`receive`, `promote`, `archive`, `verify`, `status`) are
`HPS::State::Receive` alone: core Perl modules, `tar`, `cp` and no other HPS
module. Carry `lib/perl/HPS/State/Receive.pm` to a host that has only the `perl`
package and run

    perl -I<dir> -MHPS::State::Receive -e 'exit HPS::State::Receive::main(@ARGV)' -- status --root /srv/state

(`hps-state` itself loads the sender module only for `manifest`, `push`, `status` without `--root` and `targets`).

### From the replica to the container's directories

`promote` is not what starts a boot server on a disk host, and nothing maps `live/` to `srv/`: `promote` is not in the layer's allowlist, and
`live/` is the state of a boot server that is running (the holder test that decides it is not built). The container's `/srv` is the
directory `srv/` on the same state volume (`hps-ips-launch` binds `<state>/srv` as `/srv` and `<state>/hps-system` as `/srv/hps-system`). It is
made by `hps-bootstrap ips-seed HOST --from-replica` (`bootstrap-ips-seed`, docs/BOOTSTRAP.md "The boot server on a disk host") and
nothing else: `srv/hps-config` and `srv/ctrl-exec` are copies of the same two directories of `replica/current` (the MANIFEST is not copied),
after `hps-state verify` has checked the replica whole. The verb refuses a replica more than `--max-behind` generations (default 5) older
than the boot server's `hps-config/GENERATION` read at the time of the call, and a running container. The old `srv` stays as `srv.prev`, one
generation. `ips-seed.meta` beside `srv/` records the generation seeded from. `hps-resources` is not part of the state set and is not seeded; `srv/hps-resources`, when the replaced `srv` has one (delivered by `hps-bootstrap ips-resources`), is moved into the new `srv`, never copied.

## The bootstrap kit

A host HPS does not boot (role `BSL`, registered with `hps-onboard add`) has no hps-system tree. What it needs
from one travels as a kit: `bin/hps-bootstrap-kit` (on the boot server) writes one tarball into the resources
tree, `packages/bootstrap-kit/hps-bootstrap-kit.tar.gz` with `hps-bootstrap-kit.tar.gz.sha256`, which the boot server
already serves over HTTP. The boot server writes it at every start (`supervisor_publish_bootstrap_kit`, one log line, a warning and no failed start when it cannot), from the tree it runs, so the kit always matches that code; a second start rewrites nothing. It holds `bootstrap/` (`scripts/`, `units/`, `allowlist`), `bin/hps-state` and
`lib/perl/HPS/State/Receive.pm` under `hps-bootstrap-kit/`, and is reproducible (the same tree gives the same sha256).

On the host (Debian 13, root; `curl`, `tar` and `sha256sum` are in a minimal install):

    curl -fsS -O http://IPS/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz -O http://IPS/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256
    sha256sum -c hps-bootstrap-kit.tar.gz.sha256
    tar -xzf hps-bootstrap-kit.tar.gz -C /opt
    /opt/hps-bootstrap-kit/bootstrap/scripts/agent-setup --ips IPS --mac MAC --name FQDN --packages-url http://IPS/packages/NAME/VERSION

The checksum file comes from the same server, so it guards a damaged download, not a forged one: the network is the
provisioning network, as for every other file a node takes from the boot server (docs/SECURITY.md). `agent-setup` installs each
script of `bootstrap/allowlist` that stands beside it into `/usr/local/sbin`, writes the agent's `scripts.conf` from the allowlist, and
puts `hps-state` in `/usr/local/sbin` and `HPS/State/Receive.pm` in `/usr/local/lib/perl`, where `hps-state` looks
(`<its directory>/../lib/perl`).

### What agent-setup prints, how long it may wait, and the agent it leaves running

Output. One line starts and one ends each of its four steps (`step 1/4 package set`, `2/4 agent`, `3/4 configuration`, `4/4 pairing
and serving`) with what was done: files verified and fetched with their bytes and the packages installed; the agent's version and the
name it registers under; the scripts allowlisted; the name paired and what the agent listens on. A pairing attempt the boot server
refused or told to wait shows with its reason (`no pairing window is open: an operator opens one with hps-onboard pair-open <name>`)
at most once a minute. No key or credential is in any line. Every line is also appended, with a time, to
`/var/log/hps-agent-setup.log`, so a host that cannot be reached by console is read later; and when the standard output is not a
terminal each line is also written to `/dev/console` when that is writable (a first-boot unit's output may not reach the serial
console, and the journal may be restarted by a package).

Limits. Every command that can wait is bounded and says what it waits for. `curl` has a connect limit (10 s) and a total limit.
`apt-get` runs with `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a`, `-o DPkg::Lock::Timeout=600` (a first boot's own apt or
unattended-upgrades may hold the dpkg lock; the line before it says it waits) and `-o Dpkg::Options::=--force-confold`, for at most an
hour; `install.sh --agent` runs with its input from `/dev/null` for at most ten minutes; `systemctl` for at most a minute; the
pairing request has its own limit as before. A command that runs long prints a line a minute with its limit; one that passes its limit
is stopped and the run fails (1) naming it.

The agent. `install.sh --agent` installs the unit `ctrl-exec-agent.service` and leaves it neither enabled nor started (the
renewal timer is enabled and started: that is all that was seen running on the real host after a pairing). After pairing,
and on every run, `agent-setup` enables the unit, restarts it when it was just paired (so it serves with the certificate and the
allowlist) and waits up to 30 s for port 7443 (the `port` of `agent.conf`) to listen on an address the boot server can reach, read from
`/proc/net/tcp` and `tcp6`: not only on 127.0.0.1. The agent listens on every address when `agent.conf` has no `bind` (as a node's agent
does); a `bind` to loopback is commented out. When it is still not listening the run prints the last 40 lines of the agent's journal, its unit status and the owners and modes of `/etc/ctrl-exec-agent`, and then fails (1) with a plain line. A host that is paired
already whose agent is not running, or listens on loopback only, is repaired by the next run, which says so. `agent-setup --status` shows
the unit's state and what it listens on, with a warning when that is loopback only.

### The package set, as agent-setup installs it

`--packages-url http://IPS/packages/NAME/VERSION` is a package set (`hps-cnh-publish --index`, docs/CONTAINER-HOST.md): its
`manifest.json` and the `.deb` files it lists, on the boot server's HTTP. The facts that shaped the install, from a run on
Debian 13 of a 56-file, 52 MB set:

- `apt-get install --no-download ./files` fails ("Unable to fetch some archives") even when every file is local, because
  apt fetches local files too. It is not used.
- A file under a home directory fails with "Permission denied": apt's unprivileged fetch user cannot read it. The files are
  kept in `/var/tmp/hps-debs` (mode 0755, files 0644).
- A name that carries an encoded epoch (`uidmap_1%3a4.17.4-2+deb13u1_amd64.deb`, as `apt-get --download-only` names it)
  breaks apt's handling of a local file. `hps-cnh-publish --index` renames `%3a` to `_` when it makes the manifest, so the set
  holds and lists the clean names.
- What works is `apt-get install -y --no-install-recommends /var/tmp/hps-debs/*.deb`. Before it, the same command with
  `--print-uris` is run and `agent-setup` refuses (exit 3) when any line starts with `'http`: that would be a mirror, so the set
  is incomplete.
- Installing `tang` and `avahi-daemon` starts and enables `tangd.socket` (port 80) and avahi at once. `agent-setup` stops and
  disables `tangd.socket`, `avahi-daemon.socket` and `avahi-daemon.service` right after the install; `key-server-setup`
  configures them.
- A file name with a tilde (a stable-update version, `libhtml-parser-perl_3.83-2~deb13u1_amd64.deb`) is renamed to `_` by the index in the
  same way; apt reads the version from inside the package. Two files that would get one name refuse the whole index.
- `cryptsetup` is in `/usr/sbin`, outside an ordinary user's PATH: `agent-setup` gives the agent a `script_path` that has it.

Packages already installed at the same version are not installed again. Every file is checked against the manifest (size and
sha256) before apt is called.

### What a bare cloud image holds

A Debian 13 cloud image has `perl-base` and no `jq`. Only step 1 of `agent-setup` runs before the package set is installed, so it
reads the set's `manifest.json` with `jq` when there is one, else with `JSON::PP` when perl has it, else with a small parser in
Perl's core language alone, which takes the document `hps-cnh-publish --index` writes (any key order, any whitespace), only the
file names and hashes the index itself allows, and refuses a document in which it read a different number of entries than there
are `"sha256"` keys. After the install `agent-setup` checks `perl -MJSON::PP -MDigest::SHA -MMIME::Base64 -MFile::Temp -MPOSIX
-MGetopt::Long` and refuses (exit 3) with a plain line when it fails: the package set must hold `perl` and what it needs.

What each part needs, by the package that provides it on Debian 13 (read from the package file lists of `perl-base`, `perl-modules-5.40`
and `libperl5.40`):

- In `perl-base` (a bare image has them): `strict`, `warnings`, `feature`, `constant`, `POSIX`, `Fcntl`, `Cwd`, `File::Path`, `File::Temp`,
  `Getopt::Long`.
- Not in `perl-base`: `JSON::PP`, `FindBin`, `Time::Local` (`perl-modules-5.40`); `Digest::SHA`, `MIME::Base64` (`libperl5.40`). Both
  come with the `perl` package, so the set must hold `perl`, `perl-modules-5.40` and `libperl5.40`.
- `bin/hps-state` and `HPS/State/Receive.pm` (used by `ips-state-receive`, `ips-state-status`): `FindBin`, `Getopt::Long`, `Digest::SHA`,
  `MIME::Base64`, `File::Path`, `Fcntl`, `POSIX`, `Cwd`, `JSON::PP`, plus `tar` and `cp`. They need the full `perl`. `ips-state-status` also
  runs `perl -MJSON::PP`.
- Tools: `sha256sum`, `stat`, `mktemp`, `install`, `cmp`, `timeout`, `base64`, `cut`, `tr`, `head` (`coreutils`), `tar`, `gzip`, `sed`, `grep`,
  `find`, `dpkg-deb`, `dpkg-query` (essential packages); `apt-get` (`apt`); `systemctl` (`systemd`); `findmnt`, `mountpoint`, `blkid`, `lsblk`
  (`util-linux`); `udevadm` (`udev`); `awk` (`gawk` or `mawk`); `openssl` (`openssl`, used by `--status` only, optional); `jq` (`jq`, optional).
- `curl` (`curl`) is not essential and a minimal image may lack it; the host needs it to fetch the kit and `agent-setup` uses it for every
  fetch. It is not provided by anything before the set.
- `state-key` and `key-server-setup` need, from the set: `cryptsetup`, `clevis` (and its `clevis-luks`, `clevis-systemd`, `clevis-tang`),
  `jose`, `tang`, `avahi-daemon`, `e2fsprogs` (`mkfs.ext4`), `curl`; they run after the install.

## Known limits

- POSIX access control lists, which the real config tree carries on its files
  and directories, are neither carried nor checked. The mode, owner and group
  are.
- Extended attributes and hard links are not preserved. The owner of a symbolic
  link is not restored (Perl has no `lchown`); it is checked against the
  MANIFEST as it is in the staging copy.
- A pack fails on a link that leaves the tree and on a socket, fifo or device in
  the set, so one such file stops every push until it is removed.
- Equal generations with different content (a tie after a split) are not
  resolved here; the receiver refuses the second stream. That is step 14.
- `live/.holder` stands in for the real test of holding the IPS.
- A write that changes the state while a pack is being made is caught by the
  generation read before and after the copy; a file that ctrl-exec changes between two
  looks of `count_external` is counted at the next one, so a copy may carry a change that
  the generation does not yet show for up to one pass of the timer. The next push then
  carries a higher generation.
- A target that is down costs one failed node call a pass (the pack is made only after a
  target has answered).

## The boot server sends its state

### Which hosts receive the copy

A target is a registry host whose `TYPE` (a comma list of role words) holds `BSL`,
the bootstrap layer of a disk host, and that is paired (the host key
`ctrl_exec_paired_at`, the test the placement and the autostart use).
`HPS::State::targets($reg)` returns them, sorted by host name (the registry
`HOSTNAME`, the MAC when there is none); `hps-state targets` prints them. The boot
server has no host record of its own with that role, so it never lists itself.
`BSL` is a role word of `hps-onboard assign --type`. A bootstrap layer is registered and paired by hand (`hps-onboard add`, `hps-onboard pair-open`).

### On the bootstrap layer

Two node scripts in `bootstrap/scripts/`, run as root by the ctrl-exec agent on the
bootstrap layer (a plain Debian with only the `perl` package), listed in
`bootstrap/allowlist` (profile `bootstrap`; `ips-state-receive` with `input=raw`).
The list is not wired into any image yet.

- `ips-state-receive begin|chunk|commit|setaside ...` runs
  `hps-state receive --root <state root> <action> ...`, with its standard input
  passed through for `chunk`. The state root is `STATE_MOUNT` of
  `${HPS_PERSIST:-/hps-persist}/bootstrap.conf` (default `/var/lib/hps-ips`; the same
  file and parse rule as `state-key`, never sourced). It refuses (exit 3, one line)
  when the state volume is not mounted there, so a copy never lands on the root
  filesystem, and it checks its arguments itself (generation, count and index are
  digits; the two hashes are 64 hex digits; exit 2 when they are not). The last line
  of its output is the receiver's.
- `ips-state-status [--json]` is the receiver's `status` with a first line (or, in
  JSON, the members `mounted` and `state_root`) that says whether the volume is
  mounted. It changes nothing and answers, with `mounted` false, when the volume is
  not mounted. The sender reads `current.generation` and `current.content_sha256`.

Both look for `hps-state` beside themselves, then in `/usr/local/sbin`. `hps-state`
loads `HPS/State/Receive.pm` from `../lib/perl` of the directory it is in (for
`/usr/local/sbin`, `/usr/local/lib/perl`). Only core Perl modules are needed.

### The push

`hps-state push [--target HOST]... [--json] [--root DIR]` sends the state to every
target, or to those named (a host name or MAC). It must run as the user that can read
the whole set, root: it reads the keysafe. When it cannot read a file of the set it
says so in one line (naming the file) and sends nothing.

For each target it asks `ips-state-status`. A target that holds this generation with
the content last confirmed for it is left alone (reported `held`, no pack). For the
others one pack is made for the whole run and sent with `begin`, one `chunk` for
each piece (base64, as the raw input of one run) and `commit`, through
`HPS::Storage::Runner::HpsRun`, the one node-call runner (`scripts/hps-run.sh`;
`HPS_RUN_CMD` overrides it for tests). A target that already holds the copy answers
`begin` with "already held" and gets no chunk. A target that fails (a node call that
fails, a volume that is not mounted, a refusal at any step) does not stop the others.

A target that answers and then refuses (for instance because it holds the IPS) is not
sent a full pack on every pass. Its record keeps `refusals`, the number of consecutive
refusals for the same reason (a different reason starts again at 1), and `next_try_at`:
a pass skips the target (state `skipped`; the run is not ok) until then, and the wait is
one interval after the first refusal and doubles, to at most 300 seconds. A confirmation
removes both. A target that does not answer, or whose volume is not mounted, leaves the
count as it was. `hps-state push --target H` names the target and ignores the back-off,
and so does a key that is waiting (it clears `next_try_at` of the targets it waits for).
`hps-state status` shows the refusals and when the next try is due.

The outcome is recorded on each target's host record, the key `state_generation`
(JSON): `generation`, `content_sha256` and `confirmed_at` (epoch) of the last copy it
confirmed and, after a failure, `last_error` and `failed_at`, which the next
confirmation removes. The record is written without moving the generation counter
(`HPS::Registry::host_set_uncounted`) and is not part of the set that is sent (the
counter moved by every push would make the next one due, and the copy of one
generation would change with each target confirmed). The same holds for the marker
`<key file>.pending` below.

Exit 0 when every target holds the generation (also when there is no target), 1
otherwise, 2 for a usage error. A second push waits for the one that is running, up
to ten minutes (the lock is `hps-config/.state-push.lock`), then says another is
running: waiting is the choice because a push queued by a new key has to run after
the one that was already running, which may have packed before the key existed.
`--chunk-size BYTES` (1 to 700,000) is for tests.

`hps-state status [--json]` without `--root` shows the generation now and, for each
target, the generation it holds, how far behind it is, how long ago it last
confirmed, and its last error. With `--root DIR` it is the receiver's status, as
before. Both work.

### Through the operator API

A full operator reaches the copy of the state through the operator API as `hps-state` (an `ips-admin` script, `ips-admin/hps-state`,
named in `hps-operator.conf` with the other boot-server tools; a tenant login is refused for all of it by the auth hook):

    lab-op hps-state generation
    lab-op hps-state targets [--json]
    lab-op hps-state status [--json]
    lab-op hps-state push [--json] [--target HOST]...
    lab-op hps-state replica-setaside HOST [--apply]

These verbs (with `freeze` and `thaw`) and these options only. `replica-setaside` takes one host name or MAC and `--apply`; while the state is
frozen the gate lets the dry run through and refuses `--apply` with the freeze line. `receive`, `promote`, `archive`, `verify`, `manifest` and anything with `--root` or `--chunk-size`
belong on a bootstrap host and are refused with a plain line (exit 2) before anything runs. `generation`, `targets` and `status` read the
registry and `hps-config/GENERATION`, which the `ips-admin` profile (root, `CAP_CHOWN`, `CAP_FOWNER`, `CAP_FSETID`, groups `ctrl-exec` and `hps`)
can read. `push` reads every file of the state set, keys included, and that profile has no `CAP_DAC_OVERRIDE` or `CAP_DAC_READ_SEARCH`: a
file of another owner with a closed mode (the ctrl-exec keys, the keysafe) it could not read, and a push that read part of the set would fail
late or send less than the set. So the API verb does not run the push itself: `bin/hps-state-push-queued` queues the `state-push` job with the
options, the root job runner runs `hps-state push` as full root, and the verb waits (up to 960 s) and prints the job's output and exit
status. The job kind takes only `--json` and `--target NAME` (a host name, FQDN or MAC).

### The job and the timer

The job kind `state-push` (no arguments, `hps-state push`, 900 s, the work lane;
`docs/SECURITY.md`, ADR 0006) lets the web user's side and the timer ask for a push
without holding the keysafe.

`bin/hps-state-sync`, a supervisor program run as root (`program:hps-state-sync`, in
the pattern of `hps-log-rotate`), makes a pass every `ips_state_sync_seconds` (cluster
key, 5 to 3600, default 15, read at every pass). A pass reads `GENERATION` and what each
target last confirmed. When the cluster has a target and some target does not hold the
current generation, and no `state-push` job is queued or running, it queues one; when every target that is
behind is waiting out a back-off it queues none (`backing-off`). With no
target it does nothing and logs nothing. `hps-state-sync once` is one pass; TERM ends
`loop` between two passes.

A target that has been behind for more than three intervals gets an issue (kind
`state-lag`, key the target, with the two generations and the age); the issue is
resolved when the target confirms the current generation. The age counts from the
later of the target's last confirmed push and the first pass that saw it behind (the
record's `behind_since`), not from the last confirmed push alone: on a cluster that
has been quiet for an hour, every change would otherwise be a lag at once.
`ips_state_keep_archives` (default 3, 1 to 20) bounds the archives of a `srv/` that lost
(see "After a split"); `hps-state archive --keep N` takes its own count.

### A new key is copied before it is used

`HPS::Keysafe` does not return a new key file (`get_or_create_key`, `cluster_secret`)
or a new stored secret (`put_secret` of a name that did not exist) until every target
holds a generation that has it, or it refuses (kind `refused`) naming the target and
saying that the key exists in the keysafe and was not confirmed there. The key is not
destroyed. `hps-storage create` takes its key before it creates the pool, so a pool is
never created on a key that one disk host holds.

- With no target the wait is skipped, with no log line.
- Otherwise, after the write and the move of the counter, a `state-push` job is queued
  (or the one that is queued and not yet taken is joined; a job that is only running
  may have packed before the write) and each target's `state_generation` is read until
  it reaches the generation read after the move, for up to `HPS_STATE_KEY_WAIT`
  seconds (default 120, 1 to 86400). A job that ended without the targets confirming is
  queued again every 10 seconds.
- Inside the job runner (`bin/hps-jobs` sets `HPS_RUNNER_JOB` to the job id for the
  command it runs) the push is made in the same process instead: the work lane runs
  one job at a time, and a job that waited for another job in it would wait for itself.
  `storage-up` only reads a key that exists, and confirms one whose marker is there; no job kind
  creates a key now.
- Until a target confirms, a marker `<file>.pending` holds the generation. The next call
  that would give out that file (a second `hps-storage create` after a refusal) confirms
  first, with the same wait, and removes the marker. Without it a refusal could be turned
  into a use by asking again.
- The wait is replaced only by the `state_sync` option of `HPS::Keysafe->new`, for tests;
  no environment variable turns it off.
- A stored secret that is replaced, a deleted key and a repaired permission wait for
  nothing. A stored secret that is new but was refused is not checked again when it is
  read (only keys and cluster secrets are).

## After a split

A split is two boot servers that both served and both wrote state (`docs/adr/0013-the-boot-server-floats.md`, "Two active instances meet",
"A returning instance"; `docs/BOOTSTRAP.md`, "The floating boot server"). Nothing is merged. The one that loses keeps what it wrote, apart, and takes
the winner's state by the ordinary push.

- When an active instance hears an authenticated `active` beacon of an instance that beats it (the higher generation, then the lower rank, then the
  lower host name), the float daemon of its layer host stops its container. When the container has stopped (`stop-post` removed `<state>/live.holder`),
  the daemon removes the service address from the bridge (not the host's own address), moves `<state>/srv` to `<state>/archive/<UTC time>-gen<N>` and
  writes `<state>/archive/<same name>.meta`. The new `srv/` holds `hps-resources` only, renamed back from the old one (resources are not state). The
  instance is warm: the receiver accepts the winner's push because the holder file is gone.
- A host that was active, is not now and holds a `srv/` with a float key does the same when the first replica it receives has another generation or other
  content than that `srv/`. With the same generation and content nothing is archived.
- `<archive>.diff` is written when the winner's replica has arrived. It lists, by percent-encoded path only and never content, the files of the state set
  that exist only in the archive (`only-archive`), only in the replica (`only-replica`) or differ (`differ`; size, then sha256), and ends with a line of
  counts. The set is the one the copy carries (`HPS::State::Receive::in_set`: `hps-config` and `ctrl-exec` without jobs, services, locks, temporary
  files, `tftp`, the per-host `state_generation` record and the other exclusions of "What moves it"). The issue `ips-met` names the archive path
  (`docs/ISSUES.md`).
- `ips_meeting_rule` (`auto`, the default, or `person`): with `person` the loser also makes `<state>/float.hold` and stays held until `hps-bootstrap
  ips-float HOST --release --apply`.
- `ips_state_keep_archives` (1 to 20, default 3): when a new archive is made, the older archives made by this code (those with a `.meta`), beyond that
  count, are removed, oldest first with their `.meta` and `.diff`, and the newest never. Archives of `hps-state archive` are neither counted nor removed.
  `hps-bootstrap ips-float HOST` lists the archives: name, generation, size, whether a report exists.
- Nothing reads an archive. A person who wants a file back reads the report and copies it from `<archive>/` by hand.

## A replica that is ahead

`begin` refuses a generation lower than that of `replica/current`, which protects a newer state from an older one. After the way back of a cutover
(`docs/BOOTSTRAP.md`, "The way back") the layer hosts hold replicas that the new boot server pushed, and the old boot server, which serves again,
is at a lower generation. Its push is refused ("generation 722 is lower than the generation 742 held"), backs off, and stays refused with the issue
`state-lag` until its counter passes the held one. The refusal is right and the operator has a way to say that this boot server is the one that serves:

    hps-state replica-setaside HOST [--apply]

Run it on the boot server that serves, for a host of `hps-state targets`. Without `--apply` it asks the host (`ips-state-status`) and says what it
would do. It is refused, with exit 3 and nothing changed, when HOST is not a target, when HOST holds the boot server (`live.holder`), and, for
`--apply`, while the state is frozen. When the replica HOST holds is not of a higher generation than this boot server's, or HOST holds none, it
says so on one line and exits 0: there is nothing to set aside.

With `--apply` it calls `ips-state-receive setaside <held> <own>` on HOST (the receiver action above). The replica moves, whole and verifiable, to
`archive/<UTC time>-gen<N>-setaside` on HOST, and the sender's record of HOST (`state_generation`) is cleared of its refusals and back-off. The next
push is a first copy and is accepted. The verb does not push: `hps-state-sync` queues the push within one interval, or `hps-state push --target HOST`
sends it at once.

What the other boot server changed is in the archive and is not merged. `hps-bootstrap ips-float HOST` lists it as it lists the archives of a `srv/`
(name, generation, size, no report); a person who wants a file back copies it from the archive by hand. It is pruned with them: the count
`ips_state_keep_archives` applies to the archives that have a `.meta`, set-aside archives included, and the pruning runs when the float makes an
archive.

Every set-aside writes one event line (`hps-state replica-setaside: host=... generation_held=... generation_own=... archive=... by=...`) and opens
the issue `state-setaside` (warning, keyed by host and archive, naming both generations and who asked; `docs/ISSUES.md`). Nothing resolves it: a
person reads it and resolves it. Applying the verb moves the boot server's own counter once, as every issue does.

A warm float instance whose replica was set aside has no `replica/current`: its role is `held` and it reports ready no (`hps-bootstrap ips-float
HOST`, `role held`) until the next push lands. `HPS::Float::Ready` checks the code, the image and the resources and does not look at the replica; the
role says it.

## What is not built

- The image of a bootstrap host and its deployment (step 13). Registering and pairing one by
  hand is built: "A host HPS does not boot" and "The bootstrap kit" in this document.
- The wiring of `bootstrap/allowlist` and the two scripts onto a disk host is the layer bundle's (`docs/BOOTSTRAP.md`, "The layer's
  bundle": the image holds none of them, the boot server serves them and `hps-node bundle-refresh <host>` brings a fix to a running host
  with no rebuild and no reboot); the encrypted state volume that `ips-state-receive` refuses without is not yet checked on a real host.
- `hps-state resync`. After a split the loser's replica may hold the generation of the winner's state with other content (the loser's last replica was
  the same generation as the winner's current one); the receiver then refuses the push ("the two states have the same generation and differ") until a
  person removes `replica/` of that host. A copy never replaces the live state of a host that holds the IPS, and a push to such a host is refused by the
  receiver (`live.holder`).
- The state key and the network keys.
- A warm instance whose `srv/` was archived and that takes over again gets its `srv/` from the replica by `bootstrap-ips-seed --takeover`, which keeps
  `srv/hps-resources`; it does not read the archive.
- The capability set of the bootstrap profile that `agent-setup` writes into `agent.conf`
  (`[profile X]`, X named by `bootstrap/allowlist`) is the node bundle's, as a safe default.
  It is to be derived from what the state and key scripts need once they have run on a real
  host. A profile with no `caps` line is not a looser one: ctrl-exec's executor then keeps no
  capability at all.
