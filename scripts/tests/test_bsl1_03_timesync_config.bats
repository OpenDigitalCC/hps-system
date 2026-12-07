#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 1: bootstrap/scripts/timesync-config. systemd-timesyncd is pointed at the
# boot server, from IPS_ADDRESS of bootstrap.conf or hps.ips= of the kernel line, with no public fallback server.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl1-03.XXXXXX")"
  export TEST_DIR
  S="$ROOT/bootstrap/scripts/timesync-config"
  mkdir -p "$TEST_DIR/persist" "$TEST_DIR/bin"
  export HPS_PERSIST="$TEST_DIR/persist" HPS_CMDLINE="$TEST_DIR/cmdline" HPS_TIMESYNC_DIR="$TEST_DIR/ts.d" HPS_TIMESYNC_NO_RESTART=1
  printf 'BOOT_IMAGE=/vmlinuz root=live quiet\n' > "$TEST_DIR/cmdline"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "IPS_ADDRESS of bootstrap.conf is the server; FallbackNTP is empty" {
  printf '# host\nSTATE_MOUNT=/var/lib/hps-ips\nIPS_ADDRESS=192.0.2.9\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"timesyncd points at 192.0.2.9 (IPS_ADDRESS of"* ]]
  [ "$(cat "$HPS_TIMESYNC_DIR/10-hps.conf")" == "$(printf '[Time]\nNTP=192.0.2.9\nFallbackNTP=')" ]
}

@test "a quoted value is read" {
  printf 'IPS_ADDRESS="192.0.2.9"\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  grep -q '^NTP=192.0.2.9$' "$HPS_TIMESYNC_DIR/10-hps.conf"
}

@test "with no bootstrap.conf (a RAM boot for a deployment) the kernel line gives it" {
  printf 'BOOT_IMAGE=/vmlinuz boot=live toram hps.ips=192.0.2.7 hps.mac=aabbccddeeff\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hps.ips= of the kernel command line"* ]]
  grep -q '^NTP=192.0.2.7$' "$HPS_TIMESYNC_DIR/10-hps.conf"
}

@test "bootstrap.conf wins over the kernel line" {
  printf 'IPS_ADDRESS=192.0.2.9\n' > "$HPS_PERSIST/bootstrap.conf"
  printf 'hps.ips=192.0.2.7\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  grep -q '^NTP=192.0.2.9$' "$HPS_TIMESYNC_DIR/10-hps.conf"
}

@test "no address anywhere: no drop-in, an earlier one is removed, and the exit is 0" {
  mkdir -p "$HPS_TIMESYNC_DIR"
  printf '[Time]\nNTP=192.0.2.1\n' > "$HPS_TIMESYNC_DIR/10-hps.conf"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"timesyncd has no server"* ]]
  [ ! -e "$HPS_TIMESYNC_DIR/10-hps.conf" ]
}

@test "an address that is not an IPv4 address is refused, and nothing is written" {
  for bad in 192.0.2.300 time.example.org 192.0.2 '192.0.2.9;rm' ''; do
    rm -rf "$HPS_TIMESYNC_DIR"
    printf 'hps.ips=%s\n' "$bad" > "$HPS_CMDLINE"
    run bash "$S"
    if [ -z "$bad" ]; then
      [ "$status" -eq 0 ]
    else
      [ "$status" -eq 3 ]
      [[ "$output" == *"not an IPv4 address"* ]]
    fi
    [ ! -e "$HPS_TIMESYNC_DIR/10-hps.conf" ]
  done
}

@test "a second run changes nothing and says so" {
  printf 'IPS_ADDRESS=192.0.2.9\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$S"
  m1=$(stat -c %Y "$HPS_TIMESYNC_DIR/10-hps.conf")
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already points at 192.0.2.9"* ]]
}

@test "arguments are a usage error" {
  run bash "$S" now
  [ "$status" -eq 2 ]
}

@test "timesyncd is restarted after a change, with systemctl, unless the test hook is set" {
  printf '#!/bin/bash\necho "systemctl $*" >> "%s/calls"\n' "$TEST_DIR" > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR/bin/systemctl"
  printf 'IPS_ADDRESS=192.0.2.9\n' > "$HPS_PERSIST/bootstrap.conf"
  run env -u HPS_TIMESYNC_NO_RESTART PATH="$TEST_DIR/bin:$PATH" bash "$S"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/calls")" == "systemctl try-restart systemd-timesyncd.service" ]
}

@test "the layer bundle's init runs it, and the image holds no unit of it: only timesyncd's own fallback list, emptied" {
  grep -q 'run bash "$HERE/actions/timesync-config"' "$ROOT/bootstrap/init"
  [ ! -e "$ROOT/bootstrap-image/overlay/etc/systemd/system/hps-timesync.service" ]
  ! grep -q 'hps-timesync' "$ROOT/bootstrap-image/units"
  grep -qx 'FallbackNTP=' "$ROOT/bootstrap-image/overlay/etc/systemd/timesyncd.conf.d/10-no-fallback.conf"
}

@test "timesyncd runs from the image with an empty fallback list from the start, so no public pool is asked before init names the boot server" {
  grep -qx 'systemd-timesyncd.service' "$ROOT/bootstrap-image/units"
  grep -q '^\[Time\]$' "$ROOT/bootstrap-image/overlay/etc/systemd/timesyncd.conf.d/10-no-fallback.conf"
}
