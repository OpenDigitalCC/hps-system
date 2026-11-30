#!/usr/bin/env bats
#
# Wiring of hps-starter as an ips-admin tool (docs/STARTER.md, docs/OPERATOR.md): open in
# the gate for the read verbs list and verify only; sync (fetches) and add-local (writes)
# are refused, as is anything that is not a plain token or names a file.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-303.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-starter"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-starter" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-starter" "$@"
}

@test "hps-starter is an ips-admin tool: allowlisted, a wrapper, named by hps-op and OPERATOR.md" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-starter "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-starter "* ]]
  [ -x "$ROOT/ips-admin/hps-starter" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-starter "$@"' "$ROOT/ips-admin/hps-starter"
  grep -q 'hps-issues-input, hps-starter[,)]' "$ROOT/bin/hps-op"
  grep -q '^| `hps-starter` | `bin/hps-starter` | `list`, `verify`' "$ROOT/docs/OPERATOR.md"
  [ -x "$ROOT/bin/hps-starter" ]
}

@test "the ips-admin gate: hps-starter list and verify pass with their options" {
  gate list
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-starter args=list"* ]]
  gate list --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-starter args=list --json"* ]]
  gate verify
  [ "$status" -eq 0 ]
  gate verify nixos --release 26.05
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-starter args=verify nixos --release 26.05"* ]]
}

@test "the ips-admin gate: every other hps-starter verb is refused, the tool is not run" {
  local v
  for v in sync add-local help --help -h '' fetch delete prune Verify LIST; do
    gate "$v" nixos
    [ "$status" -eq 2 ] || { echo "not refused: '$v'"; false; }
    [[ "$output" == *"only list and verify"* ]]
    [[ "$output" != *"tool="* ]]
  done
  gate
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
  gate --json list
  [ "$status" -eq 2 ]
}

@test "the ips-admin gate: a path or a non-token argument to a read verb is refused" {
  gate verify nixos --resources /tmp/x
  [ "$status" -eq 2 ]
  gate list --resources ../etc
  [ "$status" -eq 2 ]
  gate verify 'a b'
  [ "$status" -eq 2 ]
  gate verify 'nixos;sync'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}
