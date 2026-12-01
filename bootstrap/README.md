# bootstrap

Host-side scripts and systemd units of the bootstrap layer of a disk host: the small Debian system on the
boot disk that opens the encrypted state volume at boot and starts what depends on it. They run as root on
that host, never on the boot server. Bash only.

- `scripts/state-key`: creates the LUKS2 state volume, wraps its one key with Clevis against Tang
  servers on other hosts, opens the volume at boot (retry, recovery device, console key), rewraps and rotates.
- `scripts/key-server-setup`: makes a host a Tang key server (socket, port, key directory, mDNS).
- `scripts/state-key-console`: the console prompt for the recovery key.
- `units/`: `hps-state-unlock.service`, `hps-state-console.service`, `hps-state.target`.

Install the scripts in `/usr/local/sbin/` and the units in `/etc/systemd/system/`. The configuration is
`/hps-persist/bootstrap.conf`. The scheme, each verb and the assumptions still to be checked on Debian are
in `docs/STATE-KEYS.md`; the tests are `scripts/tests/test_state2_*.bats`.
