#!/usr/bin/env bats
#
# Wiring of the issue register (docs/ISSUES.md): hps-issues is an ips-admin tool
# open in the gate for list, show, open, resolve and note, named by hps-op and
# OPERATOR.md; hps-issue-watch is a supervised program filed by rsyslog under
# ips/hps-issue-watch/. The register, the watcher and the healer themselves are
# t/222-issues.t, t/223-issue-watch.t and t/224-issue-heal.t.

bats_require_minimum_version 1.5.0

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-222.XXXXXX")"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin"
  printf 'HPS_SYSTEM_BASE=%s\n' "$TEST_DIR/sys" > "$TEST_DIR/hps.conf"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$TEST_DIR/sys/bin/hps-issues"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/sys/bin/hps-issues" "$TEST_DIR/bin/logger"
}

teardown() {
  rm -rf "$TEST_DIR"
}

gate() {
  HPS_BASE="$TEST_DIR" PATH="$TEST_DIR/bin:$PATH" run "$ROOT/ips-admin/hps-issues" "$@"
}

@test "hps-issues is an ips-admin tool: allowlisted, a wrapper, named by hps-op and OPERATOR.md" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-issues "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-issues "* ]]
  [ -x "$ROOT/ips-admin/hps-issues" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-issues "$@"' "$ROOT/ips-admin/hps-issues"
  grep -q 'hps-issues' "$ROOT/bin/hps-op"
  grep -q '^| `hps-issues` | `bin/hps-issues` | `list`, `show`, `open`, `resolve`, `note`, `retry`' "$ROOT/docs/OPERATOR.md"
  [ -x "$ROOT/bin/hps-issues" ]
  [ -x "$ROOT/bin/hps-issue-watch" ]
}

@test "the ips-admin gate: the six hps-issues verbs pass with their options and words" {
  gate list --all --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-issues args=list --all --json"* ]]
  gate show 20261112-001 --json
  [ "$status" -eq 0 ]
  gate open --kind mirror-leg --key-field host=tch-002 --key-field mirror=probe-tch-002-root --summary leg lost
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=open --kind mirror-leg --key-field host=tch-002 --key-field mirror=probe-tch-002-root --summary leg lost"* ]]
  gate open --kind mirror-leg --key-field leg=iqn.2026-01.lab.nas:x@192.0.2.50:3260
  [ "$status" -eq 0 ]
  gate resolve 20261112-001 --by replaced the cable
  [ "$status" -eq 0 ]
  gate note 20261112-001 looking at it
  [ "$status" -eq 0 ]
  gate retry 20261112-001
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-issues args=retry 20261112-001"* ]]
}

@test "the ips-admin gate: any other hps-issues verb, a space or a path is refused" {
  gate
  [ "$status" -eq 2 ]
  gate watch
  [ "$status" -eq 2 ]
  [[ "$output" == *"only list, show, open, resolve, note and retry"* ]]
  gate --json list
  [ "$status" -eq 2 ]
  gate show ../../etc/passwd
  [ "$status" -eq 2 ]
  gate note 20261112-001 'two words'
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
}

@test "supervisor runs hps-issue-watch loop as root, logging to syslog" {
  local f="$ROOT/lib/functions.d/configure-supervisor.sh"
  run awk '/^\[program:hps-issue-watch\]/ {f=1} f {print} f && /^environment=/ {exit}' "$f"
  [[ "$output" == *"command=\${HPS_SYSTEM_BASE}/bin/hps-issue-watch loop"* ]]
  [[ "$output" == *"user=root"* ]]
  [[ "$output" == *"autorestart=true"* ]]
  [[ "$output" == *"stdout_logfile=syslog"* ]]
  [[ "$output" == *"stderr_logfile=syslog"* ]]
}

@test "rsyslog files the hps-issue-watch program like the other IPS services" {
  grep -q '"hps-monitor", "hps-issue-watch", "hps-log-rotate"' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
}

@test "the shipped rules parse, and the tools pass perl -c" {
  run perl -I "$ROOT/lib/perl" "$ROOT/bin/hps-issue-watch" check-rules "$ROOT/lib/hps-issue-rules.conf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"7 marker rule(s), 21 line rule(s)"* ]]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-issues"
  [ "$status" -eq 0 ]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-issue-watch"
  [ "$status" -eq 0 ]
}

