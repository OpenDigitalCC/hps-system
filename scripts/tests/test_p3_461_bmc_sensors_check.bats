#!/usr/bin/env bats
#
# The BMC sensors end to end against a real (temporary) registry and keysafe, with
# curl as the PATH shim of p3_97_helpers.bash serving the iLO 4 fixtures of
# scripts/tests/data/bmc-sensors: `hps-bmc sensors` (text and --json), the nagios
# style check bin/check_bmc (state, exit code, perfdata, UNKNOWN when the BMC does
# not answer) and hps-monitor logging it as check=bmc beside the node's checks
# (docs/MONITORING.md "The BMC check"). The credential is in no argv, no output and
# no log line.

bats_require_minimum_version 1.5.0

setup() {
  load p3_97_helpers
  p97_setup
  DATA="$ROOT/scripts/tests/data/bmc-sensors"
  HPSBMC="$ROOT/bin/hps-bmc"
  CHECK="$ROOT/bin/check_bmc"
  MONITOR="$ROOT/bin/hps-monitor"
  export HPS_CONFIG_BASE="$TEST_DIR/cfg"
  export HPS_SYSTEM_REGISTRY="$TEST_DIR/cfg/system.db"
  export HPS_BMC_RETRY_DELAY=0
  export HPS_BMC_ENV_PASS="SHIM_LOG CALLS_LOG FIX_DIR TEST_DIR P97_USER P97_PASS FAKE_CURL_RC FAKE_PDU_STATE FAKE_PDU_RC FAKE_IPMI_POWER FAKE_IPMI_ERR"
  unset HPS_BMC_NO_SYSLOG
  export PERL5LIB="$ROOT/lib/perl"
  mkdir -p "$HPS_CONFIG_BASE/clusters/lab/cluster.db" "$HPS_CONFIG_BASE/clusters/lab/hosts" "$HPS_SYSTEM_REGISTRY"
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->system_set("ACTIVE_CLUSTER", "lab"); $r->cluster_set("lab", "network_dns_domain", "lab.hps")'
  MAC=52:54:00:46:1a:01
  cat > "$TEST_DIR/bin/logger" <<'SHIM'
#!/usr/bin/env bash
echo "logger $*" >> "$SHIM_LOG"
SHIM
  chmod +x "$TEST_DIR/bin/logger"
  # the monitor's stubs: logger (prio and line), the node runner, the agent list
  export HPS_MONITOR_LOGGER="$TEST_DIR/mon-logger.sh"
  printf '#!/bin/sh\necho "$1 $2" >> "%s/mon.log"\n' "$TEST_DIR" > "$HPS_MONITOR_LOGGER"
  chmod +x "$HPS_MONITOR_LOGGER"
  export HPS_MONITOR_RUN="$TEST_DIR/run.sh"
  cat > "$HPS_MONITOR_RUN" <<'SH'
#!/bin/sh
if [ -f "$TEST_DIR/node-down" ]; then echo "hps-run: no registered agent" >&2; exit 4; fi
printf '%s\n' '{"ok":true,"results":[{"exit":0,"stdout":"{\"checks\":[{\"name\":\"load\",\"state\":\"OK\",\"summary\":\"LOAD OK - fine\",\"perfdata\":[]}]}","stderr":""}]}'
SH
  chmod +x "$HPS_MONITOR_RUN"
  export HPS_MONITOR_AGENTS="$TEST_DIR/agents.sh"
  printf '#!/bin/sh\nprintf "%%s\\n" ips.lab.hps base-001.lab.hps\n' > "$HPS_MONITOR_AGENTS"
  chmod +x "$HPS_MONITOR_AGENTS"
  export HPS_RESOURCES="$TEST_DIR" HPS_LOG="$TEST_DIR"
  export TEST_DIR
}

teardown() {
  p97_teardown
}

ilo_sensors() {
  p97_fix GET /redfish/v1/Chassis/1/Thermal/ "$(cat "${1:-$DATA/ilo4-thermal.json}")"
  p97_fix GET /redfish/v1/Chassis/1/Power/ "$(cat "$DATA/ilo4-power.json")"
}

