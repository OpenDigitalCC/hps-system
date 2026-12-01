#!/usr/bin/env bats
#
# hps-onboard accept-move through the operator API's gate (ips-admin/ips-admin-exec): hps-onboard is an
# open tool with no subcommand narrowing, so the gate passes the verb with its plain-token arguments
# (MAC, --dry-run, --json) and refuses what is not a plain token. The tool's own checks are t/308.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-339.XXXXXX")"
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

@test "the gate passes accept-move with the MAC, --dry-run and --json" {
  gate accept-move 525400000009 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-onboard args=accept-move 525400000009 --dry-run"* ]]
  gate accept-move 52:54:00:00:00:09 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=accept-move 52:54:00:00:00:09 --json"* ]]
}

@test "the gate refuses a MAC that is not a plain token, and does not run the tool" {
  local u
  for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' "a'b" 'a>b'; do
    gate accept-move "$u"
    [ "$status" -eq 2 ] || { echo "not refused: '$u'"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the verb is documented where operator verbs are listed" {
  grep -q 'hps-onboard accept-move' "$ROOT/docs/QUICKREF.md"
  grep -q 'hps-onboard accept-move' "$ROOT/docs/OPERATOR.md"
  grep -q 'hps-onboard accept-move' "$ROOT/docs/STARTER.md"
}

@test "the usage text names the verb" {
  run perl "$ROOT/bin/hps-onboard" --help
  [[ "$output" == *"hps-onboard accept-move <host> [--dry-run] [--json]"* ]]
}

@test "the key catalogue says accept-move releases both records" {
  grep -q 'accept-move' "$ROOT/lib/perl/HPS/Registry/Keys.pm"
  grep -q 'hps-onboard accept-move' "$ROOT/docs/REGISTRY-KEYS.md"
}
