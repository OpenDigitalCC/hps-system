#!/usr/bin/env bats
#
# Step 12 batch 3b: the boot server writes the bootstrap kit at every start
# (supervisor_publish_bootstrap_kit, called by supervisor_prepare_services), so the kit a host fetches
# matches the code the boot server runs. Idempotent, one log line, never fails the start.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-405.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TREE="$TEST_DIR/sys"
  RES="$TEST_DIR/res"
  mkdir -p "$TREE/bootstrap/scripts" "$TREE/bin" "$TREE/lib/perl/HPS/State" "$RES"
  printf '#!/bin/bash\n' > "$TREE/bootstrap/scripts/agent-setup"
  printf '#!/bin/bash\n' > "$TREE/bin/hps-state"
  printf 'package X; 1;\n' > "$TREE/lib/perl/HPS/State/Receive.pm"
  cp "$ROOT/bin/hps-bootstrap-kit" "$TREE/bin/hps-bootstrap-kit"
  chmod +x "$TREE/bin/hps-bootstrap-kit"
  hps_log() { echo "$1 $2" >> "$TEST_DIR/log"; }
  hps_get_config() { [[ "$1" == resources ]] && echo "$RES" || return 1; }
  export -f hps_log hps_get_config
  export RES
  export HPS_SYSTEM_BASE="$TREE"
  source "$ROOT/lib/functions.d/supervisor-functions.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "the kit is written at start, with one info line" {
  run supervisor_publish_bootstrap_kit
  [ "$status" -eq 0 ]
  [ -f "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" ]
  [ -f "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256" ]
  [ "$(wc -l < "$TEST_DIR/log")" -eq 1 ]
  grep -q "^info supervisor_publish_bootstrap_kit: KIT [0-9a-f]\{64\} packages/bootstrap-kit/hps-bootstrap-kit.tar.gz files=" "$TEST_DIR/log"
}

@test "a second start leaves the served files alone" {
  supervisor_publish_bootstrap_kit
  local i1 i2
  i1=$(stat -c '%i %Y' "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256")
  : > "$TEST_DIR/log"
  supervisor_publish_bootstrap_kit
  i2=$(stat -c '%i %Y' "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256")
  [ "$i1" = "$i2" ]
  grep -q "unchanged" "$TEST_DIR/log"
  [ ! -e "$RES/packages/bootstrap-kit/.kit.tmp-"* ]
}

@test "changed code gives a new kit" {
  supervisor_publish_bootstrap_kit
  local a b
  a=$(cut -d' ' -f1 "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256")
  printf '#!/bin/bash\necho new\n' > "$TREE/bootstrap/scripts/agent-setup"
  supervisor_publish_bootstrap_kit
  b=$(cut -d' ' -f1 "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256")
  [ "$a" != "$b" ]
}

@test "a kit that cannot be written is a warning, never a failed start" {
  rm -f "$TREE/bin/hps-state"
  run supervisor_publish_bootstrap_kit
  [ "$status" -eq 0 ]
  grep -q "^warn supervisor_publish_bootstrap_kit: the bootstrap kit was not written" "$TEST_DIR/log"
  [ ! -e "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" ]
}

@test "no tool in the tree, or no resources directory: a warning and the start goes on" {
  rm -f "$TREE/bin/hps-bootstrap-kit"
  run supervisor_publish_bootstrap_kit
  [ "$status" -eq 0 ]
  grep -q "^warn " "$TEST_DIR/log"
}

@test "supervisor_prepare_services calls it, before the OpenSVC step" {
  local body
  body=$(declare -f supervisor_prepare_services)
  [[ "$body" == *supervisor_publish_bootstrap_kit* ]]
  [[ "${body%%osvc_prepare_cluster*}" == *supervisor_publish_bootstrap_kit* ]]
}