# bmc_host: base-001 with the iLO driver, an address and the credential.
bmc_host() {
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "STATE", "INSTALLED"); $r->host_set($ARGV[0], "HOSTNAME", "base-001")' "$MAC"
  run "$HPSBMC" set "$MAC" --driver hpe-ilo --addr bmc.example.invalid
  [ "$status" -eq 0 ]
  run bash -c 'printf "%s\n%s\n" "$P97_USER" "$P97_PASS" | "$0" credential "$1"' "$HPSBMC" "$MAC"
  [ "$status" -eq 0 ]
}

# --- hps-bmc sensors -------------------------------------------------------------

@test "hps-bmc sensors --json prints the sensors document" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$HPSBMC" sensors base-001 --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.fans | map(.name) | join(",")' <<< "$output")" = "Fan 1,Fan 2,Fan 3" ]
  [ "$(jq -r '.temperatures[0] | [.name, .celsius, .upper_critical] | join(",")' <<< "$output")" = "01-Inlet Ambient,22,42" ]
  [ "$(jq -r '.power.consumed_watts' <<< "$output")" = 168 ]
  [ "$(jq -c 'keys' <<< "$output")" = '["fans","power","temperatures"]' ]
}

@test "hps-bmc sensors prints readable lines without --json" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$HPSBMC" sensors "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fans:"* ]]
  [[ "$output" == *"Fan 1"*"23 %"*"ok"* ]]
  [[ "$output" == *"01-Inlet Ambient"*"22 C"*"ok"*"(upper critical 42, fatal 47)"* ]]
  [[ "$output" == *"consumed"*"168 W"* ]]
  [[ "$output" == *"HpeServerPowerSupply"*"84 W"*"ok"* ]]
}

@test "hps-bmc sensors reads only: no write to the BMC, no bmc_last, no log line on success" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$HPSBMC" sensors base-001 --json
  [ "$status" -eq 0 ]
  run ! grep -E '^(POST|PATCH|PUT|DELETE)' "$CALLS_LOG"
  run ! grep -q 'action=sensors' "$SHIM_LOG"
  run --separate-stderr "$HPSBMC" list
  [[ "$output" != *"sensors"* ]]
}

@test "hps-bmc sensors: exit 4 when the BMC is unreachable, and the failure is logged" {
  ilo_sensors
  bmc_host
  FAKE_CURL_RC=7 run --separate-stderr "$HPSBMC" sensors base-001
  [ "$status" -eq 4 ]
  grep -q '^logger .*hps-bmc: action=sensors host=52540046[0-9a-f]* driver=hpe-ilo exit=4' "$SHIM_LOG"
}

@test "hps-bmc sensors: exit 5 for a host with no driver, 3 for a refused credential" {
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "HOSTNAME", "base-001")' "$MAC"
  run --separate-stderr "$HPSBMC" sensors base-001
  [ "$status" -eq 5 ]
  ilo_sensors
  run "$HPSBMC" set "$MAC" --driver hpe-ilo --addr bmc.example.invalid
  run bash -c 'printf "admin-test\nwrong\n" | "$0" credential "$1"' "$HPSBMC" "$MAC"
  run --separate-stderr "$HPSBMC" sensors base-001
  [ "$status" -eq 3 ]
}

@test "hps-bmc sensors needs one host, and its usage names it" {
  run --separate-stderr "$HPSBMC" sensors
  [ "$status" -eq 2 ]
  run --separate-stderr "$HPSBMC" --help
  [[ "$stderr" == *"hps-bmc sensors <host> [--json]"* ]]
}

@test "the credential is in no argv, no output and no log of a sensors read" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$HPSBMC" sensors base-001
  [ "$status" -eq 0 ]
  p97_no_credential_in "$SHIM_LOG"
  p97_no_credential_in "$CALLS_LOG"
  [[ "$output" != *"$P97_PASS"* ]]
  [[ "$stderr" != *"$P97_PASS"* ]]
}

# --- check_bmc -------------------------------------------------------------------

