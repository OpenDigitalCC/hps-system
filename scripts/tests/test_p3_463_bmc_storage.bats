#!/usr/bin/env bats
#
# hps-bmc storage <host> [--json]: the array controllers, logical drives and physical drives of an hpe-ilo BMC, read over
# Redfish from /redfish/v1/Systems/1/SmartStorage/ArrayControllers/ (docs/BMC.md "Storage"). The fake BMC is the curl shim of
# p3_97_helpers.bash serving scripts/tests/data/bmc-storage (documents in the shape of the HPE iLO 4 tree; invented values;
# the documents carry serial numbers, a WWID, a SMART figure, temperatures, drive firmware and encryption fields on purpose).
# Proves: the document for an HBA controller with all drives unassigned, for one RAID1 logical drive of two members with two
# unassigned drives, and for a failed drive; a BMC with no SmartStorage tree (404, exit 0); a refused credential (exit 3, no
# retry); an unreadable sub-tree said with its HTTP status; GET only; none of the keys that are deliberately not read; that
# another driver says it is not supported; that the credential is in no argv and no output.

bats_require_minimum_version 1.5.0

setup() {
  load p3_97_helpers
  p97_setup
  HPSBMC="$ROOT/bin/hps-bmc"
  DATA="$ROOT/scripts/tests/data/bmc-storage"
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  export HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db"
  export HPS_BMC_RETRY_DELAY=0
  export HPS_BMC_ENV_PASS="SHIM_LOG CALLS_LOG FIX_DIR TEST_DIR P97_USER P97_PASS FAKE_CURL_RC"
  export HPS_BMC_NO_SYSLOG=1
  export PERL5LIB="$ROOT/lib/perl"
  mkdir -p "$HPS_CONFIG_BASE/clusters/lab/cluster.db" "$HPS_CONFIG_BASE/clusters/lab/hosts" "$HPS_SYSTEM_REGISTRY"
  perl -MHPS::Registry -e 'HPS::Registry->new->system_set("ACTIVE_CLUSTER", "lab")'
  MAC=52:54:00:97:aa:01
  S=/redfish/v1/Systems/1/SmartStorage/ArrayControllers
  export S DATA
}

teardown() {
  p97_teardown
}

host() {
  local driver="${1:-hpe-ilo}"
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "STATE", "INSTALLED"); $r->host_set($ARGV[0], "HOSTNAME", "tch-003.lab")' "$MAC"
  run "$HPSBMC" set "$MAC" --driver "$driver" --addr bmc.example.invalid
  [ "$status" -eq 0 ]
  run bash -c 'printf "%s\n%s\n" "$P97_USER" "$P97_PASS" | "$0" credential "$1"' "$HPSBMC" "$MAC"
  [ "$status" -eq 0 ]
}

fx() { p97_fix GET "$1" "$(cat "$DATA/$2")"; }

# the lab's likely case: a RAID controller, one RAID1 logical drive of two members, two unassigned drives
raid1_two_unassigned() {
  fx "$S/" ctrl-collection.json
  fx "$S/0/" ctrl-raid.json
  fx "$S/0/LogicalDrives/" ld-collection.json
  fx "$S/0/LogicalDrives/1/" ld-1.json
  fx "$S/0/LogicalDrives/1/DataDrives/" data-collection.json
  fx "$S/0/DiskDrives/" disk-collection-4.json
  local i
  for i in 0 1 2 3; do fx "$S/0/DiskDrives/$i/" "disk-$i.json"; done
}

hba_all_unassigned() {
  fx "$S/" ctrl-collection.json
  fx "$S/0/" ctrl-hba.json
  fx "$S/0/LogicalDrives/" ld-empty.json
  fx "$S/0/DiskDrives/" disk-collection-4.json
  local i
  for i in 0 1 2 3; do
    jq '.DiskDriveUse = "Raw"' "$DATA/disk-$i.json" > "$TEST_DIR/raw-$i.json"
    p97_fix GET "$S/0/DiskDrives/$i/" "$(cat "$TEST_DIR/raw-$i.json")"
  done
}

