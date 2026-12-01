# State volume and network keys

The IPS state of a disk host lives on an encrypted volume on the host's boot disk. The volume is opened at
boot by a key that is wrapped with Clevis against Tang servers on other hosts, so a disk taken out of the
building cannot open it, and a host in the building opens it by itself. Two fallbacks exist for a cold
start that no key server can answer: a recovery key typed at the console, and a recovery device plugged in.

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
  for ever. A person at the console may type the recovery key at any time.
- A key in the clear exists only in a file under `/run/hps-state-key/<pid>/` (a tmpfs, mode 0700, files 0600)
  and is removed when the command ends, by success, failure or signal. It is never an argument, an
  environment variable, a log line, standard output or a file elsewhere. `init` and `rotate` show the recovery
  key once, on `/dev/tty` only.

## Files

```
bootstrap/scripts/state-key           the verbs below (bash)
bootstrap/scripts/key-server-setup    makes a host a Tang key server (bash)
bootstrap/scripts/state-key-console   the console prompt for the recovery key (bash)
bootstrap/units/hps-state-unlock.service
bootstrap/units/hps-state-console.service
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
  `.new` and `.prev` exist, the policy's servers and threshold, each server reachable or not. The policy is
  read from the JWE header, which is not secret; when that is not possible, from the configuration (the
  output says which). No secret in the output.

`is-open`
: Exit 0 when the volume is open and mounted, 1 when not. Not in the first list of verbs; the console prompt
  uses it to know when to end.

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
- It ends by printing the URL (`http://NAME.local`, with `:PORT` when not 80), the key directory and the key
  thumbprints from `tang-show-keys`.

## Units

`hps-state-unlock.service` is `Type=oneshot`, `RemainAfterExit=yes`, `TimeoutStartSec=infinity`, ordered
after `network-online.target`, `tangd.socket` and `avahi-daemon.service`, and before `hps-state.target`. It
runs `state-key open`, so the retry has no end. Its output goes to the journal and the console. It uses no
sandboxing option (no `PrivateTmp`, `ProtectSystem` and the like): they would give it its own mount
namespace, and the mount of the state volume made inside it would not be seen by other units.

`hps-state.target` stands in for a mount unit, because the mount point is a setting (`STATE_MOUNT`) and
`state-key` does the mounting. Units that need the state say `Requires=hps-state.target` and
`After=hps-state.target`.

`hps-state-console.service` is wanted by the unlock unit and runs `state-key-console`, which asks for the
recovery key with `systemd-ask-password` on `/dev/console` and feeds the answer to `state-key open
--recovery` on standard input, again and again, until the volume is open. The unlock unit stops it
(`ExecStartPost`) when the volume has opened, so it is active only while the volume is closed. No unit logs the
key; `state-key` never writes it to a log, and the answer is held in the shell's memory only.

## How a person uses each fallback

Recovery key at the console
: At a cold start no key server can answer, the console shows `waiting for key servers`, and a prompt
  `HPS state volume: recovery key (base64), or plug in the recovery device:`. Type the base64 recovery key
  (it is not echoed) and press Enter. A wrong key shows `that key did not open the volume` and the prompt
  returns. From a login shell on the host the same thing is `state-key open --recovery`, typing the key when
  asked. Use `rewrap --recovery` afterwards if the key servers changed.

Recovery device
: Plug in a removable device with a filesystem labelled `hps-recovery` (or the `RECOVERY_LABEL` of the host)
  that holds a file `state.key` at its top: either the 32 raw bytes or the base64 text of them. Within one
  retry period the unlock loop finds it, mounts it read-only (no exec, no device files), reads the file,
  unmounts it and tries the key. A key of the wrong length is refused without being tried. The device is not
  needed again once the volume has opened. How the installer secures the device so that it does not leave
  with stolen hardware is not part of this step.

A host with neither a key server answering, nor a console, nor a recovery device waits for ever, by design.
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
  assume `/usr/local/sbin/state-key` and `/usr/local/sbin/state-key-console`.
- Anything that erases a volume, destroys a key as a goal, records evidence or keeps a key per tenant. A volume
  left half made by a failed `init` after the format has to be wiped by a person before `init` is run again.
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
- `state-key-console`, `hps-state-console.service`, `hps-state.target` and the verb `is-open` are additions the
  console prompt and the "equivalent of a mount unit" needed.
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

## Not established until run on Debian

The tests stand fakes in for `cryptsetup`, `clevis`, `blkid`, `curl`, `mount`, `umount`, `findmnt`,
`mkfs.ext4`, `lsblk`, `systemctl`, `systemd-ask-password`, `tang-show-keys` and `tangd-keygen`. Each of the
following is something the scripts rely on and the fakes assume. The real run on a Debian 13 VM is to check
each one. The fake `clevis` writes a JWE of the layout the reader of `status` expects, so the two agree by
construction; the first is the one most likely to differ.

Clevis and Tang

1. The layout of a real `clevis encrypt sss` JWE: the protected header carries `clevis.sss.t` and a `jwe`
   list of base64url headers (compact JWEs) whose own headers carry `clevis.tang.url`. `status` reads the
   threshold and URLs this way and falls back to the configuration when it finds none.
2. `clevis encrypt sss` with several Tang servers contacts every one at encryption time, so every server must
   answer when a key is wrapped even with a threshold below the count; the scripts check this first and stop.
