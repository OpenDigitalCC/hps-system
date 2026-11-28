#!/usr/bin/env bats
#
# hps-node journal through the operator API's gate (ips-admin/ips-admin-exec): hps-node is an open tool
# with no subcommand narrowing, so the gate only has to pass a unit name such as libvirt-guests.service
# (letters, digits and . - are plain tokens) and refuse what is not a plain token: a path, a shell
# metacharacter, a "..", a space. The tool validates the unit and --lines itself (t/303-node-journal.t).

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-331.XXXXXX")"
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

@test "the gate passes hps-node journal with a unit name that has dots and dashes, --lines and --json" {
  gate journal tch-004 libvirt-guests.service
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-node args=journal tch-004 libvirt-guests.service"* ]]
  gate journal 5254008727b4 libvirtd --lines 50 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=journal 5254008727b4 libvirtd --lines 50 --json"* ]]
  gate journal tch-004 'getty@ttyS0.service'
  [ "$status" -eq 0 ]
}

@test "the gate refuses a unit that is not a plain token or names a path, and does not run the tool" {
  local u
  for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' '../x' 'a/b' '/etc/passwd' 'a..b' "a'b" 'a>b'; do
    gate journal tch-004 "$u"
    [ "$status" -eq 2 ] || { echo "not refused: '$u'"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the verb is documented where operator verbs are listed" {
  grep -q 'hps-node journal' "$ROOT/docs/QUICKREF.md"
  grep -q 'journal' "$ROOT/docs/OPERATOR.md"
}

@test "the verb's output passes the hps-log redaction, applied on the IPS, and the docs say so" {
  grep -q 'is_secret' "$ROOT/lib/perl/HPS/Node.pm"
  grep -q 'redacted' "$ROOT/docs/QUICKREF.md"
  grep -q 'Redaction' "$ROOT/docs/OPERATOR.md"
  # no second rule set: Node.pm calls the function of HPS::Log and carries no hex or PEM pattern of its own
  run grep -q '0-9A-Fa-f' "$ROOT/lib/perl/HPS/Node.pm"
  [ "$status" -ne 0 ]
}
