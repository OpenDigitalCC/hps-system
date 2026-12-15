#!/usr/bin/env bats
#
# check_sensors (docs/MONITORING.md "The in-band sensors check"): fans, temperatures and power read on
# the host itself. The sources are fakes: a hwmon tree under $TEST_DIR/hwmon, a device node under
# $TEST_DIR/dev and an ipmitool shim that prints $TEST_DIR/ipmi/<arguments joined with _>.txt (fails
# when there is none). Plus the wiring: the check is in every checks.conf and every bundle.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  P="$ROOT/node-manager/nixos-26/plugins/check_sensors"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/ibs-01.XXXXXX")"
  export TEST_DIR
  mkdir -p "$TEST_DIR/hwmon" "$TEST_DIR/dev" "$TEST_DIR/ipmi" "$TEST_DIR/bin" "$TEST_DIR/proc"
  printf 'processor\t: 0\nflags\t\t: fpu vme sse sse2 ht\n' > "$TEST_DIR/proc/cpuinfo"
  printf '#!/bin/sh\nf="%s/ipmi/$(echo "$*" | tr " " _).txt"\n[ -f "$f" ] || exit 1\n[ -f "%s/ipmi/sleep" ] && exec sleep 5\ncat "$f"\n' "$TEST_DIR" "$TEST_DIR" > "$TEST_DIR/bin/ipmitool"
  chmod +x "$TEST_DIR/bin/ipmitool"
  export HPS_HWMON="$TEST_DIR/hwmon" HPS_DEV="$TEST_DIR/dev" HPS_PROC="$TEST_DIR/proc" HPS_IPMITOOL="$TEST_DIR/bin/ipmitool"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# chip <hwmonN> <name>
chip() {
  mkdir -p "$TEST_DIR/hwmon/$1"
  printf '%s\n' "$2" > "$TEST_DIR/hwmon/$1/name"
}

# put <hwmonN> <file> <content>
put() { printf '%s\n' "$3" > "$TEST_DIR/hwmon/$1/$2"; }

sdr_temperature() {
  printf 'Inlet Ambient    | 01h | ok  |  9.1 | 22 degrees C\nCPU 1            | 02h | ok  |  3.1 | %s degrees C\nCPU 2            | 03h | ns  |  3.2 | No Reading\nExhaust          | 04h | ok  |  7.1 | Disabled\nSys Board        | 05h | ok  |  7.1 | 0 degrees C\nPlanar           | 06h | ok  |  7.1 | na\n' "${1:-54}" > "$TEST_DIR/ipmi/sdr_type_Temperature.txt"
}

sdr_fan_hpe() {
  printf 'Fan 1            | 30h | ok  | 29.1 | %s percent\nFan 2            | 31h | ok  | 29.2 | 32 percent\nFan 3            | 32h | ns  | 29.3 | na\nFan 4            | 33h | ok  | 29.4 | 0 percent\n' "${1:-17.64}" > "$TEST_DIR/ipmi/sdr_type_Fan.txt"
}

dcmi() {
  printf '\n    Instantaneous power reading:                   212 Watts\n    Minimum during sampling period:                 70 Watts\n    Maximum during sampling period:                400 Watts\n' > "$TEST_DIR/ipmi/dcmi_power_reading.txt"
}

ipmi_device() { : > "$TEST_DIR/dev/ipmi0"; }

# ---- hwmon only -------------------------------------------------------------------------

@test "hwmon only: temperatures with labels, fans in rpm, power in microwatts; the hottest, fastest and the counts are the summary" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 54000
  put hwmon0 temp1_label "Package id 0"
  put hwmon0 temp2_input 48500
  put hwmon0 temp2_label "Core 0"
  chip hwmon1 hpe_fan
  put hwmon1 fan1_input 5400
  put hwmon1 fan1_label "Fan 3"
  put hwmon1 fan2_input 3000
  put hwmon1 power1_average 212000000
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 54 C (coretemp Package id 0), fans max 5400 rpm (hpe_fan Fan 3), power 212 W; 2 temperatures, 2 fans | "* ]]
  [[ "$output" == *" temps=2 fans=2 temp_max_c=54 fan_max_rpm=5400 power_watts=212 "* ]]
  [[ "$output" == *" coretemp_package_id_0_temp_c=54 "* ]]
  [[ "$output" == *" coretemp_core_0_temp_c=48.5 "* ]]
  [[ "$output" == *" hpe_fan_fan_3_fan_rpm=5400 hpe_fan_fan2_fan_rpm=3000 "* ]]
  [[ "$output" == *" hpe_fan_power1_power_w=212"* ]]
  [[ "$output" != *"fan_max_pct"* ]]
}