@test "check_bmc: OK, exit 0, one plugin line with the perfdata" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 0 ]
  [ "$(wc -l <<< "$output")" -eq 1 ]
  [[ "$output" == "BMC OK - 3 fans (max 31%), 3 temperatures (max 40 C, 02-CPU 1), 168 W, 2 power supplies | fans=3 temps=3 psus=2 fan_1_fan_pct=23% fan_2_fan_pct=31% fan_3_fan_pct=27% 01-inlet_ambient_temp_c=22;;42 02-cpu_1_temp_c=40;;70 03-cpu_2_temp_c=38;;70 power_watts=168 hpeserverpowersupply_psu_watts=84 hpeserverpowersupply_2_psu_watts=84" ]]
}

@test "check_bmc: a temperature over the BMC's critical threshold is CRITICAL, exit 2" {
  jq '.Temperatures[0].CurrentReading = 43' "$DATA/ilo4-thermal.json" > "$TEST_DIR/hot.json"
  ilo_sensors "$TEST_DIR/hot.json"
  bmc_host
  run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 2 ]
  [[ "$output" == "BMC CRITICAL - temperature 01-Inlet Ambient 43 C at or over critical 42 | "* ]]
}

@test "check_bmc: a fan the BMC calls warning is WARNING, exit 1" {
  jq '.Fans[1].Status.Health = "Warning"' "$DATA/ilo4-thermal.json" > "$TEST_DIR/fan.json"
  ilo_sensors "$TEST_DIR/fan.json"
  bmc_host
  run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 1 ]
  [[ "$output" == "BMC WARNING - fan Fan 2 is warning | "* ]]
}

@test "check_bmc: a BMC that does not answer is UNKNOWN, exit 3, one try, no perfdata" {
  ilo_sensors
  bmc_host
  FAKE_CURL_RC=28 run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 3 ]
  [[ "$output" == "BMC UNKNOWN - the BMC did not answer"* ]]
  [[ "$output" != *" | "* ]]
  run grep -c '^curl ' "$SHIM_LOG"
  [ "$output" -eq 1 ]
}

@test "check_bmc: a refused credential, no driver, an unknown host and no argument are UNKNOWN" {
  ilo_sensors
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "HOSTNAME", "base-001")' "$MAC"
  run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 3 ]
  [[ "$output" == "BMC UNKNOWN - no sensors from this BMC"* ]]
  run "$HPSBMC" set "$MAC" --driver hpe-ilo --addr bmc.example.invalid
  run bash -c 'printf "admin-test\nwrong\n" | "$0" credential "$1"' "$HPSBMC" "$MAC"
  run --separate-stderr "$CHECK" base-001
  [ "$status" -eq 3 ]
  [[ "$output" == "BMC UNKNOWN - the BMC refused the credential"* ]]
  run --separate-stderr "$CHECK" nosuch-001
  [ "$status" -eq 3 ]
  [[ "$output" == "BMC UNKNOWN - "* ]]
  run --separate-stderr "$CHECK"
  [ "$status" -eq 3 ]
}

@test "check_bmc: the credential is in no output" {
  ilo_sensors
  bmc_host
  FAKE_CURL_RC=7 run --separate-stderr "$CHECK" base-001
  [[ "$output" != *"$P97_PASS"* ]]
  [[ "$stderr" != *"$P97_PASS"* ]]
  p97_no_credential_in "$SHIM_LOG"
}

# --- hps-monitor -----------------------------------------------------------------

@test "hps-monitor logs check=bmc before the node's checks, in the host's run" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$MONITOR" run --host base-001
  [ "$status" -eq 0 ]
  mapfile -t lines < "$TEST_DIR/mon.log"
  [[ "${lines[0]}" == "info hps-monitor: host=base-001.lab.hps check=bmc state=OK BMC OK - 3 fans (max 31%)"*" | fans=3 temps=3 psus=2 fan_1_fan_pct=23% "* ]]
  [[ "${lines[1]}" == "info hps-monitor: host=base-001.lab.hps check=load state=OK LOAD OK - fine" ]]
  [[ "${lines[2]}" == "info hps-monitor: host=base-001.lab.hps checks=1 worst=OK duration="* ]]
}

