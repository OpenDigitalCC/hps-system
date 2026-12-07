#!/usr/bin/env bats
#
# Wiring of hps-key-servers (docs/OPERATOR.md): an ips-admin tool, open in the gate for its one read verb, named by hps-op and
# OPERATOR.md; the cluster key key_server_recovery is declared and documented. The reading itself is t/567-key-servers.t.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bks-01.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-key-servers"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-key-servers" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-key-servers" "$@"
}

@test "hps-key-servers is an ips-admin tool: allowlisted, a wrapper, named by hps-op and OPERATOR.md" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-key-servers "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-key-servers "* ]]
  [ -x "$ROOT/ips-admin/hps-key-servers" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-key-servers "$@"' "$ROOT/ips-admin/hps-key-servers"
  grep -q 'hps-key-servers' "$ROOT/bin/hps-op"
  grep -q '^| `hps-key-servers` | `bin/hps-key-servers` | `list' "$ROOT/docs/OPERATOR.md"
  [ -x "$ROOT/bin/hps-key-servers" ]
}

@test "the ips-admin gate: hps-key-servers list passes, with or without --json" {
  gate list --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-key-servers args=list --json"* ]]
  gate list
  [ "$status" -eq 0 ]
}

@test "the ips-admin gate: any other verb, or a path, is refused" {
  gate
  [ "$status" -eq 2 ]
  gate setup
  [ "$status" -eq 2 ]
  [[ "$output" == *"only list is open"* ]]
  gate --json list
  [ "$status" -eq 2 ]
  gate list ../../etc/passwd
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the recovery mark is a cluster key: declared, in the catalogue and in the docs" {
  grep -q "key => 'key_server_recovery'" "$ROOT/lib/perl/HPS/ClusterConfig.pm"
  grep -q "'key_server_recovery', 'cluster'" "$ROOT/lib/perl/HPS/Registry/Keys.pm"
  grep -q '^| `key_server_recovery` |' "$ROOT/docs/REGISTRY-KEYS.md"
  grep -q '^| `key_server_recovery` |' "$ROOT/docs/CLUSTER-CONFIG.md"
}

@test "hps-key-servers writes nothing: no registry or host write call in its tool or module" {
  run grep -nE 'host_set|cluster_set|host_delete|system_set' "$ROOT/bin/hps-key-servers" "$ROOT/lib/perl/HPS/KeyServers.pm"
  [ "$status" -eq 1 ]
}