@test "an HBA controller with every drive unassigned" {
  hba_all_unassigned
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.controllers | length' <<< "$output")" = 1 ]
  [ "$(jq -r '.controllers[0].mode' <<< "$output")" = HBA ]
  [ "$(jq -c '.controllers[0].logical_drives' <<< "$output")" = '[]' ]
  [ "$(jq -r '[.controllers[0].physical_drives[].role] | unique | join(",")' <<< "$output")" = unassigned ]
  [ "$(jq -r '.controllers[0].physical_drives | length' <<< "$output")" = 4 ]
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  [[ "$output" == *"mode HBA"* ]]
  [[ "$output" == *"logical drives: none"* ]]
}

@test "one RAID1 logical drive of two members and two unassigned drives: the JSON" {
  raid1_two_unassigned
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  expect='{"smartstorage":"present","http":null,"unreadable":[],"controllers":[{"id":"0","model":"Smart Array P440ar Controller","firmware":"4.02","mode":"RAID","backup_power":"Present","location":"Embedded","health":"OK","cache_mib":2048,
    "logical_drives":[{"number":"1","raid":"1","size_mib":286102,"status":"OK","members":["1I:1:1","1I:1:2"]}],
    "physical_drives":[
      {"location":"1I:1:1","interface":"SAS","model":"EXAMPLE-MODEL-300","size_mib":286102,"health":"OK","state":"Enabled","use":"Data","member_of":["1"],"role":"member"},
      {"location":"1I:1:2","interface":"SAS","model":"EXAMPLE-MODEL-300","size_mib":286102,"health":"OK","state":"Enabled","use":"Data","member_of":["1"],"role":"member"},
      {"location":"1I:1:3","interface":"SAS","model":"EXAMPLE-MODEL-300","size_mib":286102,"health":"OK","state":"Enabled","use":"Raw","member_of":[],"role":"unassigned"},
      {"location":"1I:1:4","interface":"SAS","model":"EXAMPLE-MODEL-300","size_mib":286102,"health":"OK","state":"Enabled","use":"Raw","member_of":[],"role":"unassigned"}],
    "unreadable":[]}]}'
  [ "$(jq -cS . <<< "$output")" = "$(jq -cS . <<< "$expect")" ]
}

@test "one RAID1 logical drive of two members and two unassigned drives: the text" {
  raid1_two_unassigned
  host
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" > "$TEST_DIR/text"
  cat > "$TEST_DIR/want" <<'TXT'
controller 0  Smart Array P440ar Controller  firmware 4.02  mode RAID  health OK
  location Embedded  cache 2048 MiB  backup power Present
  logical drives:
    #   RAID  size        status    members
    1   1     279.4 GiB   OK        1I:1:1, 1I:1:2
  physical drives:
    location   interface model                  size        health    role
    1I:1:1     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        member of LD 1
    1I:1:2     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        member of LD 1
    1I:1:3     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        unassigned
    1I:1:4     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        unassigned
TXT
  diff "$TEST_DIR/text" "$TEST_DIR/want"
}

@test "a failed drive is said as failed, with the logical drive it belongs to, and its health as the BMC words it" {
  raid1_two_unassigned
  jq '.Status = {"Health":"Critical","State":"Disabled"} | .DiskDriveStatusReasons = ["PhysicalDriveFailed"]' "$DATA/disk-1.json" > "$TEST_DIR/failed.json"
  p97_fix GET "$S/0/DiskDrives/1/" "$(cat "$TEST_DIR/failed.json")"
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.controllers[0].physical_drives[1] | [.role, .health, .state, (.member_of | join(","))] | join(" ")' <<< "$output")" = "failed Critical Disabled 1" ]
  [ "$(jq -r '.controllers[0].physical_drives[0].role' <<< "$output")" = member ]
  run --separate-stderr "$HPSBMC" storage tch-003
  [[ "$output" == *"failed (member of LD 1)"* ]]
}

@test "a spare is said as a spare" {
  raid1_two_unassigned
  jq '.DiskDriveUse = "Spare"' "$DATA/disk-3.json" > "$TEST_DIR/spare.json"
  p97_fix GET "$S/0/DiskDrives/3/" "$(cat "$TEST_DIR/spare.json")"
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$(jq -r '.controllers[0].physical_drives[3].role' <<< "$output")" = spare ]
}

