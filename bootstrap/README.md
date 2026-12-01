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
- `allowlist`: the two scripts for the agent's allowlist, in the format of `node-manager/bundle/allowlist`
  (profile `bootstrap`; `ips-state-receive` takes raw input). Not wired into any image yet.
- `scripts/agent-setup`: installs the package set (offline, from the boot server's HTTP), the ctrl-exec agent and its
  allowlist on a host HPS does not boot, and pairs it (`agent-setup --status` reports). `bin/hps-bootstrap-kit` packs this
  directory with `hps-state` for the boot server to serve (`docs/STATE.md` "The bootstrap kit").
- `units/`: `hps-state-unlock.service`, `hps-state.target`.

Install the scripts in `/usr/local/sbin/` and the units in `/etc/systemd/system/`. The configuration is
`/hps-persist/bootstrap.conf`. The scheme, each verb and the assumptions still to be checked on Debian are
in `docs/STATE-KEYS.md`; the tests are `scripts/tests/test_state2_*.bats`.