@test "hwmon: power_input wins over power_average of the same sensor; a second chip of the same name gets _2" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 40000
  chip hwmon1 coretemp
  put hwmon1 temp1_input 61000
  put hwmon1 power1_input 100000000
  put hwmon1 power1_average 90000000
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hottest 61 C (coretemp temp1)"* ]]
  [[ "$output" == *" coretemp_temp1_temp_c=40 coretemp_temp1_temp_c_2=61 "* ]]
  [[ "$output" == *" power_watts=100 "* ]]
}

@test "hwmon: a sensor that reads 0, na, an empty file or a negative number is skipped, and the rest counts" {
  chip hwmon0 acpitz
  put hwmon0 temp1_input 0
  put hwmon0 temp2_input na
  put hwmon0 temp3_input ""
  put hwmon0 temp4_input -5000
  put hwmon0 temp5_input 42000
  put hwmon0 fan1_input 0
  put hwmon0 power1_input 0
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 42 C (acpitz temp5); 1 temperature | temps=1 fans=0 temp_max_c=42 acpitz_temp5_temp_c=42" ]]
}

@test "hwmon: a chip with no name file is named by its directory" {
  mkdir -p "$TEST_DIR/hwmon/hwmon7"
  put hwmon7 temp1_input 33000
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hottest 33 C (hwmon7 temp1)"* ]]
}

# ---- IPMI only --------------------------------------------------------------------------

@test "IPMI only (HPE): fans in percent, temperatures in degrees C, power from DCMI; no reading, na, disabled and 0 are skipped" {
  ipmi_device
  sdr_temperature 54
  sdr_fan_hpe 17.64
  dcmi
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 54 C (ipmi CPU 1), fans max 32% (ipmi Fan 2), power 212 W; 2 temperatures, 2 fans | "* ]]
  [[ "$output" == *" temps=2 fans=2 temp_max_c=54 fan_max_pct=32% power_watts=212 "* ]]
  [[ "$output" == *" ipmi_fan_1_fan_pct=17.64% ipmi_fan_2_fan_pct=32%" ]]
  [[ "$output" == *" ipmi_inlet_ambient_temp_c=22 "* ]]
  [[ "$output" != *"ipmi_cpu_2"* && "$output" != *"ipmi_exhaust"* && "$output" != *"ipmi_sys_board"* && "$output" != *"ipmi_fan_3"* && "$output" != *"ipmi_fan_4"* ]]
}

@test "IPMI only: fans in RPM, and the device node under /dev/ipmi/0 or /dev/ipmidev/0 is found" {
  mkdir -p "$TEST_DIR/dev/ipmidev"
  : > "$TEST_DIR/dev/ipmidev/0"
  printf 'Fan 1 | 30h | ok | 29.1 | 5400 RPM\nFan 2 | 31h | ok | 29.2 | 5100 RPM\n' > "$TEST_DIR/ipmi/sdr_type_Fan.txt"
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - fans max 5400 rpm (ipmi Fan 1); 2 fans | temps=0 fans=2 fan_max_rpm=5400 ipmi_fan_1_fan_rpm=5400 ipmi_fan_2_fan_rpm=5100" ]]
}

@test "IPMI: a temperature in degrees F is converted; a failing ipmitool call is left out, the others are read" {
  ipmi_device
  printf 'Ambient | 01h | ok | 9.1 | 104 degrees F\n' > "$TEST_DIR/ipmi/sdr_type_Temperature.txt"
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 40 C (ipmi Ambient); 1 temperature | temps=1 fans=0 temp_max_c=40 ipmi_ambient_temp_c=40" ]]
}

@test "IPMI: a device node with no ipmitool binary is not a failure; hwmon is read and the lack is not an error" {
  ipmi_device
  chip hwmon0 coretemp
  put hwmon0 temp1_input 50000
  HPS_IPMITOOL="$TEST_DIR/bin/not-there" run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 50 C (coretemp temp1); 1 temperature | temps=1 fans=0 temp_max_c=50 coretemp_temp1_temp_c=50" ]]
}

