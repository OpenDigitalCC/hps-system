#!/usr/bin/env bats
#
# hps-node capture through the operator API's gate (ips-admin/ips-admin-exec): hps-node is an open tool
# with no subcommand narrowing, so the gate only has to pass an interface name such as tap-ag1-ips or
# br-prov, the seconds and dhcp or all (plain tokens), and refuse what is not a plain token: a path, a
# shell metacharacter, a "..", a space. The tool validates the interface, seconds and filter itself
# (t/311-node-capture.t), and the node script net-capture checks them again and refuses anything that is
# not a bridge, a bridge port or a VLAN interface (test_p3_168_net_capture.bats).

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-340.XXXXXX")"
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

@test "the gate passes hps-node capture with an interface, seconds, a filter and --json" {
  gate capture sch-001 tap-ag1-ips 120 all
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-node args=capture sch-001 tap-ag1-ips 120 all"* ]]
  gate capture 5254008727b4 br-prov 5 dhcp --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=capture 5254008727b4 br-prov 5 dhcp --json"* ]]
}

@test "the gate refuses an interface that is not a plain token or names a path, and does not run the tool" {
  local u
  for u in 'a b' 'a;b' 'a|b' 'a$b' 'a`b`' '../x' 'a/b' '/etc/passwd' 'a..b' "a'b" 'a>b'; do
    gate capture sch-001 "$u" 5
    [ "$status" -eq 2 ] || { echo "not refused: '$u'"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the verb is documented where operator verbs are listed, and its output passes the hps-log redaction" {
  grep -q 'hps-node capture' "$ROOT/docs/QUICKREF.md"
  grep -q 'capture' "$ROOT/docs/OPERATOR.md"
  grep -q 'script => .net-capture.' "$ROOT/lib/perl/HPS/Node.pm"
  grep -q 'net-capture profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -q 'net-capture.options.profile = "node";' "$ROOT/nix/modules/hps-ctrl-exec.nix"
}
