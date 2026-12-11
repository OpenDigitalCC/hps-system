# State volume and network keys

The IPS state of a disk host lives on an encrypted volume on the host's boot disk. The volume is opened at
boot by a key that is wrapped with Clevis against Tang servers on other hosts, so a disk taken out of the
building cannot open it, and a host in the building opens it by itself. The fallback of a volume is a second key server, the
recovery key server ("The recovery key server" below). Two further fallbacks stay in the product for a cold start that no key server can
answer: a recovery key typed by a person logged in on the console, and a recovery device plugged in.

This document describes the host-side scripts of the second batch of step 12 (`bootstrap/`). The design is
`plans/steps-12-14-design.md` (choices C1 and C2, "The network-key scheme", "The unlock sequence at a cold
start", "Rotation"); where this document and the design differ, this document rules. Nothing here runs on the
boot server. The scripts run as root on the bootstrap layer of a disk host (plain Debian 13 with
`cryptsetup-bin`, `clevis`, `jose`, `tang`, `curl`, `avahi-daemon`, `libnss-mdns`, coreutils and util-linux),
in Bash only. Their tests run on the development host against fake commands, so the real behaviour of
`cryptsetup`, `clevis`, `tang` and `systemd` is checked only by the run on Debian: see "Not established until
run on Debian".

## The scheme in plain words

- One 32-byte random key, the state key, is the only passphrase of the LUKS2 volume (C1). It is made in RAM
  and shown once, as base64, for a person to store offline: that is the recovery key.
- Every disk host of a cluster holds its own wrapped copy of the same key (C2), in `state.jwe` on
  `hps-persist`. The copy is made with `clevis encrypt sss` under a policy that lists the other key servers
  of that host and never the host itself, with a threshold: 1 with one or two servers, 2 with three or more.
- A key server is a Tang server on another disk host or on the always-on key device. Tang holds its own key
  pairs only and knows nothing of the state key.
- At boot the unlock unit unwraps the key (`clevis decrypt`) and opens the volume with it. When no key server
  answers it prints `waiting for key servers`, looks for a recovery device, sleeps 15 seconds and tries again,
  for ever. The waiting line says what opens the volume: with two or more key servers and a threshold below their count, any
  threshold's worth of them, and the recovery key server is the one to start; with one key server and no recovery key, that the volume
  has no fallback and that a second key server is the way (`state-key servers`). A person logged in on the console may type the recovery
  key at any time (`state-key open --recovery`) when one exists.
- A key in the clear exists only in a file under `/run/hps-state-key/<pid>/` (a tmpfs, mode 0700, files 0600)
  and is removed when the command ends, by success, failure or signal. It is never an argument, an
  environment variable, a log line, standard output or a file elsewhere. `init` and `rotate` show the recovery
  key once, on `/dev/tty` only.

## Files

```
bootstrap/scripts/state-key           the verbs below (bash)
bootstrap/scripts/key-server-setup    makes a host a Tang key server (bash)
bootstrap/units/hps-state-unlock.service
bootstrap/units/hps-state.target
```

Install the scripts in `/usr/local/sbin/` and the units in `/etc/systemd/system/`. On the host:

```
/hps-persist/bootstrap.conf    configuration (below); /hps-persist is HPS_PERSIST
/hps-persist/state.jwe         the wrapped key
/hps-persist/state.jwe.prev    the wrap before the last rewrap or rotation
/hps-persist/state.jwe.new     the new wrap while a rotation is in progress
/run/hps-state-key/<pid>/      the clear key, while a command runs
```

### bootstrap.conf

`${HPS_PERSIST:-/hps-persist}/bootstrap.conf` is parsed, never executed. Each line is blank, a comment (`#`),
or `NAME=value` with a plain value (letters, digits and `_ . / : @ % + , -` and spaces; optionally in double
quotes). Any other line is refused (exit 3), and so is a name set twice. Names the scripts do not use are
accepted and ignored, because the same file carries other settings of the host.

| Name | Meaning | Default |
| --- | --- | --- |
| `STATE_DEVICE` | block device or partition of the state volume, a path under `/dev` (use `/dev/disk/by-id/...`) | required |
| `STATE_NAME` | device-mapper name | `hps-state` |
| `STATE_MOUNT` | where the volume is mounted | `/var/lib/hps-ips` |
| `KEY_SERVERS` | space-separated Tang URLs, `http://name.local` or `http://address:port`, of the other key servers; this host, `localhost` and an address of this host are refused | none |
| `KEY_THRESHOLD` | number of servers that must answer | 1 with one or two servers, 2 with three or more; refused above the number of servers or below 1 |
| `RETRY_SECONDS` | seconds between tries in `open` | 15 |
| `RECOVERY_LABEL` | filesystem label of the recovery device | `hps-recovery` |

## Verbs of state-key

Exit codes: 0 done, 1 failed, 2 usage, 3 refused. One line per step on standard error, `[state-key] ...`.
All verbs but `check` must run as root.

`check`
: The commands exist, the configuration parses, the device exists, each key server answers `GET <url>/adv`.
  One line per check (`ok   ...` or `FAIL ...`), exit 0 only when all pass. Changes nothing.

`init [--yes] [--key-file F]`
: Refuses (3) when `state.jwe` exists, the device does not exist, holds a LUKS header (`cryptsetup isLuks`) or
  any signature (`blkid -p`), or the mapper name is in use; and, unless `--key-file` is given, when there is
  no terminal. Then it makes the key in RAM, wraps it and proves the wrap (unwrap and compare), formats the
  device LUKS2, opens it, makes ext4 inside (label `hps-state`), closes it, renames the proved wrap to
  `state.jwe`, and shows the recovery key on `/dev/tty` with a line telling a person to store it offline; it
  waits for Enter unless `--yes`. With `--key-file F` (32 bytes, on a tmpfs) it uses that key and prints no
  recovery key: this is how the second host of a cluster gets the same key (C2).

`discard [--apply]`
: Undoes a volume that `init` left half made (see "A volume that init left half made"). A dry run unless `--apply`.
  Refused (3) when the state device does not exist or holds no LUKS2 header, when `state.jwe`, `state.jwe.new` or
  `state.jwe.prev` exists (a wrapped key means the volume may hold data that can be opened; the file is named), when
  `state.recovery` records a recovery key, and, when the mapping is open and mounted at `STATE_MOUNT`, when the volume
  holds anything but `lost+found` (the entries are named). With `--apply` it unmounts `STATE_MOUNT` (refused while busy),
  closes the mapping and erases the header with `wipefs --all` (`cryptsetup erase` leaves the header in place), then
  checks that `cryptsetup isLuks` fails. The last line is `discard done:` and says that `init` can be run again.

`servers URL [URL...]`
: Changes the key server list of a deployed host without a redeploy and without touching the state volume. Each
  URL is checked as `KEY_SERVERS` is checked on every read of the configuration (the same code): `http://name.local`
  or `http://address:port`, not this host, none twice. A URL that fails is refused (3) and nothing is changed; so is
  a list shorter than `KEY_THRESHOLD` when the configuration sets one. Then, before the configuration is touched,
  the present key must unwrap from `state.jwe` and open the volume, and every server of the new list must answer
  `GET <url>/adv` (a failure here is exit 1 or 3, nothing changed). Only then is `KEY_SERVERS="..."` written to
  `bootstrap.conf` by an atomic rename (every other line unchanged, the mode kept) and the key rewrapped by the path
  of `rewrap`: the old `state.jwe` is kept as `state.jwe.prev` and the new one is proved by unwrapping. When the
  rewrap fails after the configuration was written, the old configuration is put back and the output says what was
  restored, so that `bootstrap.conf` and `state.jwe` never disagree; on success the old configuration is kept as
  `bootstrap.conf.prev`. `KEY_THRESHOLD` is not written by this verb: a line that sets it stays as it is, and with no
  such line the default for the new count applies (1 with one or two servers, 2 with three or more), as it does for
  `rewrap`. From the boot server the verb is `hps-bootstrap state-key HOST servers URL [URL...]`, through
  `state-key-remote servers`, which passes on at most 8 arguments, each a URL of that form, and refuses (3) anything else
  before `state-key` runs. No key is on any command line, log line or output.

`wrap` and `rewrap [--recovery]`
: The same verb. Makes `state.jwe` again from the key, for a changed key server list. The key comes from
  unwrapping the present `state.jwe` (the threshold must be met) or from `--recovery`. The key must open the
  volume (`cryptsetup open --test-passphrase`), the new wrap must unwrap to the same key, and only then is the
  old file kept as `state.jwe.prev` (a hard link) and replaced. With `--recovery` a lost `state.jwe` is made
  again.

`unwrap --check`
: Unwraps and reports only whether it worked and whether the result is 32 bytes. Never prints the key; any
  other form is a usage error.

`open [--once] [--recovery]`
: The unlock sequence. Already open and mounted: says so, exit 0. Otherwise a loop: unwrap `state.jwe` into
  `cryptsetup open --key-file`; on failure print `waiting for key servers`, look for a recovery device and
  try its key, then sleep `RETRY_SECONDS`. When the volume opens it is mounted at `STATE_MOUNT` (created) and
  the verb exits 0. `--once` makes one pass (including the recovery device) and exits 1 when the volume did
  not open. `--recovery` reads one base64 recovery key from standard input (no echo on a terminal), tries it
  once and mounts on success. A candidate key that is not exactly 32 bytes after decoding is refused without
  being tried (3 for the typed key). A volume that is open but not mounted is only mounted; something else
  mounted at `STATE_MOUNT` is refused.
  From the boot server the verb is `hps-bootstrap state-key HOST open`, through `state-key-remote open`, which runs
  `state-key open --once` as a transient systemd unit (the mount is made in the host's mount namespace) and passes on
  no argument: `--recovery` cannot be sent. It opens and mounts the volume with the wrapped key when the boot-time unit
  is not waiting for it, for example after `discard` and `init` on a running host. Exit 0 when open and mounted, 1 when
  the volume did not open. The freeze gate keeps it closed, as it does `init`.

`close`
: Unmounts and closes. Refused (3) while busy; says so when already closed.

`rotate-add --key-file F [--recovery]`, `rotate-prove`, `rotate-finish [--recovery]`, `rotate-abort [--key-file F] [--recovery]`
: The per-host steps of the rotation (below).

`rotate --local [--yes] [--recovery]`
: The four steps on this host with a new key made in RAM, for a single-host cluster and for the proof. The new
  recovery key is shown on the terminal after the new key is added and proved and before the old slot is
  removed, so that a person has it stored before the old key goes.

`status [--json]`
: Device, whether it is LUKS2, key slots in use, open or closed, mounted or not, which of `state.jwe`,
  `.new` and `.prev` exist, the policy's servers and threshold, whether a recovery key exists, the fallback line
  (below), each server reachable or not. The policy is
  read from the JWE header, which is not secret; when that is not possible, from the configuration (the
  output says which). No secret in the output.

`is-open`
: Exit 0 when the volume is open and mounted, 1 when not. Not in the first list of verbs; it is a quick test for scripts.

## A volume that init left half made

Symptom: `init` ended with a failure after the format (for example `the new volume did not close`, because another
process mounted the volume), and `state-key status` shows a LUKS2 header with a key slot, no `state.jwe`, and the mapping
open or mounted at `STATE_MOUNT` with nothing in it. The key was made in RAM and is lost, and `init` refuses a device that
holds a LUKS header, so the host cannot go on.

The way out, from the boot server:

1. `hps-bootstrap state-key HOST discard` is a dry run. It names what it would unmount, close and erase, or the reason it
   refuses, and changes nothing.
2. `hps-bootstrap state-key HOST discard --apply` unmounts the state mount, closes the mapping and erases the header. Its
   last line starts `discard done:` and says that `init` can be run again.
3. `hps-bootstrap state-key HOST init` makes a new volume and a new wrapped key.
4. On a host that was already running, `hps-bootstrap state-key HOST open` opens and mounts the new volume. At boot the
   unit `hps-state-unlock.service` ended when it found the old volume open, so nothing else opens the new one. Then
   `hps-bootstrap state-key HOST status` reads open and mounted.

`discard` never touches a volume that may be opened. It refuses when any of `state.jwe`, `state.jwe.new` or `state.jwe.prev`
exists, when a recovery key is recorded, and when the mounted volume holds a file other than `lost+found`. The receiver's own names `.receive.lock`, `incoming` and
`replica` do not stop it: a layer host receives the boot server's state as soon as the volume is mounted, and those are copies
the boot server pushes again. `containers` and `image-loaded`, the boot server image the warm preparation loaded from its
archive, do not stop it either. `live`, `archive`, `srv` and any other name are refused.

## Rotation

The reason to wrap the state key and not each pool key is that rotation is one change. The boot server will
drive these steps host by host; that driver is not built. Each step is safe to repeat.

1. `rotate-add --key-file F`: F holds the new key (32 bytes, on a tmpfs). The old key, from unwrapping
   `state.jwe` or from `--recovery`, must open the volume. The new key is added as a second key slot
   (`luksAddKey`, authorised by the old key), wrapped under this host's policy to `state.jwe.new` and proved.
   Repeating finds the slot and the wrap present and changes nothing. A new key equal to the current key is
   "nothing to add".
2. `rotate-prove`: unwraps `state.jwe.new` and proves that the result opens the volume. Refused (3) when there
   is no `state.jwe.new`; failed (1) when it does not unwrap or does not open.
3. `rotate-finish`: refuses (3) unless the proof of step 2 passes now. It then identifies the old key by
   trying it on the volume (never by a slot number) and removes the slot it opens with `luksRemoveKey
   --key-file OLD`, keeps `state.jwe` as `state.jwe.prev` and renames `state.jwe.new` to `state.jwe`. The old
   key is the one in the present `state.jwe` (or `--recovery`). If the old key no longer opens the volume (a
   previous finish stopped after removing its slot) the removal is skipped and the renames are made. This is
   the only place a key slot is removed besides step 4. With no `state.jwe.new` it says so and exits 0.
4. `rotate-abort [--key-file F]`: removes the new slot and `state.jwe.new`, leaving the old key working. The
   new key comes from unwrapping `state.jwe.new`, or from `--key-file` when that file is lost. Refused (3) when
   the old key does not open the volume (the new slot would be the only way in). With nothing to abort it says
   so and exits 0.

Until `rotate-finish` has run on every host, the old key and the old recovery key keep working. A host that
is down during the rotation keeps only the old slot until it returns.

## key-server-setup

`key-server-setup [--port N] [--name NAME] [--key-dir DIR] [--no-mdns]` makes a host a Tang key server;
`key-server-setup --status` reports the same facts and changes nothing. It installs nothing: a missing
package is named and the exit is 3. It writes drop-ins only, never the packaged unit files, and writes a file
or restarts a service only when the content changes, so it is safe to repeat.

- Port: a drop-in of `tangd.socket` that clears `ListenStream=` and sets `ListenStream=N` (default 80). The
  package starts the socket on 80 when it is installed, so the script restarts the socket after the drop-in
  and checks with `systemctl show tangd.socket -p Listen` that it listens on N and, for N other than 80, not
  on 80; if it still does it fails (1).
- Key directory (`--key-dir DIR`): a drop-in of `tangd@.service` that clears `ExecStart=` and sets the
  packaged command with DIR as its last word, and a drop-in of `tangd.socket` that clears `ExecStartPre=` and
  sets the two packaged lines with the packaged directory replaced by DIR. The directory is owned by the
  service user and group of the unit (`_tang`) with mode 0750. When the directory holds no `*.jwk`, the keys
  are made there with `tangd-keygen DIR`.
- mDNS: an avahi service file `/etc/avahi/services/tang.service` advertising `_tang._tcp` on the port, and
  `host-name=NAME` in `avahi-daemon.conf` (avahi restarts only when that changes). `--no-mdns` writes nothing,
  and does not start, enable or restart avahi.
- It runs `systemctl daemon-reload` before it asks `systemctl cat tangd.socket`, so a drop-in removed by hand does not make it report a missing package.
- It ends by printing the URL (`http://NAME.local`, with `:PORT` when not 80), the key directory and the key
  thumbprints from `tang-show-keys`.

## Units

`hps-state-unlock.service` is `Type=oneshot`, `RemainAfterExit=yes`, `TimeoutStartSec=infinity`, ordered
after `network-online.target`, `tangd.socket` and `avahi-daemon.service`, and before `hps-state.target`. It
runs `state-key open`, so the retry has no end. Its output goes to the journal and the console. It uses no
sandboxing option (no `PrivateTmp`, `ProtectSystem` and the like): they would give it its own mount
namespace, and the mount of the state volume made inside it would not be seen by other units.

On a first deployment this unit waits from boot while `state-key init` runs. The open loop leaves alone a volume that is open, not mounted and has no wrapped key (`state.jwe`), because an init has it: init opens the volume, makes the filesystem, closes it and writes `state.jwe` last. It logs `an init has it; not mounted, waiting` and tries again, and `open --once` exits 1.

`hps-state.target` stands in for a mount unit, because the mount point is a setting (`STATE_MOUNT`) and
`state-key` does the mounting. Units that need the state say `Requires=hps-state.target` and
`After=hps-state.target`.

There is no console prompt unit. A first version had one (`hps-state-console.service` running `systemd-ask-password`, wanted by the unlock unit), and on the trial VMs it stayed `inactive` while the unlock unit was waiting, so nothing prompted. The cause was not found, and whether `systemd-ask-password` can prompt reliably on a console that a getty shares is not established, so the unit and its script were removed. The documented way to enter the key is below: a person logs in on the console and runs `state-key open --recovery`, and the `waiting for key servers` line of the unlock unit names that command when a recovery key exists. No unit logs the key; `state-key` never writes it to a log.

## The recovery key server

The fallback of a state volume is a second key server, the recovery key server. It is a container and its key volume,
kept safe, and normally it is not running. A volume is wrapped for threshold 1 of {the LAN key server, the recovery key
server}, so either one opens it.

- The recovery key server must run when a key is wrapped (`init`, `rewrap`, `servers`, `rotate`), because clevis
  contacts every server of the policy at that time. Each of those verbs checks that every server answers and stops
  when one does not.
- A host finds the recovery key server at the URL written at wrap time. The container must answer at that address
  and port, or at the name when a name (`http://name.local`) was given.
- Either server opens the volume. The host unwraps with the LAN key server in normal running; to recover, the recovery
  key server is started where the host reaches it and the host opens by itself at its next retry.
- A host gets the recovery key server by `state-key servers URL [URL...]` with the LAN key server and the recovery key
  server in the list, run on the host (`hps-bootstrap state-key HOST servers URL [URL...]` from the boot server). The volume
  is not formatted again.
- Losing both key directories (the keys of the LAN key server and the keys of the recovery key server) loses the volume,
  unless a recovery key or a recovery device exists as well.
- The status of a host says which of these applies: `fallback: 2 key servers, threshold 1: any 1 opens the volume; start the
  recovery key server to open it when the others are down`, or, with one key server and no recovery key, `fallback: none` and
  the way: a second key server with `state-key servers`.

The recovery key at the console and the recovery device are unchanged and stay in the product. The product does not name them
first; the recovery key server is the way.

## How a person uses each fallback

Recovery key at the console
: At a cold start no key server can answer, the console (and the journal) shows, every 15 to 18 seconds, a `waiting for key servers (...)` line; when a recovery key exists it names `state-key open --recovery`. Log in as root on the console (on a serial console, on the getty of that line), run `state-key open --recovery`, type the base64 recovery key (it is not echoed) and press Enter. A wrong key is refused (exit 1), one that is not base64 of 32 bytes is refused untried (3); run the command again. When the volume opens it is mounted and the waiting unit finishes by itself. Use `rewrap --recovery` afterwards if the key servers changed.

Recovery device
: Plug in a removable device with a filesystem labelled `hps-recovery` (or the `RECOVERY_LABEL` of the host)
  that holds a file `state.key` at its top: either the 32 raw bytes or the base64 text of them. Within one
  retry period the unlock loop finds it, mounts it read-only (no exec, no device files), reads the file,
  unmounts it and tries the key. A key of the wrong length is refused without being tried. The device is not
  needed again once the volume has opened. How the installer secures the device so that it does not leave
  with stolen hardware is not part of this step.

A host with no key server answering, no recovery key server started, no console and no recovery device waits for ever, by design.
Entering the key over the network is not designed.

## The cold-start cases

All cases share the first steps: the network, the mDNS responder and `tangd.socket` come up from
`hps-persist` alone, so a host's Tang answers its peers before any state volume is open. Then
`hps-state-unlock.service` runs.

Both disk hosts up, with or without the key device
: Each host's policy names the twin and, if present, the key device, threshold 1. Each opens on its first or
  second try. There is no order between them.

One disk host up, the key device up
: The policy is the twin and the key device with threshold 1. The key device answers and the volume opens on
  the first try. With a threshold of 2 (three servers in the policy) this does not hold.

One disk host up alone
: No key server answers. The retry continues. A person types the recovery key or plugs in the recovery
  device. When a key server returns later nothing changes for this host.

The DRH in a rebuild
: The unlock runs as above with a policy of the storage hosts and the key device at threshold 2. With the
  storage hosts lost only the key device may answer, which is one; the recovery key opens the volume. This step
  builds the unlock only.

## What is not built

- The drive of the rotation across hosts from the boot server (`rotate-add` to every host, then `rotate-prove`,
  then `rotate-finish`, and `rotate --resume`), and storing the new key in the keysafe.
- The key device as hardware (the Raspberry Pi image and its set-up); `key-server-setup` is the script it will
  use.
- The bootstrap image: the scripts and units are not packaged or installed by any image build; the units
  assume `/usr/local/sbin/state-key`.
- Anything that erases a volume that holds data, destroys a key as a goal, records evidence or keeps a key per tenant. A volume
  left half made by a failed `init` after the format is undone by `discard` ("A volume that init left half made").
- Swap: a key in a tmpfs could be swapped to disk if the host had swap on a disk; the bootstrap layer must run
  without swap before the volume is open. Nothing here checks it.

## Differences from the design and the build spec

- `init` wraps and proves the wrap before it formats the device, and renames the wrap into place after the
  format. A failure of the wrap then leaves the device untouched; a failure after the format leaves a LUKS
  header that a person must wipe, and the message says so.
- `init` and `rotate --local` refuse to start without a terminal (3) unless `--key-file` is given, because the
  recovery key is shown on `/dev/tty` only.
- Each process uses its own directory `/run/hps-state-key/<pid>/`, so a running `open` and a person's `status`
  do not remove each other's key files.
- `hps-state.target` and the verb `is-open` are additions: the target is the "equivalent of a mount unit". The spec asked for a console prompt that feeds `open --recovery`; it did not work on the trial VMs (see "Units") and was replaced by the login-and-run way above.
- Test hooks: `HPS_RUN` (prefix of `/run`), `HPS_STATE_KEY_NO_ROOT_CHECK` and, for `key-server-setup`,
  `HPS_SYSROOT` (prefix of `/etc`) and `HPS_KEY_SERVER_SETUP_NO_ROOT_CHECK`. The tmpfs check is never
  replaced: the tests answer it through the fake `findmnt`.
- The state key is formatted and added with `--pbkdf pbkdf2 --pbkdf-force-iterations 1000`. The key is 32
  random bytes, so a memory-hard KDF adds nothing, and with the default argon2id every key-slot operation on a
  1.5 GiB machine warned `keyslot operation could fail as it requires more than available memory`.

## Established on Debian 13

These were run on a real Debian 13 system (tang 15-2, clevis 20-1, jose 14-2, cryptsetup-bin 2:2.7.5-2) and
the scripts are written to them:

- `clevis encrypt sss '{"t":1,"pins":{"tang":[{"url":"http://ADDR:7500"}]}}' -y < key > jwe` and `clevis
  decrypt < jwe` work; a Tang URL with an address and a port is accepted; the JWE for one server is about 2 KiB.
- `blkid -p DEV` exits 2 on an empty device.
- `cryptsetup luksFormat --type luks2 --batch-mode --key-file KEYFILE DEV`, `cryptsetup isLuks --type luks2
  DEV`, `cryptsetup close NAME`.
- A key on standard input opens the volume (`clevis decrypt < jwe | cryptsetup open --key-file - DEV NAME`),
  read whole, with no newline problem for 32 raw bytes.
- `cryptsetup open --test-passphrase --key-file K DEV` exits 0 for the right key and 2 with `No key available
  with this passphrase.` for a wrong one. With `--verbose` it prints `Key slot N unlocked.`.
- `cryptsetup luksAddKey --batch-mode --key-file OLD --new-keyfile NEW DEV`; `luksFormat` and `luksAddKey` both
  take `--pbkdf pbkdf2 --pbkdf-force-iterations 1000`.
- `cryptsetup luksRemoveKey --batch-mode --key-file OLD DEV` removes exactly the slot that key opens, so
  rotation needs no slot number.
- The packaged units: `/usr/lib/systemd/system/tangd.socket` has `ListenStream=80`, `Accept=true`, two
  `ExecStartPre=-` lines that chmod `/var/lib/tang/*.jwk` to 0440 and `chown -R _tang:_tang /var/lib/tang`, and
  `WantedBy=sockets.target`; `tangd@.service` has `StandardInput=socket`, `ExecStart=/usr/libexec/tangd
  /var/lib/tang`, `User=_tang`, `Group=_tang`. The key directory is `/var/lib/tang`, owner `_tang:_tang`, mode
  0750. Installing `tang` enables and starts `tangd.socket` on port 80 at once, and `avahi-daemon` starts
  itself on install.

### Established by running the scripts on three Debian 13 VMs

- `status` reads the threshold and the servers from the header of a real two-server `sss` JWE (3.8 KiB), so
  the layout the reader expects is the layout `clevis` writes.
- `init` works on a terminal and with `--key-file`; a second `init` is refused; `open --once`, `close`,
  `is-open` and `unwrap --check` work.
- With both key servers stopped, `open --once` exits 1 after one pass; a wrong 32-byte recovery key fails (1);
  a 20-byte one is refused untried (3); the right recovery key on standard input opens the volume.
- A loop device holding an ext4 labelled `hps-recovery` with a raw `state.key` is found by `blkid`, opens the
  volume, and is not left mounted.
- `rotate-add` then `rotate-abort` leaves one key slot and the old key working. `rotate --local` on a terminal
  ends with one slot, the old recovery key failing (exit 2), the new one opening, and `state.jwe.prev` kept.
- Tang keys under `/hps-persist/tang`, with the packaged unit, work and survive a reboot.
  `key-server-setup --port 7500 --no-mdns` leaves nothing listening on port 80.
- The unlock unit at boot: two hosts started together with the third key server stopped each opened by the
  other (10 s and 27 s after boot, the slower one on its second try). A host started alone stayed `activating`,
  printing `waiting for key servers` on the serial console every 15 to 18 seconds, and opened within 16 seconds
  of a key server coming back.
- The mount made by the unit is visible system-wide. `systemd-analyze verify` printed nothing for the three
  units of the first version. No clear-key file was left under `/run/hps-state-key` after any verb.

Faults found by that run and fixed in the second commit:

- The prompt unit did not work (see "Units"); replaced by login and `state-key open --recovery`.
- `key-server-setup` asked `systemctl cat tangd.socket` before systemd had re-read its units, so a drop-in
  removed by hand made it say the package was not installed. It now runs `systemctl daemon-reload` first, and
  a failure of `systemctl cat` while the unit file exists says so and exits 1; only a missing unit file says
  that the package is not installed (3).
- The thumbprints ran into the text after them: `tang-show-keys` does not end its output with a newline.
- `init` printed `device-mapper: remove ioctl on hps-state failed: Device or resource busy` at the close after
  `mkfs.ext4`. udev still held the mapping. `init` now runs `udevadm settle` before the close and tries the
  close up to five times, one second apart. The earlier assumption that no settle is needed was wrong.
- `status` said `volume: no as hps-state`; it now says `closed` or `open as hps-state`.

## Not established until run on Debian

The tests stand fakes in for `cryptsetup`, `clevis`, `blkid`, `curl`, `mount`, `umount`, `findmnt`,
`mkfs.ext4`, `lsblk`, `systemctl`, `udevadm`, `tang-show-keys` and `tangd-keygen`. What is listed here is what
the scripts rely on and no run has shown yet; the real run on a Debian 13 VM is to check each one.

Clevis and Tang

1. `clevis encrypt sss` with several Tang servers contacts every one at encryption time, so every server must
   answer when a key is wrapped even with a threshold below the count; the scripts check this first and stop.
2. `clevis encrypt sss ... -y` with a policy of more than one server (one server is established).
3. `clevis decrypt` with fewer than `t` servers answering exits non-zero and writes nothing to standard output.
   How long a server that is down, or does not resolve, delays an unwrap is not known beyond what the boot
   trial showed (an unwrap pass of a few seconds).
4. `.local` names of the key servers resolve at boot, from `libnss-mdns` and avahi, before the unlock unit
   needs them. The trial used address and port URLs.
5. `tangd-keygen DIR` exists and is found on `PATH` or beside the `tangd` binary, or `tangd` makes its keys
   on first use. The trial ran with keys already present.
6. `tang-show-keys PORT` works for a port other than 80 (the thumbprints are printed; the missing newline is
   handled).
7. The `ExecStartPre=` drop-in reset replaces the packaged lines when the key directory is not
   `/var/lib/tang` (the trial used the key directory drop-in with `/hps-persist/tang` and it worked).
8. `systemctl show tangd.socket -p Listen --value` prints `[::]:7500 (Stream)`-style entries (the script
   passed on the trial, so this holds at least for `--port 7500`); `ListenStream=N` binds IPv4 and IPv6.

cryptsetup

9. `cryptsetup luksFormat`, `open` and `luksAddKey` read the whole key file, 32 raw bytes (the trial ran them
   through the scripts; the standard-input form is the established one).
10. `cryptsetup luksRemoveKey --key-file OLD` removes the slot with `--batch-mode` in `rotate-finish` (the
    abort path was run on the trial; the finish path was run by `rotate --local`) and refuses to remove the
    last key slot. The script never removes a slot unless the other key has been shown to open the volume.
11. `cryptsetup close NAME` fails while the mapping is in use; the script treats any failure as busy (3). After
    `init` the close is retried five times, one second apart, after `udevadm settle`.

Block devices and mounts

12. `blkid -p DEV` exits 0 for a device that holds a LUKS header or any other filesystem signature (the empty
    case, exit 2, is established).
13. A recovery device with a partition table is found by its partition; a recovery device plugged in while the
    unlock loop runs is found at the next pass, with no stale `blkid` cache entry; vfat and exfat recovery
    devices mount (ext4 is established).
14. `lsblk -dn -o TYPE DEV` exits non-zero for a device that does not exist.
15. `findmnt -n -o SOURCE --mountpoint DIR` prints `/dev/mapper/NAME` (not `/dev/dm-N`) for the mounted volume
    (the unit's mount was found mounted by `is-open` on the trial, so this holds there).
16. A hard link on `hps-persist` (ext4) works for `state.jwe.prev` (a `state.jwe.prev` was kept on the trial).

systemd and the console

17. A person can log in on the serial console (the getty of that line) while the unlock unit is activating and
    run `state-key open --recovery`; the volume then opens and the unit finishes. The waiting line is printed
    on that console. This is the way that replaced the prompt unit and has not been run yet; the commands to
    check it are in "Checks for the console on the VM".
18. `network-online.target` is reached when the network is up (the boot trial opened both hosts, so a
    wait-online service was in effect there).
19. Bash 5.2 as on Debian 13: no here-string or temporary file carries a key (the scripts put every key in
    files under the tmpfs and never in a here-string).

## Checks for the console on the VM

The prompt unit failed and its cause is not known. These commands, run as root on a VM whose console is a
serial line with a getty (`serial-getty@ttyS0.service`), find out why and prove the way that replaced it. The
first group is diagnosis, for anyone who wants to bring a prompt unit back; the second is the proof of the
documented way.

Is the unlock unit waiting, and what did it say?

```
systemctl status hps-state-unlock.service
journalctl -b -u hps-state-unlock.service --no-pager | tail -n 20
```

Expected while waiting: `Active: activating (start)` and lines `waiting for key servers (to enter the recovery
key: log in on the console and run: state-key open --recovery)` about every 15 to 18 seconds. The same lines on
the serial console.

Does the waiting line reach the serial console, and is the getty on it?

```
cat /proc/cmdline
systemctl status serial-getty@ttyS0.service
```

The documented way (log in on the serial console, then):

```
state-key open --recovery
systemctl status hps-state-unlock.service
findmnt /var/lib/hps-ips
```

Expected: after the key is typed, `state-key` prints `the recovery key opened the volume` and `open and
mounted at /var/lib/hps-ips`; the unlock unit leaves `activating` and shows `active (exited)` within one retry
period; `findmnt` shows the volume. Also try a wrong key (exit 1) and a short one (exit 3), as on the first
trial.

Diagnosis of the old prompt unit, if wanted: restore the removed unit and script from the history of this
branch (the commit before the one that removed them), then run
`systemctl start hps-state-unlock.service`, and
`systemctl status hps-state-console.service` followed by
`journalctl -b -u hps-state-console.service --no-pager`. Things to look for: whether `Wants=` started it at
all (`systemctl list-dependencies hps-state-unlock.service`), whether it ran and exited (a status line
`Active: inactive (dead)` with an exit code), and whether `StandardInput=tty-force` on `/dev/console` failed
because the serial getty already has that line.
