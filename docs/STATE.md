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
  `os.db` and `clusters/` (for example `tftp/`);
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
are forwarded by syslog and resources are copied by manifest
(`hps-cnh-publish`). Issues (`clusters/<name>/issues/`) are carried but do not
move the counter.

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

What does not: issues (`HPS::Issues` writes its own files), jobs
(`HPS::Jobs`), logs, the generated `services` tree and the other files that
`HPS::DhcpGuard`, `HPS::Workload::Net` and the DNS and DHCP generators write,
lock files, temporary files, and the `known_hosts-<mac>` files that an ssh BMC
console driver writes under `clusters/<name>/bmc/` (written by ssh itself).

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
- Issues are carried and do not move the counter, so the content of a copy can change
  while its generation does not. The sender avoids asking a target to take a second
  copy of a generation it holds (it compares the content hash it last sent), but a
  boot server that has lost its `state_generation` records (a new one after a failover)
  can pack a generation with other issues than the target holds; the target then refuses
  the second stream as a split until the counter moves.
- A target that is behind is tried again by every pass of the timer (every
  `ips_state_sync_seconds`); there is no back-off. A target that is down costs one failed
  node call a pass (the pack is made only after a target has answered); one that answers
  and refuses (for instance because it holds the IPS) costs a pack each time.

## The boot server sends its state

### Which hosts receive the copy

A target is a registry host whose `TYPE` (a comma list of role words) holds `BSL`,
the bootstrap layer of a disk host, and that is paired (the host key
`ctrl_exec_paired_at`, the test the placement and the autostart use).
`HPS::State::targets($reg)` returns them, sorted by host name (the registry
`HOSTNAME`, the MAC when there is none); `hps-state targets` prints them. The boot
server has no host record of its own with that role, so it never lists itself.
`BSL` is a role word of `hps-onboard assign --type`. How a bootstrap layer is
registered, assigned and paired is the next batch: the tests make the host records by
hand.

### On the bootstrap layer

Two node scripts in `bootstrap/scripts/`, run as root by the ctrl-exec agent on the
bootstrap layer (a plain Debian with only the `perl` package), listed in
`bootstrap/allowlist` (profile `bootstrap`; `ips-state-receive` with `input=raw`).
The list is not wired into any image yet.

- `ips-state-receive begin|chunk|commit ...` runs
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

### The job and the timer

The job kind `state-push` (no arguments, `hps-state push`, 900 s, the work lane;
`docs/SECURITY.md`, ADR 0006) lets the web user's side and the timer ask for a push
without holding the keysafe.

`bin/hps-state-sync`, a supervisor program run as root (`program:hps-state-sync`, in
the pattern of `hps-log-rotate`), makes a pass every `ips_state_sync_seconds` (cluster
key, 5 to 3600, default 15, read at every pass). A pass reads `GENERATION` and what each
target last confirmed. When the cluster has a target and some target does not hold the
current generation, and no `state-push` job is queued or running, it queues one. With no
target it does nothing and logs nothing. `hps-state-sync once` is one pass; TERM ends
`loop` between two passes.

A target that has been behind for more than three intervals gets an issue (kind
`state-lag`, key the target, with the two generations and the age); the issue is
resolved when the target confirms the current generation. The age counts from the
later of the target's last confirmed push and the first pass that saw it behind (the
record's `behind_since`), not from the last confirmed push alone: on a cluster that
has been quiet for an hour, every change would otherwise be a lag at once.
`ips_state_keep_archives` (default 3, 1 to 20) is catalogued for `archive --keep` and
read by nothing yet.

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
  The caller that creates a key inside a job is `osvc-deliver` (`hps-osvc deliver` makes
  the `opensvc-cluster` secret and stores the `opensvc-ca` secret); `storage-up` only
  reads a key that exists, and confirms one whose marker is there.
- Until a target confirms, a marker `<file>.pending` holds the generation. The next call
  that would give out that file (a second `hps-storage create` after a refusal) confirms
  first, with the same wait, and removes the marker. Without it a refusal could be turned
  into a use by asking again.
- The wait is replaced only by the `state_sync` option of `HPS::Keysafe->new`, for tests;
  no environment variable turns it off.
- A stored secret that is replaced, a deleted key and a repaired permission wait for
  nothing. A stored secret that is new but was refused is not checked again when it is
  read (only keys and cluster secrets are).

## What is not built

- Registering and pairing a bootstrap host (the role `BSL` is a word `hps-onboard`
  accepts and nothing more), its image and its deployment (step 13).
- The wiring of `bootstrap/allowlist` into an image, and of the two scripts onto a
  disk host; the encrypted state volume that `ips-state-receive` refuses without.
- What happens after a split: the report of what differs, `hps-state resync`, the
  holder test that replaces `live/.holder` (step 14). A copy never replaces the live
  state of a host that holds the IPS, and a push to such a host is refused by the
  receiver.
- The state key and the network keys, and the OpenSVC placement of the IPS.
- What `archive --keep` does with `ips_state_keep_archives`.