@test "a mode that is neither RAID, HBA nor mixed is the BMC's own word; an absent field is a dash" {
  raid1_two_unassigned
  jq '.CurrentOperatingMode = "Other-Mode" | del(.CacheMemorySizeMiB, .BackupPowerSourceStatus, .Model)' "$DATA/ctrl-raid.json" > "$TEST_DIR/c.json"
  p97_fix GET "$S/0/" "$(cat "$TEST_DIR/c.json")"
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$(jq -r '.controllers[0].mode' <<< "$output")" = Other-Mode ]
  [ "$(jq -r '.controllers[0].cache_mib, .controllers[0].model' <<< "$output" | paste -sd, -)" = "null,null" ]
  run --separate-stderr "$HPSBMC" storage tch-003
  [[ "$output" == *"controller 0  -  firmware 4.02  mode Other-Mode"* ]]
  [[ "$output" == *"cache -  backup power -"* ]]
}

@test "a BMC with no SmartStorage tree: said, exit 0" {
  host
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  [[ "$output" == *"no SmartStorage tree on this BMC (HTTP 404)"* ]]
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.smartstorage, .http, (.controllers | length)]' <<< "$output")" = '["absent",404,0]' ]
}

@test "a refused credential: exit 3, one request, no retry" {
  raid1_two_unassigned
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "STATE", "INSTALLED")' "$MAC"
  run "$HPSBMC" set "$MAC" --driver hpe-ilo --addr bmc.example.invalid
  run bash -c 'printf "admin-test\nnot-the-password\n" | "$0" credential "$1"' "$HPSBMC" "$MAC"
  [ "$status" -eq 0 ]
  run --separate-stderr "$HPSBMC" storage "$MAC"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"HTTP 401"* ]]
  run grep -c '^curl ' "$SHIM_LOG"
  [ "$output" -eq 1 ]
}

@test "an unreachable BMC: exit 4 as the other reads" {
  raid1_two_unassigned
  host
  FAKE_CURL_RC=7 run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 4 ]
}

@test "a sub-tree that cannot be read is said with its HTTP status and the rest is still printed, exit 0" {
  raid1_two_unassigned
  p97_fix GET "$S/0/LogicalDrives/" '{"error":"boom"}' 500
  p97_fix GET "$S/0/DiskDrives/2/" '{"error":"boom"}' 503
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.controllers[0].unreadable[] | [.path, .http]]' <<< "$output")" = '[["'"$S"'/0/DiskDrives/2/","503"],["'"$S"'/0/LogicalDrives/","500"]]' ]
  [ "$(jq -r '.controllers[0].physical_drives | length' <<< "$output")" = 3 ]
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  [[ "$output" == *"unreadable: $S/0/LogicalDrives/ (HTTP 500)"* ]]
  [[ "$output" == *"logical drives: none"* ]]
}

@test "a controller document that cannot be read is said, with the status, and the action exits 0" {
  fx "$S/" ctrl-collection.json
  p97_fix GET "$S/0/" '{}' 500
  host
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  [[ "$output" == *"unreadable: $S/0/ (HTTP 500)"* ]]
}

@test "GET only: every request the action makes is a GET, and there is at least one" {
  raid1_two_unassigned
  host
  : > "$CALLS_LOG"
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CALLS_LOG")" -ge 10 ]
  run ! grep -vE '^GET ' "$CALLS_LOG"
  grep -q -E '^GET /redfish/v1/Systems/1/SmartStorage/ArrayControllers/ $' "$CALLS_LOG"
  run ! grep -E ' -X (POST|PATCH|PUT|DELETE)| -d ' "$SHIM_LOG"
}