@test "the issues doc names the marker, the rules file, the register path and the program" {
  grep -q 'HPS-ISSUE open kind=mirror-leg' "$ROOT/docs/ISSUES.md"
  grep -q 'lib/hps-issue-rules.conf' "$ROOT/docs/ISSUES.md"
  grep -q 'clusters/<cluster>/issues/<id>.json' "$ROOT/docs/ISSUES.md"
  grep -q 'program:hps-issue-watch' "$ROOT/docs/ISSUES.md"
}

@test "hps-issues-input is allowlisted, input=raw, with its wrapper (IPS-34 item 17)" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-issues-input "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " == *" hps-issues-input "* ]]
  [ -x "$ROOT/ips-admin/hps-issues-input" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-issues-input "$@"' "$ROOT/ips-admin/hps-issues-input"
  grep -q '^| `hps-issues-input` | `bin/hps-issues` |' "$ROOT/docs/OPERATOR.md"
  grep -q 'hps-issues-input' "$ROOT/bin/hps-op"
}

@test "hps-issues-input: resolve, note and open pass with their stdin as the run's input, '-' as a token" {
  printf '#!/bin/bash\necho "tool=${0##*/} args=$* stdin=$(cat)"\n' > "$TEST_DIR/sys/bin/hps-issues"
  run bash -c "printf 'a whole sentence' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' resolve 20261112-001 --by -"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-issues args=resolve 20261112-001 --by - stdin=a whole sentence"* ]]
  run bash -c "printf 'x/y' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' note 20261112-001 -"
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=note 20261112-001 - stdin=x/y"* ]]
  run bash -c "printf 'sum' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' open --kind disk --key-field host=n1 --summary -"
  [ "$status" -eq 0 ]
}

@test "hps-issues-input: no other verb, and the arguments are still plain tokens" {
  for v in list show retry watch; do
    run bash -c "printf 'x' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' $v 20261112-001"
    [ "$status" -eq 2 ]
    [[ "$output" == *"only resolve, note and open take a text from the input"* ]]
  done
  run bash -c "printf 'x' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' note 20261112-001 'two words'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a plain token"* ]]
}

@test "the plain hps-issues gate carries '-' as a token (its stdin is /dev/null)" {
  gate resolve 20261112-001 --by -
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=resolve 20261112-001 --by -"* ]]
}

@test "supervisor runs hps-dhcp-guard loop as root, logging to syslog" {
  local f="$ROOT/lib/functions.d/configure-supervisor.sh"
  run awk '/^\[program:hps-dhcp-guard\]/ {f=1} f {print} f && /^environment=/ {exit}' "$f"
  [[ "$output" == *"command=\${HPS_SYSTEM_BASE}/bin/hps-dhcp-guard loop"* ]]
  [[ "$output" == *"user=root"* ]]
  [[ "$output" == *"autorestart=true"* ]]
  [[ "$output" == *"stdout_logfile=syslog"* ]]
  [[ "$output" == *"stderr_logfile=syslog"* ]]
  [ -x "$ROOT/bin/hps-dhcp-guard" ]
  run perl -I "$ROOT/lib/perl" -c "$ROOT/bin/hps-dhcp-guard"
  [ "$status" -eq 0 ]
}

@test "a sentence given as an argument is refused with the way that works: hps-issues-input, '-' and the input" {
  gate resolve 20261112-001 --by 'peer checked by hand'
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a plain token"* ]]
  [[ "$output" == *"use the tool hps-issues-input"* ]]
  [[ "$output" == *"--input hps-issues-input resolve ID --by -"* ]]
  gate note 20261112-001 'a/b'
  [ "$status" -eq 2 ]
  [[ "$output" == *"use the tool hps-issues-input"* ]]
  run bash -c "printf 'x' | HPS_BASE='$TEST_DIR' PATH='$TEST_DIR/bin:$PATH' '$ROOT/ips-admin/hps-issues-input' resolve 20261112-001 --by 'two words'"
  [ "$status" -eq 2 ]
  [[ "$output" == *"the text is not an argument here"* ]]
}
