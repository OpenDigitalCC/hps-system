#!/usr/bin/env bats
#
# The BMC sensors action (docs/BMC.md "Sensors"): fans, temperatures and power read
# from the Thermal and Power resources over Redfish (hpe-ilo, redfish-generic) or
# from `ipmitool sdr` (ipmi); external and manual exit 5. curl and ipmitool are the
# PATH shims of p3_97_helpers.bash serving the fixtures of
# scripts/tests/data/bmc-sensors (documents in the shape of an iLO 4 and of a
# generic BMC; invented values, no real serial number or address). Proves the
# document, that only GET is sent, that nothing but the sensors is kept (no
# serial number, no model), the exit codes, and that the credential is in no argv
# and no output.

bats_require_minimum_version 1.5.0

setup() {
  load p3_97_helpers
  p97_setup
  DATA="$ROOT/scripts/tests/data/bmc-sensors"
  export DATA
}

teardown() {
  p97_teardown
}

ilo_sensors() {
  p97_fix GET /redfish/v1/Chassis/1/Thermal/ "$(cat "$DATA/ilo4-thermal.json")"
  p97_fix GET /redfish/v1/Chassis/1/Power/ "$(cat "$DATA/ilo4-power.json")"
}

generic_sensors() {
  p97_fix GET /redfish/v1/Chassis "$(cat "$DATA/generic-chassis-collection.json")"
  p97_fix GET /redfish/v1/Chassis/Self "$(cat "$DATA/generic-chassis.json")"
  p97_fix GET /redfish/v1/Chassis/Self/ThermalSubsystem/LegacyThermal "$(cat "$DATA/generic-thermal.json")"
  p97_fix GET /redfish/v1/Chassis/Self/Power "$(cat "$DATA/generic-power.json")"
}

canon() { jq -cS . <<< "$1"; }

# --- hpe-ilo ------------------------------------------------------------------

@test "hpe-ilo sensors prints the sensors document of an iLO 4" {
  ilo_sensors
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  expect='{"fans":[{"name":"Fan 1","health":"ok","percent":23},{"name":"Fan 2","health":"ok","percent":31},{"name":"Fan 3","health":"ok","percent":27}],
   "temperatures":[{"name":"01-Inlet Ambient","celsius":22,"health":"ok","upper_critical":42,"upper_fatal":47},
                   {"name":"02-CPU 1","celsius":40,"health":"ok","upper_critical":70,"upper_fatal":0},
                   {"name":"03-CPU 2","celsius":38,"health":"ok","upper_critical":70,"upper_fatal":0}],
   "power":{"consumed_watts":168,"supplies":[{"name":"HpeServerPowerSupply","health":"ok","watts":84},{"name":"HpeServerPowerSupply","health":"ok","watts":84}]}}'
  [ "$(canon "$output")" = "$(canon "$expect")" ]
}

@test "hpe-ilo sensors is read-only: GET of the chassis Thermal and Power, trailing slash, nothing else" {
  ilo_sensors
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CALLS_LOG")" -eq 2 ]
  grep -qE '^GET /redfish/v1/Chassis/1/Thermal/ $' "$CALLS_LOG"
  grep -qE '^GET /redfish/v1/Chassis/1/Power/ $' "$CALLS_LOG"
  run ! grep -E '^(POST|PATCH|PUT|DELETE)' "$CALLS_LOG"
}

@test "hpe-ilo sensors keeps no serial number, model or part number" {
  ilo_sensors
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  run ! grep -qE 'SN-EXAMPLE|EXAMPLE-PSU|EXAMPLE-SPARE' <<< "$output"
}

@test "hpe-ilo sensors: a health the BMC gives is kept, one it does not give is unknown" {
  jq '.Fans[0].Status.Health = "Critical" | .Temperatures[1].Status = {"State":"Enabled"}' "$DATA/ilo4-thermal.json" > "$TEST_DIR/t.json"
  p97_fix GET /redfish/v1/Chassis/1/Thermal/ "$(cat "$TEST_DIR/t.json")"
  p97_fix GET /redfish/v1/Chassis/1/Power/ "$(cat "$DATA/ilo4-power.json")"
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  [ "$(jq -r '.fans[0].health' <<< "$output")" = critical ]
  [ "$(jq -r '.temperatures[1].health' <<< "$output")" = unknown ]
}

@test "hpe-ilo sensors with no Thermal resource still gives the power" {
  p97_fix GET /redfish/v1/Chassis/1/Power/ "$(cat "$DATA/ilo4-power.json")"
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  [ "$(jq -c '.fans' <<< "$output")" = '[]' ]
  [ "$(jq -r '.power.consumed_watts' <<< "$output")" = 168 ]
}

@test "hpe-ilo sensors exits 5 when the BMC has neither resource" {
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 5 ]
}

@test "hpe-ilo sensors exits 3 for a refused credential, 4 unreachable, 1 on a server error" {
  ilo_sensors
  run env BMC_ADDR=bmc.example.invalid bash -c 'printf "admin-test\nwrong\n" | "$0" sensors' "$DRIVERS/hpe-ilo"
  [ "$status" -eq 3 ]
  p97_run_driver hpe-ilo sensors FAKE_CURL_RC=7
  [ "$status" -eq 4 ]
  p97_fix GET /redfish/v1/Chassis/1/Thermal/ '{}' 500
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 1 ]
}