@test "hps-monitor: a full run checks the BMC of a host that is not a target (not paired), before the tick line" {
  ilo_sensors
  bmc_host
  printf '#!/bin/sh\nprintf "%%s\\n" ips.lab.hps\n' > "$HPS_MONITOR_AGENTS"
  run --separate-stderr "$MONITOR" run
  [ "$status" -eq 0 ]
  grep -q 'check=bmc state=OK BMC OK' "$TEST_DIR/mon.log"
  run grep -n 'check=bmc\|tick hosts' "$TEST_DIR/mon.log"
  [[ "${lines[0]}" == *"check=bmc"* ]]
  [[ "${lines[1]}" == *"tick hosts=0"* ]]
}

@test "hps-monitor: a BMC that does not answer is that check's UNKNOWN and stops nothing else" {
  ilo_sensors
  bmc_host
  FAKE_CURL_RC=7 run --separate-stderr "$MONITOR" run
  [ "$status" -eq 0 ]
  grep -q '^err hps-monitor: host=base-001.lab.hps check=bmc state=UNKNOWN BMC UNKNOWN - the BMC did not answer' "$TEST_DIR/mon.log"
  grep -q 'host=base-001.lab.hps check=load state=OK' "$TEST_DIR/mon.log"
  grep -q 'tick hosts=1' "$TEST_DIR/mon.log"
  grep -q 'host=ips.lab.hps check=disk_log' "$TEST_DIR/mon.log"
}

@test "hps-monitor: a host that is down has its bmc line before its UNREACHABLE line" {
  ilo_sensors
  bmc_host
  : > "$TEST_DIR/node-down"
  run --separate-stderr "$MONITOR" run
  [ "$status" -eq 0 ]
  run grep -n 'host=base-001.lab.hps' "$TEST_DIR/mon.log"
  [[ "${lines[0]}" == *"check=bmc state=OK"* ]]
  [[ "${lines[1]}" == *"state=UNREACHABLE"* ]]
  [ "${#lines[@]}" -eq 2 ]
}

@test "hps-monitor: a bad state is also an event line" {
  jq '.Temperatures[0].CurrentReading = 43' "$DATA/ilo4-thermal.json" > "$TEST_DIR/hot.json"
  ilo_sensors "$TEST_DIR/hot.json"
  bmc_host
  run --separate-stderr "$MONITOR" run --host base-001
  [ "$status" -eq 0 ]
  grep -q '^err hps-monitor: host=base-001.lab.hps check=bmc state=CRITICAL BMC CRITICAL' "$TEST_DIR/mon.log"
  grep -q 'HPS-ALERT\|HPS-EVENT' "$TEST_DIR/mon.log"
  grep -q 'bmc on base-001.lab.hps is CRITICAL' "$TEST_DIR/mon.log"
}

@test "hps-monitor: a host with a manual or external driver is not checked, and neither is a host with no BMC" {
  ilo_sensors
  perl -MHPS::Registry -e '$r = HPS::Registry->new; $r->host_set($ARGV[0], "HOSTNAME", "base-001"); $r->host_set($ARGV[0], "bmc_driver", "manual"); $r->host_set("525400461a02", "HOSTNAME", "tch-001")' "$MAC"
  run --separate-stderr "$MONITOR" run
  [ "$status" -eq 0 ]
  run ! grep -q 'check=bmc' "$TEST_DIR/mon.log"
  run ! grep -q '^curl ' "$SHIM_LOG"
}

@test "hps-monitor: the BMC check is bounded and the call is only the sensors read" {
  ilo_sensors
  bmc_host
  run --separate-stderr "$MONITOR" run --host base-001
  [ "$status" -eq 0 ]
  run ! grep -E '^(POST|PATCH|PUT|DELETE)' "$CALLS_LOG"
  [ "$(wc -l < "$CALLS_LOG")" -eq 2 ]
  p97_no_credential_in "$TEST_DIR/mon.log"
}
