#!/usr/bin/env bats
#
# Wiring of hps-log (docs/LOGGING.md): an ips-admin tool, open in the gate for
# its five read verbs only (host, ips, events, audit, attention), named by hps-op and OPERATOR.md. The reading itself
# is t/206-hps-log.t.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-206.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-log"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-log" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-log" "$@"
}

@test "hps-log is an ips-admin tool: allowlisted, a wrapper, named by hps-op and OPERATOR.md" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-log "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-log "* ]]
  [ -x "$ROOT/ips-admin/hps-log" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-log "$@"' "$ROOT/ips-admin/hps-log"
  grep -q 'hps-log' "$ROOT/bin/hps-op"
  grep -q '^| `hps-log` | `bin/hps-log` | `host`, `ips`, `events`, `audit`, `attention`' "$ROOT/docs/OPERATOR.md"
  [ -x "$ROOT/bin/hps-log" ]
}

@test "the ips-admin gate: hps-log host and ips pass with their options" {
  gate host 52:54:00:02:d3:ca --lines 50 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=host 52:54:00:02:d3:ca --lines 50 --json"* ]]
  gate host cnh-001 --since 60 --grep space
  [ "$status" -eq 0 ]
  gate ips --lines 500
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=ips --lines 500"* ]]
  gate source 10.100.1.20 --lines 20 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=source 10.100.1.20 --lines 20 --json"* ]]
  gate sources
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=sources"* ]]
}

@test "the ips-admin gate: hps-log dns passes with --outside, --grep and --since (the air-gap test's DNS read)" {
  gate dns --outside --lines 100 --since 2h --grep 10.15.0.12 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=dns --outside --lines 100 --since 2h --grep 10.15.0.12 --json"* ]]
  gate dns --grep ../x
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the ips-admin gate: hps-log tenant passes with a tenant name, --host and the common options, and nothing else" {
  gate tenant acme --host web01 --lines 100 --since 2h --grep error --min-level warning --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=tenant acme --host web01 --lines 100 --since 2h --grep error --min-level warning --json"* ]]
  gate tenant ../acme
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
  gate tenant acme --host ../x
  [ "$status" -eq 2 ]
  gate tenant 'a b'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the ips-admin gate: --min-level passes for host and ips (the browser's filtered log)" {
  gate host 52:54:00:02:d3:ca --lines 50 --min-level warning --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=host 52:54:00:02:d3:ca --lines 50 --min-level warning --json"* ]]
  gate ips --lines 50 --min-level error --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=ips --lines 50 --min-level error --json"* ]]
  gate host cnh-001 --min-level '../warning'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the ips-admin gate: events, audit and attention pass with their options, and only theirs" {
  gate events --lines 20 --since 1h --min-level warning --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=events --lines 20 --since 1h --min-level warning --json"* ]]
  gate audit --grep ctrl-exec-api --since 30m
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=audit --grep ctrl-exec-api --since 30m"* ]]
  gate attention --since 2h --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=attention --since 2h --json"* ]]
  gate attention
  [ "$status" -eq 0 ]
  gate attention --since '../x'
  [ "$status" -eq 2 ]
  gate events 'a b'
  [ "$status" -eq 2 ]
  gate audit /etc/passwd
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "the ips-admin gate: usage passes with --json and nothing else is a path" {
  gate usage
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=usage"* ]]
  gate usage --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-log args=usage --json"* ]]
  gate usage ../x
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
  grep -q 'usage \[--json\]' "$ROOT/docs/LOGGING.md"
  grep -q '`usage \[--json\]`' "$ROOT/docs/OPERATOR.md"
}

@test "the ips-admin gate: any other hps-log verb, or a path, is refused" {
  gate
  [ "$status" -eq 2 ]
  gate tail cnh-001
  [ "$status" -eq 2 ]
  [[ "$output" == *"only host, source, sources, ips, dns, tenant, events, audit, attention and usage"* ]]
  gate --json host cnh-001
  [ "$status" -eq 2 ]
  gate host ../../etc/passwd
  [ "$status" -eq 2 ]
  gate host 'a b'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}
