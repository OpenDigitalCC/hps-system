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
- `allowlist`: the agent's allowlist, in the format of `node-manager/bundle/allowlist` (profile `bootstrap` for the layer's
  own scripts, `node` for the node scripts of `node-scripts` and `bundle-refresh`; `ips-state-receive` takes raw input). It is in
  the LAYER BUNDLE, and the bundle's `init` writes the agent's `scripts.conf` from it at run time, each action at
  `/run/hps/bundle/actions/<name>`. The image holds none of it (`docs/BOOTSTRAP.md`, "The layer's bundle").
- `monitor-allowlist`, `scripts/layer-monitor`: the monitoring of a disk host (`docs/BOOTSTRAP.md`, "Monitoring"). `layer-monitor` is run by
  `init` before the agent step: when the image holds `nagios-check` (`ctrl-exec-agent-plugins`) and the standard checks
  (`monitoring-plugins-basic`) it builds `/run/hps/nagios-plugins/`, links `/run/hps/nagios-check`, writes
  `/etc/nagios-checks/checks.conf` (the checks of a base node, no pool checks) and leaves a marker, and `init` then adds the
  `nagios-check profile=node` line of `monitor-allowlist` to `scripts.conf`. When the image lacks them it writes nothing, logs one
  line and exits 0, and the host stays `NOT_MONITORED`. The action is the node bundle's `actions/nagios-check`, the checks in
  `plugins/` are those of `node-manager/nixos-26/plugins`.
- `scripts/agent-setup`: installs the package set (offline, from the boot server's HTTP), the ctrl-exec agent and its
  allowlist on a host HPS does not boot, and pairs it (`agent-setup --status` reports). `bin/hps-bootstrap-kit` packs this
  directory with `hps-state` for the boot server to serve (`docs/STATE.md` "The bootstrap kit").
- `lib/hps-log-forward`, `lib/hps-log-send`, `units/hps-log-forward.service`: the journal of the layer's own units to the boot server's syslog
  (`docs/BOOTSTRAP.md`, "The layer's logs"); started by `init`.
- `units/`: the layer's units (`hps-network`, `hps-layer-init`, `hps-bridges`, `hps-ips`, `hps-reserve-refresh`, `hps-state-unlock`,
  `hps-state.target`, `hps-agent-pair`). They are in the layer bundle; `init` writes them to `/run/systemd/system`.
- `init`, `defaults`, `node-scripts`, `perl-modules`, `network/`, `rollback-on-failure`: what the layer bundle is made of besides the
  scripts, units and allowlist: the boot sequence (`init`, run by `node-manager/bundle/bootstrap.sh`), the firmware paths, the
  list of node scripts it carries, the Perl modules the guard loads, the DHCP profile of the boot NIC, and the marker that makes a
  failed refresh put the old bundle back.
- `scripts/boot-disk-layout`: lays out the boot disk, or the mirrored pair of boot disks (GPT, BIOS and EFI boot parts,
  `hps-boot`, `hps-persist`, `hps-state`; RAID1 for a pair), and installs the boot loader on each disk. `--dry-run`
  prints the plan and changes nothing. It never touches a disk it is not named (`docs/BOOTSTRAP.md`, "The boot disk").
- `scripts/timesync-config`: points systemd-timesyncd at the boot server (`IPS_ADDRESS` of `bootstrap.conf`, else `hps.ips=`
  of the kernel line); run by `init`.
- The image is built by `bin/hps-bootstrap build` from `../bootstrap-image/` (the package list, the enabled and masked OS units
  and the overlay files) and holds none of these files; `docs/BOOTSTRAP.md`. These files go into the layer bundle
  (`node_bundle_tar <tree> layer`, `lib/functions.d/node-bundle-functions.sh`), which the boot server serves to a `BSL` host and
  the host keeps on `hps-persist`.

Nothing is installed by hand: the bundle's `init` links the scripts at `/usr/local/sbin/` and writes the units to
`/run/systemd/system` in RAM at every start. The configuration is
`/hps-persist/bootstrap.conf`. The scheme, each verb and the assumptions still to be checked on Debian are
in `docs/STATE-KEYS.md`; the tests are `scripts/tests/test_state2_*.bats`.