@test "none of the keys that are deliberately not read reaches the output, though the BMC's answer holds them" {
  raid1_two_unassigned
  host
  # the documents hold them (so the test is not vacuous)
  grep -q 'SN-EXAMPLE' "$DATA"/*.json
  grep -q 'WWID-EXAMPLE' "$DATA"/*.json
  grep -q 'FW-EXAMPLE' "$DATA"/*.json
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  json="$output"
  run ! grep -qiE 'SN-EXAMPLE|WWID|FW-EXAMPLE|EXAMPLE-LABEL|serial|wwid|smartattr|smart_|"smart"|temperature|wear|endurance|firmware_drive|encrypt|erase' <<< "$json"
  # the keys that are there are the whitelist and nothing else
  [ "$(jq -r '[.controllers[0] | keys[]] | join(",")' <<< "$json")" = "backup_power,cache_mib,firmware,health,id,location,logical_drives,mode,model,physical_drives,unreadable" ]
  [ "$(jq -r '[.controllers[0].physical_drives[0] | keys[]] | join(",")' <<< "$json")" = "health,interface,location,member_of,model,role,size_mib,state,use" ]
  [ "$(jq -r '[.controllers[0].logical_drives[0] | keys[]] | join(",")' <<< "$json")" = "members,number,raid,size_mib,status" ]
  run --separate-stderr "$HPSBMC" storage tch-003
  run ! grep -qiE 'SN-EXAMPLE|WWID|FW-EXAMPLE|EXAMPLE-LABEL' <<< "$output"
}

@test "the Perl side keeps only its own keys even when a driver prints more" {
  run perl -I"$ROOT/lib/perl" -MHPS::BMC -MJSON::PP -e '
    my $d = { controllers => [ { id => 0, serial => "SN-LEAK", logical_drives => [ { number => 1, wwid => "WWID-LEAK", members => ["a"] } ],
      physical_drives => [ { location => "a", serial_number => "SN-LEAK", smart => { x => 1 }, temperature => 30, firmware => "FW-LEAK", role => "member", member_of => [1] } ] } ] };
    print JSON::PP->new->canonical->encode(HPS::BMC::normalise_storage($d))'
  [ "$status" -eq 0 ]
  run ! grep -qE 'LEAK|serial|wwid|"smart"|temperature|firmware":"FW' <<< "$output"
}

@test "another driver says that storage is not supported by it, exit 5" {
  local d
  for d in redfish-generic dell-idrac ipmi manual external; do
    p97_run_driver "$d" storage
    [ "$status" -eq 5 ] || { echo "$d: $status"; false; }
    [[ "$output" == *"not supported"* ]] || { echo "$d: $output"; false; }
  done
}

@test "through hps-bmc a host with another driver is told so, exit 5" {
  host redfish-generic
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 5 ]
  [[ "$stderr" == *"not supported by this driver"* ]]
}

@test "the credential is in no argv and no output" {
  raid1_two_unassigned
  host
  run --separate-stderr "$HPSBMC" storage tch-003 --json
  [ "$status" -eq 0 ]
  p97_no_credential_in "$SHIM_LOG"
  p97_no_credential_in "$CALLS_LOG"
  [[ "$output" != *"$P97_PASS"* ]]
  [[ "$stderr" != *"$P97_PASS"* ]]
}

@test "the action is in the operator API's reads and leaves its audit line" {
  grep -q 'status | sensors | storage | list' "$ROOT/ips-admin/ips-admin-exec"
  raid1_two_unassigned
  unset HPS_BMC_NO_SYSLOG
  cat > "$TEST_DIR/bin/logger" <<'SHIM'
#!/usr/bin/env bash
echo "logger $*" >> "$SHIM_LOG"
SHIM
  chmod +x "$TEST_DIR/bin/logger"
  host
  run --separate-stderr "$HPSBMC" storage tch-003
  [ "$status" -eq 0 ]
  grep -q '^logger .*hps-bmc: action=storage host=52540097aa01 driver=hpe-ilo exit=0' "$SHIM_LOG"
}

@test "usage: storage needs one host" {
  run --separate-stderr "$HPSBMC" storage
  [ "$status" -eq 2 ]
}

@test "the driver's own document keeps none of the keys that are not read either" {
  raid1_two_unassigned
  p97_run_driver hpe-ilo storage
  [ "$status" -eq 0 ]
  doc="$output"
  run ! grep -qiE 'SN-EXAMPLE|WWID|FW-EXAMPLE|EXAMPLE-LABEL|serial|wwid|smartattr|smart_|temperature|wear|endurance|encrypt|erase' <<< "$doc"
  [ "$(jq -r '[.controllers[0].physical_drives[0] | keys[]] | join(",")' <<< "$doc")" = "health,interface,location,member_of,model,role,size_mib,state,use" ]
  [ "$(jq -r '[.controllers[0].logical_drives[0] | keys[]] | join(",")' <<< "$doc")" = "members,number,raid,size_mib,status" ]
}
