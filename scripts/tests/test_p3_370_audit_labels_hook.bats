#!/usr/bin/env bats
#
# Labels on hosts (docs/TENANTS.md, "Labels"): the audit path. host_audit_intake runs hps-audit-labels for the
# host after it stores an audit, as it runs hps-bmc select, and a failure of the labels never refuses the audit.
# The tool is a shim here (the derivation is tested in t/370-labels.t); a tool that is absent is skipped.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-370.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/host-functions.sh"
  p1_50_stubs
  MAC=52:54:00:aa:bb:01
  p1_50_host "$MAC" STATE HELD
  export REQUEST_METHOD=POST
  unset CONTENT_LENGTH
  GOOD="$TEST_DIR/good.json"
  printf '{"schema":"hps-audit/1","collected_at":"2026-11-09T10:00:00Z","pci":"04:00.0 \\"VGA compatible controller\\" \\"NVIDIA Corporation\\" \\"x\\""}\n' > "$GOOD"
  SHIM="$TEST_DIR/hps-audit-labels"
  export HPS_AUDIT_LABELS_BIN="$SHIM"
  export HPS_BMC_BIN="$TEST_DIR/no-such-bmc"
}

teardown() {
  rm -rf "$TEST_DIR"
}

shim() {
  # shellcheck disable=SC2016  # $* is for the shim to expand
  printf '#!/bin/bash\necho "$*" >> "%s/labels.calls"\nexit %s\n' "$TEST_DIR" "$1" > "$SHIM"
  chmod +x "$SHIM"
}

@test "an audit that is stored runs hps-audit-labels for the host, after the audit is there" {
  # shellcheck disable=SC2016  # $* is for the shim to expand
  printf '#!/bin/bash\n[ -f "%s/hosts/525400aabb01/audit" ] || exit 9\necho "$*" >> "%s/labels.calls"\n' "$TEST_DIR" "$TEST_DIR" > "$SHIM"
  chmod +x "$SHIM"
  run host_audit_intake "$MAC" < "$GOOD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok" ]]
  [ "$(cat "$TEST_DIR/labels.calls")" = "$MAC" ]
  run grep -q "labels of the audit could not be derived" "$TEST_DIR/hps.log"
  [ "$status" -ne 0 ]
}

@test "a failing hps-audit-labels is logged and does not refuse the audit" {
  shim 1
  run host_audit_intake "$MAC" < "$GOOD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok" ]]
  [ "$(jq -r .schema "$TEST_DIR/hosts/525400aabb01/audit")" = "hps-audit/1" ]
  grep -q "\[$MAC\] the labels of the audit could not be derived" "$TEST_DIR/hps.log"
}

@test "without the tool the audit is stored as before" {
  run host_audit_intake "$MAC" < "$GOOD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok" ]]
  [ ! -e "$TEST_DIR/labels.calls" ]
}

@test "a refused audit derives nothing" {
  shim 0
  REQUEST_METHOD=GET run host_audit_intake "$MAC" < "$GOOD"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_DIR/labels.calls" ]
  p1_50_host "$MAC" STATE NETWORK_BOOT
  run host_audit_intake "$MAC" < "$GOOD"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_DIR/labels.calls" ]
}

@test "the tool is no ips-admin script: the operator API cannot write the audit labels" {
  [ -x "$ROOT/bin/hps-audit-labels" ]
  [ ! -e "$ROOT/ips-admin/hps-audit-labels" ]
  run grep -c "hps-audit-labels" "$ROOT/lib/functions.d/ips-admin-functions.sh" "$ROOT/ips-admin/ips-admin-exec"
  [[ "$output" == *"ips-admin-functions.sh:0"* ]]
  [[ "$output" == *"ips-admin-exec:0"* ]]
}
