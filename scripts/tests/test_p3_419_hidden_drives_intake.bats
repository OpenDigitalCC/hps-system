#!/usr/bin/env bats
#
# Drives a controller holds and does not present to the OS: the audit path. host_audit_intake runs
# hps-audit-hidden on the body it received, stores the list inside the audit and logs one event line
# when the count is not zero. A failing or absent tool never refuses the audit.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-419.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/host-functions.sh"
  p1_50_stubs
  MAC=52:54:00:aa:bb:01
  p1_50_host "$MAC" STATE HELD
  export REQUEST_METHOD=POST
  unset CONTENT_LENGTH
  export HPS_BMC_BIN="$TEST_DIR/no-such-bmc"
  export HPS_AUDIT_LABELS_BIN="$TEST_DIR/no-such-labels"
  export HPS_AUDIT_HIDDEN_BIN="$ROOT/bin/hps-audit-hidden"
  TWO="$TEST_DIR/two.json"
  jq -n '{schema: "hps-audit/1",
    dmesg: ["[    4.043434] hpsa 0000:03:00.0: scsi 0:0:1:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0",
            "[    4.043447] hpsa 0000:03:00.0: scsi 0:0:3:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0"]}' > "$TWO"
  NONE="$TEST_DIR/none.json"
  printf '{"schema":"hps-audit/1","dmesg":["[1.0] nothing"]}\n' > "$NONE"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "the list is stored in the audit and an event line names the count" {
  run host_audit_intake "$MAC" < "$TWO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok" ]]
  [ "$(jq -r .hidden_drives.count "$TEST_DIR/hosts/525400aabb01/audit")" = "2" ]
  [ "$(jq -r '.hidden_drives.drives[0].model' "$TEST_DIR/hosts/525400aabb01/audit")" = "EG0300FCVBF" ]
  grep -q "\[$MAC\] node_audit: 2 drive(s) behind the controller are not presented to the OS" "$TEST_DIR/hps.log"
}

@test "no hidden drive: the list is stored with count 0 and there is no event line" {
  run host_audit_intake "$MAC" < "$NONE"
  [ "$status" -eq 0 ]
  [ "$(jq -r .hidden_drives.count "$TEST_DIR/hosts/525400aabb01/audit")" = "0" ]
  run grep -c "behind the controller" "$TEST_DIR/hps.log"
  [ "$output" = "0" ]
}

@test "a failing tool is logged and the audit is stored as received" {
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/fail"
  chmod +x "$TEST_DIR/fail"
  HPS_AUDIT_HIDDEN_BIN="$TEST_DIR/fail" run host_audit_intake "$MAC" < "$TWO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok" ]]
  [ "$(jq -r .schema "$TEST_DIR/hosts/525400aabb01/audit")" = "hps-audit/1" ]
  [ "$(jq -r '.hidden_drives // "absent"' "$TEST_DIR/hosts/525400aabb01/audit")" = "absent" ]
  grep -q "\[$MAC\] the hidden-drive list of the audit could not be built" "$TEST_DIR/hps.log"
}

@test "a tool that is absent: the audit is stored as before" {
  HPS_AUDIT_HIDDEN_BIN="$TEST_DIR/none" run host_audit_intake "$MAC" < "$TWO"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hidden_drives // "absent"' "$TEST_DIR/hosts/525400aabb01/audit")" = "absent" ]
}