3. `clevis encrypt sss ... -y` accepts `-y` for the Tang pins of the sss policy (tried with one server only).
4. `clevis decrypt` with fewer than `t` servers answering exits non-zero and writes nothing to standard
   output, and does not block for long: how long a server that is down, or does not resolve, delays an unwrap
   is not known; the retry period is 15 seconds on top of that.
5. `.local` names of the key servers resolve at boot, from `libnss-mdns` and avahi, before the unlock unit
   needs them. Address and port URLs are tried only with one server in the trial.
6. A `clevis decrypt` result is exactly the 32 bytes that were wrapped, with no added newline.
7. `tangd.socket` answers `GET /adv` on the port with the keys of the key directory; `tangd` makes its keys on
   first use, or `tangd-keygen DIR` (found on `PATH` or beside the `tangd` binary of `ExecStart`) makes them. It
   is not known that `tangd-keygen` is installed, or where.
8. `tang-show-keys PORT` prints the thumbprints and works for a port other than 80.
9. A Tang key directory under `/hps-persist` is readable and writable by `_tang` with the packaged unit's
   sandboxing options (the unit may restrict paths); the `ExecStartPre=` drop-in reset (`ExecStartPre=` on an
   empty line, then the new lines) replaces the packaged lines; `systemctl cat` shows the packaged lines and
   the drop-ins in order so that the script reads the lines in force.
10. `systemctl show tangd.socket -p Listen --value` prints `[::]:7500 (Stream)`-style entries: the script
    looks for `:PORT ` and, for another port, for no `:80 `.
11. `ListenStream=N` in the drop-in binds IPv4 and IPv6 as `ListenStream=80` does.

cryptsetup

12. `cryptsetup luksFormat`, `open` and `luksAddKey` read the whole key file, 32 raw bytes (established for
    standard input; the scripts use key files on the tmpfs).
13. `cryptsetup luksDump DEV` prints `Version:` with `2` and a `Keyslots:` section whose slots are lines of
    two spaces, a number and a colon; `status` counts them. No secret is in that output; `status` prints only
    the count.
14. `cryptsetup status NAME` exits 0 for an active mapping and non-zero otherwise; `cryptsetup open` on a name
    already in use fails.
15. `cryptsetup close NAME` fails while the mapping is in use; the script treats any failure as busy (3).
16. `cryptsetup luksRemoveKey --key-file OLD` does not ask for confirmation with `--batch-mode` and refuses to
    remove the last key slot. The script never removes a slot unless the other key has been shown to open the
    volume.
17. `--pbkdf pbkdf2 --pbkdf-force-iterations 1000` is accepted by `luksFormat` and `luksAddKey` (established)
    and the resulting slots unlock quickly and without a memory warning on a small machine.
18. The mapping `/dev/mapper/NAME` exists as soon as `cryptsetup open` returns, so `mkfs.ext4` and `mount` can
    follow at once; no `udevadm settle` is needed.

Block devices and mounts

19. `blkid -p DEV` exits 0 for a device that holds a LUKS header or any filesystem and 2 for an empty one
    (the empty case is established).
20. `blkid -o device -t LABEL=hps-recovery` lists the device of a recovery device plugged in after boot, with
    no stale cache entry, and exits non-zero when none; a recovery device with a partition table is found by its
    partition.
21. `mount -o ro,nodev,nosuid,noexec DEV DIR` detects the filesystem of a recovery device (ext4, vfat, exfat)
    and the kernel of the bootstrap layer has the driver.
22. `lsblk -dn -o TYPE DEV` exits non-zero for a device that does not exist.
23. `findmnt -n -o FSTYPE --target /run/hps-state-key` prints `tmpfs`, and `findmnt -n -o SOURCE --mountpoint
    DIR` prints `/dev/mapper/NAME` (not `/dev/dm-N`) for the mounted volume; the script compares it with
    `/dev/mapper/NAME`.
24. A hard link on `hps-persist` (ext4) works for `state.jwe.prev`.

systemd and the console

25. `Type=oneshot` with `TimeoutStartSec=infinity` stays "activating" while `state-key open` retries, and
    `ExecStartPost` runs once it exits 0.
26. `ExecStartPost=-/usr/bin/systemctl stop --no-block hps-state-console.service` is allowed from inside the
    unlock unit's own start job.
27. `Wants=hps-state-console.service` starts the console prompt in parallel with the unlock unit, and the
    console unit has no `After=` on it.
28. `network-online.target` is reached when the network is up: a wait-online service is enabled in the
    bootstrap image.
29. `StandardInput=tty-force` with `TTYPath=/dev/console` lets `systemd-ask-password --timeout=0` prompt on
    the console while boot messages scroll, and it prints the answer on standard output without logging it. A
    console that is serial only, or has several consoles, may need `TTYPath` set.
30. A mount made by `state-key` inside a service with no namespace options is seen system-wide, so units that
    `Require=hps-state.target` find the state at `STATE_MOUNT`.
31. `/dev/tty` is available to `state-key init` and `rotate --local` when run by a person at a console or
    over ssh with a terminal (`ssh -t`).
32. Bash 5.2 as on Debian 13: no here-string or temporary file carries a key (the scripts put every key
    in files under the tmpfs and never in a here-string).
