#!/usr/bin/env bats
#
# The verbs of adopt or ignore through the operator API's gate (ips-admin/ips-admin-exec): hps-onboard is an open
# tool with no subcommand narrowing, so the gate passes each verb form with its plain-token arguments and refuses what
# is not a plain token. While the state is frozen the reads (offered, roles) stay open and the writes are refused.
# The tool's own checks are t/601.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-603.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/hps-config"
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

@test "the gate passes every new verb form with plain tokens" {
  local f
  for f in "offered" "offered --json" "offered --ignored --json" "adopt 525400000009" "adopt 52:54:00:00:00:09 --dry-run --json" \
           "adopt all" "adopt all --dry-run" "ignore 525400000009" "ignore 525400000009 --dry-run --json" "unignore 525400000009" \
           "unignore 525400000009 --json" "roles 525400000009" "roles 525400000009 --json" "roles sch-001 --json"; do
    # shellcheck disable=SC2086
    gate $f
    [ "$status" -eq 0 ] || { echo "refused: $f ($output)"; false; }
    [[ "$output" == *"tool=hps-onboard args=$f"* ]] || { echo "not passed as given: $f ($output)"; false; }
  done
}

@test "the gate passes assign with --override-eligibility" {
  gate assign 525400000009 --type SCH --profile STARTER --os x86_64:nixos:26.05 --override-eligibility
  [ "$status" -eq 0 ]
  [[ "$output" == *"--override-eligibility"* ]]
}

@test "the gate refuses a MAC that is not a plain token, and does not run the tool" {
  local u v
  for v in adopt ignore unignore roles; do
    for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' "a'b" 'a>b'; do
      gate "$v" "$u"
      [ "$status" -eq 2 ] || { echo "not refused: $v '$u'"; false; }
      [[ "$output" != *"tool="* ]]
    done
  done
}

@test "while the state is frozen the reads are open and the writes are refused" {
  : > "$TEST_DIR/hps-config/FREEZE"
  gate offered --json
  [ "$status" -eq 0 ]
  gate roles 525400000009 --json
  [ "$status" -eq 0 ]
  local v
  for v in "adopt 525400000009" "adopt all" "ignore 525400000009" "unignore 525400000009"; do
    # shellcheck disable=SC2086
    gate $v
    [ "$status" -ne 0 ] || { echo "not refused while frozen: $v"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the usage text names every new verb and the option" {
  run perl "$ROOT/bin/hps-onboard" --help
  [[ "$output" == *"hps-onboard offered [--ignored] [--json]"* ]]
  [[ "$output" == *"hps-onboard adopt <mac|host|all> [--dry-run] [--json]"* ]]
  [[ "$output" == *"hps-onboard ignore <mac|host> [--dry-run] [--json]"* ]]
  [[ "$output" == *"hps-onboard unignore <mac|host> [--dry-run] [--json]"* ]]
  [[ "$output" == *"hps-onboard roles <host> [--json]"* ]]
  [[ "$output" == *"--override-eligibility"* ]]
}

@test "the verbs are documented where operator verbs are listed" {
  local v
  for v in offered adopt ignore unignore roles; do
    grep -q "hps-onboard $v" "$ROOT/docs/QUICKREF.md" || { echo "QUICKREF lacks $v"; false; }
    grep -q "hps-onboard $v" "$ROOT/docs/OPERATOR.md" || { echo "OPERATOR lacks $v"; false; }
  done
  grep -q 'onboard_new_machines' "$ROOT/docs/CLUSTER-CONFIG.md"
  grep -q 'onboard_new_machines' "$ROOT/docs/REGISTRY-KEYS.md"
  [ -f "$ROOT/changelog.d/2026-12-15-adopt-or-ignore.md" ]
}