@test "IPMI: ipmitool is there but there is no device node: it is not called" {
  sdr_temperature 99
  printf '#!/bin/sh\necho called >> "%s/called"\n' "$TEST_DIR" > "$TEST_DIR/bin/ipmitool"
  chmod +x "$TEST_DIR/bin/ipmitool"
  run "$P"
  [ "$status" -eq 3 ]
  [ ! -e "$TEST_DIR/called" ]
}

@test "IPMI: ipmitool that outlives the budget is cut; what hwmon gave stands, and the run is short" {
  ipmi_device
  sdr_temperature 54
  : > "$TEST_DIR/ipmi/sleep"
  chip hwmon0 coretemp
  put hwmon0 temp1_input 50000
  SECONDS=0
  HPS_SENSORS_LIMIT=1 run "$P"
  [ "$status" -eq 0 ]
  [ "$SECONDS" -le 4 ]
  [[ "$output" == "SENSORS OK - hottest 50 C (coretemp temp1); 1 temperature | "* ]]
}

# ---- both -------------------------------------------------------------------------------

@test "both sources: every reading is recorded, the hottest is over both, power is the DCMI one" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 70000
  put hwmon0 fan1_input 6000
  put hwmon0 power1_average 90000000
  ipmi_device
  sdr_temperature 54
  sdr_fan_hpe 17.64
  dcmi
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - hottest 70 C (coretemp temp1), fans max 32% / 6000 rpm (ipmi Fan 2), power 212 W; 3 temperatures, 3 fans | "* ]]
  [[ "$output" == *" temp_max_c=70 fan_max_pct=32% fan_max_rpm=6000 power_watts=212 "* ]]
}

# ---- neither ----------------------------------------------------------------------------

@test "neither: UNKNOWN, and the text says which sources were looked for" {
  run "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == "SENSORS UNKNOWN - no reading from any source (hwmon: no temperature, fan or power reading in $TEST_DIR/hwmon; IPMI in-band: no $TEST_DIR/dev/ipmi0, $TEST_DIR/dev/ipmi/0 or $TEST_DIR/dev/ipmidev/0)" ]]
}

@test "neither, a device node but no ipmitool: UNKNOWN names that" {
  ipmi_device
  HPS_IPMITOOL="$TEST_DIR/bin/not-there" run "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPMI in-band: $TEST_DIR/dev/ipmi0 is there, ipmitool is not"* ]]
}

@test "neither, ipmitool gives nothing readable: UNKNOWN names that" {
  ipmi_device
  printf 'Inlet | 01h | ns | 9.1 | No Reading\n' > "$TEST_DIR/ipmi/sdr_type_Temperature.txt"
  run "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"gave no reading from $TEST_DIR/dev/ipmi0"* ]]
}

@test "neither, on a virtual machine: OK, not UNKNOWN (a guest has no sensor to read)" {
  printf 'flags\t\t: fpu vme hypervisor lahf_lm\n' > "$TEST_DIR/proc/cpuinfo"
  run "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == "SENSORS OK - no sensors: this is a virtual machine ("*") | temps=0 fans=0" ]]
}

@test "a virtual machine that does give a reading reports it as any host does" {
  printf 'flags\t\t: fpu vme hypervisor\n' > "$TEST_DIR/proc/cpuinfo"
  chip hwmon0 acpitz
  put hwmon0 temp1_input 30000
  run "$P"
  [[ "$output" == "SENSORS OK - hottest 30 C"* ]]
}

# ---- thresholds -------------------------------------------------------------------------

@test "thresholds: the hottest temperature is WARNING from 80 and CRITICAL from 90 by default" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 79900
  run "$P"
  [ "$status" -eq 0 ]
  put hwmon0 temp1_input 80000
  run "$P"
  [ "$status" -eq 1 ]
  [[ "$output" == "SENSORS WARNING - hottest 80 C (coretemp temp1); 1 temperature; hottest 80 C is at or over 80 C | "* ]]
  put hwmon0 temp1_input 91000
  run "$P"
  [ "$status" -eq 2 ]
  [[ "$output" == "SENSORS CRITICAL - "*"hottest 91 C is at or over 90 C | "* ]]
}

