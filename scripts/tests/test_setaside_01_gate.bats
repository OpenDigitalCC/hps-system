#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# hps-state replica-setaside through the operator gate (ips-admin/ips-admin-exec; docs/STATE.md, "A replica that is ahead"):
# one host and --apply are admitted; anything else is refused before the tool runs. While the state is frozen the dry run is
# open and --apply is refused with the freeze line.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/setaside-01.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/config"
  ln -s "$ROOT/lib" "$TEST_DIR/sys/lib"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  local t
  for t in hps-state hps-state-push-queued; do
    printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/$t"
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
  printf '#!/bin/bash\necho "$*" >> "$TEST_DIR/syslog"\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  LINE='ips-admin: refused: the state is frozen since 2027-01-15T08:00:00Z by tester (reason cutover): hps-state thaw ends the freeze'
}

teardown() { rm -rf "$TEST_DIR"; }

@test "replica-setaside: a host, and a host with --apply, reach hps-state" {
  run "$W/hps-state" replica-setaside bsl-a
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=replica-setaside bsl-a"* ]]
  run "$W/hps-state" replica-setaside bsl-a --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=replica-setaside bsl-a --apply"* ]]
  run "$W/hps-state" replica-setaside --apply 525400000011
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=replica-setaside --apply 525400000011"* ]]
}

@test "replica-setaside: no host, two hosts, a path option or a stray option is refused" {
  run "$W/hps-state" replica-setaside
  [ "$status" -eq 2 ]
  [[ "$output" == *"exactly one host"* ]]
  run "$W/hps-state" replica-setaside --apply
  [ "$status" -eq 2 ]
  run "$W/hps-state" replica-setaside bsl-a bsl-b
  [ "$status" -eq 2 ]
  run "$W/hps-state" replica-setaside bsl-a --root /x
  [ "$status" -eq 2 ]
  [[ "$output" == *"not open to ips-admin"* ]]
  run "$W/hps-state" replica-setaside bsl-a --force
  [ "$status" -eq 2 ]
  run "$W/hps-state" replica-setaside 'bsl-a;x'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "replica-setaside, frozen: the dry run is open and --apply is refused with the freeze line" {
  printf 'since=1800000000\nby=tester\nreason=cutover\n' > "$TEST_DIR/config/FREEZE"
  run "$W/hps-state" replica-setaside bsl-a
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=replica-setaside bsl-a"* ]]
  run --separate-stderr "$W/hps-state" replica-setaside bsl-a --apply
  [ "$status" -eq 2 ]
  [ "$stderr" == "$LINE" ]
  [[ "$output" != *"tool="* ]]
  run --separate-stderr "$W/hps-state" replica-setaside --apply bsl-a
  [ "$status" -eq 2 ]
  [ "$stderr" == "$LINE" ]
}