@test "hpe-ilo sensors: the credential reaches curl on stdin only, never argv, never output" {
  ilo_sensors
  p97_run_driver hpe-ilo sensors
  [ "$status" -eq 0 ]
  p97_no_credential_in "$SHIM_LOG"
  run ! grep -qF -- "$P97_PASS" <<< "$output"
  grep -q 'curl' "$SHIM_LOG"
}

# --- redfish-generic ----------------------------------------------------------

@test "redfish-generic sensors discovers the chassis and follows its Thermal and Power links" {
  generic_sensors
  p97_run_driver redfish-generic sensors
  [ "$status" -eq 0 ]
  expect='{"fans":[{"name":"System Fan 1","health":"ok","rpm":5400},{"name":"System Fan 2","health":"ok","rpm":5280},{"name":"Rear Fan","health":"ok","percent":41}],
   "temperatures":[{"name":"Inlet Temp","celsius":24,"health":"ok","upper_warning":38,"upper_critical":42,"upper_fatal":47},
                   {"name":"CPU1 Temp","celsius":51.5,"health":"ok","upper_warning":85,"upper_critical":95}],
   "power":{"consumed_watts":212,"supplies":[{"name":"Power Supply 1","health":"ok","watts":106},{"name":"Power Supply 2","health":"ok","watts":106}]}}'
  [ "$(canon "$output")" = "$(canon "$expect")" ]
  grep -qE '^GET /redfish/v1/Chassis ' "$CALLS_LOG"
  grep -qE '^GET /redfish/v1/Chassis/Self/ThermalSubsystem/LegacyThermal ' "$CALLS_LOG"
  run ! grep -E '^(POST|PATCH|PUT|DELETE)' "$CALLS_LOG"
  run ! grep -q 'SN-EXAMPLE' <<< "$output"
}

@test "redfish-generic sensors falls back to <chassis>/Thermal and /Power when the chassis has no links" {
  generic_sensors
  p97_fix GET /redfish/v1/Chassis/Self '{"Id":"Self"}'
  p97_fix GET /redfish/v1/Chassis/Self/Thermal "$(cat "$DATA/generic-thermal.json")"
  p97_run_driver redfish-generic sensors
  [ "$status" -eq 0 ]
  [ "$(jq -r '.fans | length' <<< "$output")" -eq 3 ]
  [ "$(jq -r '.power.consumed_watts' <<< "$output")" -eq 212 ]
}

@test "redfish-generic sensors exits 5 with no chassis" {
  p97_fix GET /redfish/v1/Chassis '{"Members":[]}'
  p97_run_driver redfish-generic sensors
  [ "$status" -eq 5 ]
}

@test "redfish-generic sensors exits 4 when the BMC is unreachable" {
  generic_sensors
  p97_run_driver redfish-generic sensors FAKE_CURL_RC=28
  [ "$status" -eq 4 ]
}

@test "redfish-generic sensors reads the power of every chassis that has it (the first reading counts)" {
  generic_sensors
  p97_fix GET /redfish/v1/Chassis '{"Members":[{"@odata.id":"/redfish/v1/Chassis/Self"},{"@odata.id":"/redfish/v1/Chassis/Two"}]}'
  p97_fix GET /redfish/v1/Chassis/Two '{"Id":"Two"}'
  p97_fix GET /redfish/v1/Chassis/Two/Power '{"PowerControl":[{"PowerConsumedWatts":999}],"PowerSupplies":[{"Name":"Extra","Status":{"Health":"Warning"}}]}'
  p97_run_driver redfish-generic sensors
  [ "$status" -eq 0 ]
  [ "$(jq -r '.power.consumed_watts' <<< "$output")" -eq 212 ]
  [ "$(jq -r '.power.supplies | length' <<< "$output")" -eq 3 ]
  [ "$(jq -r '.power.supplies[2].health' <<< "$output")" = warning ]
}

# --- ipmi ---------------------------------------------------------------------

@test "ipmi sensors reads ipmitool sdr: fans, temperatures, the consumed watts and the supplies" {
  p97_run_driver ipmi sensors
  [ "$status" -eq 0 ]
  expect='{"fans":[{"name":"Fan 1","health":"ok","rpm":5400},{"name":"Fan 2","health":"ok","rpm":5280},{"name":"Fan 3","health":"critical","percent":31}],
   "temperatures":[{"name":"Inlet Temp","celsius":21,"health":"ok"},{"name":"CPU1 Temp","celsius":47,"health":"warning"}],
   "power":{"consumed_watts":196,"supplies":[{"name":"PS1 Status","health":"ok"},{"name":"PS2 Status","health":"critical"}]}}'
  [ "$(canon "$output")" = "$(canon "$expect")" ]
  grep -q 'ipmitool .* sdr ' "$SHIM_LOG"
}

@test "ipmi sensors: the password is in no argv and no output" {
  p97_run_driver ipmi sensors
  [ "$status" -eq 0 ]
  p97_no_credential_in "$SHIM_LOG"
  run ! grep -qF -- "$P97_PASS" <<< "$output"
}

@test "ipmi sensors exits 4 when the BMC is unreachable" {
  p97_run_driver ipmi sensors FAKE_IPMI_ERR="Error: Unable to establish IPMI v2 / RMCP+ session"
  [ "$status" -eq 4 ]
}

# --- the devices that have no sensors -----------------------------------------

@test "external and manual exit 5 for sensors" {
  p97_run_driver external sensors BMC_OPT_cmd='pdu-ctl --host {addr} --outlet {outlet} {action}' BMC_OPT_outlet=1
  [ "$status" -eq 5 ]
  p97_run_driver manual sensors
  [ "$status" -eq 5 ]
}