@test "thresholds: -w and -c move them" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 60000
  run "$P" -w 55 -c 70
  [ "$status" -eq 1 ]
  run "$P" -w 40 -c 60
  [ "$status" -eq 2 ]
  run "$P" -w 61 -c 62
  [ "$status" -eq 0 ]
}

@test "thresholds: fans are WARNING from 70 percent by default and have no CRITICAL; -f and -F set them" {
  ipmi_device
  sdr_fan_hpe 69
  run "$P"
  [ "$status" -eq 0 ]
  sdr_fan_hpe 75
  run "$P"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fans 75% are at or over 70%"* ]]
  sdr_fan_hpe 100
  run "$P"
  [ "$status" -eq 1 ]
  run "$P" -F 95
  [ "$status" -eq 2 ]
  [[ "$output" == *"fans 100% are at or over 95%"* ]]
  run "$P" -f 101
  [ "$status" -eq 0 ]
}

@test "thresholds: fans in rpm alone raise nothing" {
  chip hwmon0 hpe_fan
  put hwmon0 fan1_input 99999
  run "$P"
  [ "$status" -eq 0 ]
}

@test "the worst of temperature and fan is the state" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 95000
  ipmi_device
  sdr_fan_hpe 75
  run "$P"
  [ "$status" -eq 2 ]
  [[ "$output" == *"hottest 95 C is at or over 90 C, fans 75% are at or over 70%"* ]]
}

@test "a bad option or a threshold that is not a number is UNKNOWN with the usage" {
  run "$P" -x
  [ "$status" -eq 3 ]
  [[ "$output" == *"SENSORS UNKNOWN - usage: check_sensors "* ]]
  run "$P" -w hot
  [ "$status" -eq 3 ]
  [[ "$output" == "SENSORS UNKNOWN - the thresholds are numbers" ]]
}

@test "the output is the perfdata the monitor reads: temp_max_c, fan_max_pct, fan_max_rpm, power_watts" {
  chip hwmon0 coretemp
  put hwmon0 temp1_input 54000
  put hwmon0 fan1_input 5400
  ipmi_device
  sdr_fan_hpe 17.64
  dcmi
  run "$P"
  perf=${output#* | }
  for l in temps fans temp_max_c fan_max_pct fan_max_rpm power_watts; do
    [[ " $perf " == *" $l="* ]] || { echo "no $l in $perf"; return 1; }
  done
}

# ---- the wiring -------------------------------------------------------------------------

@test "wiring: the check is shellcheck clean, executable and carries the PATH marker" {
  [ -x "$P" ]
  run shellcheck -s bash -S warning "$P"
  [ "$status" -eq 0 ]
  grep -qxF '# @HPS_PATH@' "$P"
}

@test "wiring: every delivery names it: the node images, the starter role, the layer's monitor and its bundle" {
  grep -qF '"sensors = check_sensors"' "$ROOT/nix/modules/hps-monitor.nix"
  grep -qF '(usagePlugin "check_sensors"' "$ROOT/nix/modules/hps-monitor.nix"
  grep -qF 'IPMITOOL=${HPS_IPMITOOL:-ipmitool}' "$P"
  grep -qF 'printf '"'"'sensors = check_sensors\n'"'"'' "$ROOT/node-manager/bundle/role"
  grep -qF 'check_swap_use check_sensors"' "$ROOT/node-manager/bundle/role"
  grep -qF 'printf '"'"'sensors = check_sensors\n'"'"'' "$ROOT/bootstrap/scripts/layer-monitor"
  grep -qF 'check_swap_use check_sensors check_vms' "$ROOT/bootstrap/scripts/layer-monitor"
  grep -qF 'check_swap_use check_sensors check_vms' "$ROOT/lib/functions.d/node-bundle-functions.sh"
}

@test "wiring: the images carry ipmitool and the IPMI modules" {
  grep -qxF 'ipmitool' "$ROOT/bootstrap-image/packages"
  grep -qE '^[[:space:]]+ipmitool$' "$ROOT/nix/modules/hps-common.nix"
  grep -qF '"ipmi_si" "ipmi_devintf"' "$ROOT/nix/modules/hps-common.nix"
  grep -qF 'ipmi_si ipmi_devintf' "$ROOT/bootstrap/scripts/layer-init"
}
