#!/usr/bin/env bats
#
# hps-onboard unset-key and hps-onboard reservations through the operator API's gate
# (ips-admin/ips-admin-exec): hps-onboard is an open tool with no subcommand narrowing, so the gate
# passes the verbs and their plain-token arguments (MAC, key NAME, --dry-run, --json) and refuses
# what is not a plain token. The tool checks the key name and the MAC itself (t/125, t/305).

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-334.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-onboard"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-onboard" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-onboard" "$@"
}

@test "the gate passes unset-key with the MAC, --host-key NAME, --dry-run and --json" {
  gate unset-key 525400000009 --host-key boot_console --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=unset-key 525400000009 --host-key boot_console --dry-run"* ]]
  gate unset-key 52:54:00:00:00:09 --host-key boot_bridge --host-key boot_console --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=unset-key 52:54:00:00:00:09 --host-key boot_bridge --host-key boot_console --json"* ]]
}

@test "the gate passes reservations with and without --json" {
  gate reservations
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=reservations"* ]]
  gate reservations --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=reservations --json"* ]]
}

@test "the gate refuses a key name that is not a plain token, and does not run the tool" {
  local u
  for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' "a'b" 'a>b'; do
    gate unset-key 525400000009 --host-key "$u"
    [ "$status" -eq 2 ] || { echo "not refused: '$u'"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the verbs are documented where operator verbs are listed" {
  grep -q 'hps-onboard unset-key' "$ROOT/docs/QUICKREF.md"
  grep -q 'hps-onboard unset-key' "$ROOT/docs/OPERATOR.md"
  grep -q 'hps-onboard reservations' "$ROOT/docs/QUICKREF.md"
  grep -q 'hps-onboard reservations' "$ROOT/docs/OPERATOR.md"
}

@test "the usage text names both verbs" {
  run perl "$ROOT/bin/hps-onboard" --help
  [[ "$output" == *"hps-onboard unset-key <host> --host-key NAME"* ]]
  [[ "$output" == *"hps-onboard reservations [--json]"* ]]
}
