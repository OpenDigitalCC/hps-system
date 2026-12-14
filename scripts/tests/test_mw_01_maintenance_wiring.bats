#!/usr/bin/env bats
#
# Wiring of hps-maintenance (docs/OPERATOR.md, "Maintenance windows"): an ips-admin tool with three open verbs, each with
# its own options; named by hps-op, OPERATOR.md, QUICKREF.md; the two cluster keys are declared and documented. While the
# state is frozen the gate lets show through and refuses open and close. The tool itself is t/599-maintenance-window.t.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/mw-01.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/config"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-maintenance"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-maintenance" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-maintenance" "$@"
}

@test "hps-maintenance is an ips-admin tool: allowlisted, a wrapper, named by hps-op, OPERATOR.md and QUICKREF.md" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-maintenance "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-maintenance "* ]]
  [ -x "$ROOT/ips-admin/hps-maintenance" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-maintenance "$@"' "$ROOT/ips-admin/hps-maintenance"
  grep -q 'hps-maintenance' "$ROOT/bin/hps-op"
  grep -q '^| `hps-maintenance` | `bin/hps-maintenance` | `open --reason TOKEN' "$ROOT/docs/OPERATOR.md"
  grep -q '^## Maintenance windows$' "$ROOT/docs/OPERATOR.md"
  grep -q '^## hps-maintenance$' "$ROOT/docs/QUICKREF.md"
  [ -x "$ROOT/bin/hps-maintenance" ]
}

@test "the ips-admin gate: the three verbs pass with their own options" {
  gate open --reason dl360-move
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=open --reason dl360-move"* ]]
  gate open --reason dl360-move --scope sch-001,sch-002 --until 2026-12-14T17:00Z
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=open --reason dl360-move --scope sch-001,sch-002 --until 2026-12-14T17:00Z"* ]]
  gate open --until 2026-12-14T17:00:30Z --reason x --scope all
  [ "$status" -eq 0 ]
  gate close
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=close"* ]]
  gate close --id 20261214-001
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=close --id 20261214-001"* ]]
  gate show
  [ "$status" -eq 0 ]
  gate show --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=show --json"* ]]
}

@test "the ips-admin gate: no other verb, no option of another verb, no word, no path" {
  gate
  [ "$status" -eq 2 ]
  gate setup
  [ "$status" -eq 2 ]
  [[ "$output" == *"only open, close and show are open"* ]]
  gate show --reason x
  [ "$status" -eq 2 ]
  gate close --json
  [ "$status" -eq 2 ]
  gate open --id 20261214-001
  [ "$status" -eq 2 ]
  gate show --id 20261214-001
  [ "$status" -eq 2 ]
  gate open --reason=x
  [ "$status" -eq 2 ]
  gate open --reason
  [ "$status" -eq 2 ]
  [[ "$output" == *"--reason needs a value"* ]]
  gate open --reason x extra
  [ "$status" -eq 2 ]
  gate open --reason x --apply
  [ "$status" -eq 2 ]
  gate open --reason 'two words'
  [ "$status" -eq 2 ]
  gate open --reason ../x
  [ "$status" -eq 2 ]
  gate --json show
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "frozen: show passes the gate, open and close are refused with the freeze line and the tool does not run" {
  printf 'since=1800000000\nby=tester\nreason=cutover\n' > "$TEST_DIR/config/FREEZE"
  gate show
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-maintenance args=show"* ]]
  gate show --json
  [ "$status" -eq 0 ]
  gate open --reason dl360-move
  [ "$status" -eq 2 ]
  [[ "$output" == *"the state is frozen"* ]]
  [[ "$output" != *"tool="* ]]
  gate close
  [ "$status" -eq 2 ]
  [[ "$output" == *"the state is frozen"* ]]
  [[ "$output" != *"tool="* ]]
}

@test "the two keys are cluster keys: in the catalogue and in the generated document" {
  grep -q "'maintenance_window', 'cluster', 'json'" "$ROOT/lib/perl/HPS/Registry/Keys.pm"
  grep -q "'maintenance_last', 'cluster', 'json'" "$ROOT/lib/perl/HPS/Registry/Keys.pm"
  grep -q '^| `maintenance_window` |' "$ROOT/docs/REGISTRY-KEYS.md"
  grep -q '^| `maintenance_last` |' "$ROOT/docs/REGISTRY-KEYS.md"
}

@test "the window changes no behaviour: nothing but the tool and its module reads either key" {
  run grep -rnE "maintenance_(window|last)" "$ROOT/bin" "$ROOT/lib/perl" "$ROOT/lib/functions.d" "$ROOT/http" "$ROOT/scripts" -l --exclude-dir=tests
  [ "$status" -eq 0 ]
  [[ "$output" == *"lib/perl/HPS/Maintenance.pm"* ]]
  [[ "$output" == *"lib/perl/HPS/Registry/Keys.pm"* ]]
  [[ "$output" != *"hps-monitor"* ]]
  [[ "$output" != *"hps-issue"* ]]
  [[ "$output" != *"HPS/Issues"* ]]
  [[ "$output" != *"HPS/Workload"* ]]
}
