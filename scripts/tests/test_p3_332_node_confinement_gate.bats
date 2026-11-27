#!/usr/bin/env bats
#
# hps-node confinement through the operator API's gate (ips-admin/ips-admin-exec): hps-node is an open
# tool with no subcommand narrowing, so the gate has to pass `confinement <host> [--json]` (a host name
# with dashes, or a MAC) and refuse what is not a plain token. The tool validates the rest itself
# (t/304-node-confinement.t).

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-332.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-node"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-node" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-node" "$@"
}

@test "the gate passes hps-node confinement with a host name or a MAC and --json" {
  gate confinement tch-004
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-node args=confinement tch-004"* ]]
  gate confinement 5254008727b4 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=confinement 5254008727b4 --json"* ]]
  gate confinement 52:54:00:87:27:b4
  [ "$status" -eq 0 ]
}

@test "the gate refuses a host that is not a plain token, and does not run the tool" {
  local u
  for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' '../x' 'a/b' "a'b"; do
    gate confinement "$u"
    [ "$status" -eq 2 ] || { echo "not refused: '$u'"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the check is named next to the rule: QUICKREF, OPERATOR and CONFINEMENT" {
  grep -q 'hps-node confinement' "$ROOT/docs/QUICKREF.md"
  grep -q 'hps-node confinement' "$ROOT/docs/OPERATOR.md"
  grep -q 'hps-node confinement' "$ROOT/docs/CONFINEMENT.md"
}
