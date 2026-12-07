# bootstrap

Host-side scripts and systemd units of the bootstrap layer of a disk host: the small Debian system on the
boot disk that opens the encrypted state volume at boot and starts what depends on it. They run as root on
that host, never on the boot server. Bash only.

- `scripts/state-key`: creates the LUKS2 state volume, wraps its one key with Clevis against Tang
  servers on other hosts, opens the volume at boot (retry, recovery device, typed recovery key), rewraps and rotates.
- `scripts/key-server-setup`: makes a host a Tang key server (socket, port, key directory, mDNS).
- `scripts/ips-state-receive` and `scripts/ips-state-status`: the node scripts through which the boot server
  sends its state to this host (`begin`, `chunk`, `commit`; status). The ctrl-exec agent runs them as root. They
  refuse unless the state volume is mounted at `STATE_MOUNT` of `bootstrap.conf`. They look for `hps-state` beside
  themselves and then in `/usr/local/sbin`; it loads `HPS/State/Receive.pm` from `../lib/perl` of its directory
  (for `/usr/local/sbin`, `/usr/local/lib/perl`). Core Perl modules only.
- `scripts/disk-show`: reads the boot disks (partition table, arrays, each ESP and boot partition mounted read only, the
  firmware's boot entries) and changes nothing; `hps-bootstrap disk-show HOST` runs it through ctrl-exec (`docs/BOOTSTRAP.md`,
  "Reading the boot disks").
- `allowlist`: the two scripts for the agent's allowlist, in the format of `node-manager/bundle/allowlist`
  (profile `bootstrap`; `ips-state-receive` takes raw input). `hps-bootstrap build` writes it into the image's
  `scripts.conf` (`docs/BOOTSTRAP.md`).
- `scripts/agent-setup`: installs the package set (offline, from the boot server's HTTP), the ctrl-exec agent and its
  allowlist on a host HPS does not boot, and pairs it (`agent-setup --status` reports). `bin/hps-bootstrap-kit` packs this
  directory with `hps-state` for the boot server to serve (`docs/STATE.md` "The bootstrap kit").
- `units/`: `hps-state-unlock.service`, `hps-state.target`.
- `scripts/boot-disk-layout`: lays out the boot disk, or the mirrored pair of boot disks (GPT, BIOS and EFI boot parts,
  `hps-boot`, `hps-persist`, `hps-state`; RAID1 for a pair), and installs the boot loader on each disk. `--dry-run`
  prints the plan and changes nothing. It never touches a disk it is not named (`docs/BOOTSTRAP.md`, "The boot disk").
- `scripts/timesync-config`: points systemd-timesyncd at the boot server (`IPS_ADDRESS` of `bootstrap.conf`, else `hps.ips=`
  of the kernel line); run by `hps-timesync.service` of the image.
- The image itself is built by `bin/hps-bootstrap build` from `../bootstrap-image/` (the package list, the units, the
  masks and the overlay files) and these scripts; `docs/BOOTSTRAP.md`.

Install the scripts in `/usr/local/sbin/` and the units in `/etc/systemd/system/`. The configuration is
`/hps-persist/bootstrap.conf`. The scheme, each verb and the assumptions still to be checked on Debian are
in `docs/STATE-KEYS.md`; the tests are `scripts/tests/test_state2_*.bats`.
