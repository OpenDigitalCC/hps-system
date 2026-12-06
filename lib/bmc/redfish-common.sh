#!/usr/bin/env bash
# redfish-common.sh - shared code of the Redfish drivers (redfish-generic,
# hpe-ilo, dell-idrac). Sourced by a driver after it has set its quirk
# variables; it is not a driver itself (see docs/BMC.md).
#
# Contract (docs/BMC.md): <driver> <action>; target in BMC_ADDR and BMC_OPT_*;
# credential on stdin, two lines (user, password), never on argv, never printed.
# curl gets the credential through a config on its own stdin (-K -), so it never
# shows in a process list.
#
# Quirk variables a driver may set before calling rf_main:
#   RF_SYSTEM_DEFAULT   ComputerSystem path used without discovery
#   RF_MANAGER_DEFAULT  Manager path used without discovery
#   RF_TRAILING_SLASH   1: every path ends in / (iLO 4 redirects otherwise)
#   RF_PXE_MODE         send | omit | auto: BootSourceOverrideMode in pxe-once
#   RF_PXE_MODE_VALUE   value sent (default UEFI; option boot_mode=bios sends Legacy)
#   RF_CHASSIS_DEFAULT  Chassis path used without discovery (sensors)
#   RF_CONSOLE         console method (ssh-vsp); unset: exit 5
#   RF_CONSOLE_OPTION  1: the host option console=<method> chooses it (redfish-generic)
set -euo pipefail

rf_here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=console-common.sh
. "$rf_here/console-common.sh"

: "${RF_SYSTEM_DEFAULT:=}"
: "${RF_MANAGER_DEFAULT:=}"
: "${RF_CHASSIS_DEFAULT:=}"
: "${RF_TRAILING_SLASH:=0}"
: "${RF_PXE_MODE:=auto}"
: "${RF_PXE_MODE_VALUE:=UEFI}"
: "${RF_CONSOLE:=}"
: "${RF_CONSOLE_OPTION:=0}"

RF_USER=""
RF_PASS=""
RF_CODE=""
RF_BODY=""
RF_SYSTEM=""
RF_SYSJSON=""

die() {
  # die <exit code> <message>
  printf '%s: %s\n' "${RF_NAME:-redfish}" "$2" >&2
  exit "$1"
}

read_credential() {
  IFS= read -r RF_USER || true
  IFS= read -r RF_PASS || true
  [[ -n "$RF_USER" && -n "$RF_PASS" ]] || die 3 "no credential supplied on stdin"
  [[ -n "${BMC_ADDR:-}" ]] || die 1 "BMC_ADDR is not set"
}

# cfg_quote <text>: text escaped for a double-quoted curl config value.
cfg_quote() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

norm_path() {
  local p="$1"
  if [[ "$RF_TRAILING_SLASH" == 1 && "$p" != */ ]]; then
    p="$p/"
  fi
  printf '%s' "$p"
}

# rf_req <METHOD> <path> [json body]: sets RF_CODE (HTTP status) and RF_BODY.
# Exit 4 when the BMC cannot be reached.
rf_req() {
  local method="$1" path out rc=0 insecure=(-k)
  path="$(norm_path "$2")"
  local body="${3:-}"
  # -L as lab/ilo.sh (proven on iLO 4): iLO redirects some Redfish paths. curl
  # sends the credential to the same host only (no --location-trusted).
  local args=(-sS -L --max-time "${BMC_OPT_timeout:-20}" -K - -X "$method" -w '\n%{http_code}')
  if [[ "${BMC_OPT_tls_verify:-}" == yes ]]; then
    insecure=()
  fi
  args+=("${insecure[@]}")
  if [[ -n "$body" ]]; then
    args+=(-H 'Content-Type: application/json' -d "$body")
  fi
  args+=("https://${BMC_ADDR}${path}")
  out="$(printf 'user = "%s:%s"\n' "$(cfg_quote "$RF_USER")" "$(cfg_quote "$RF_PASS")" | curl "${args[@]}")" || rc=$?
  if [[ $rc -ne 0 ]]; then
    case $rc in
      6 | 7 | 28 | 35 | 52 | 55 | 56 | 60) die 4 "BMC $BMC_ADDR unreachable (curl exit $rc)" ;;
      *) die 1 "curl failed (exit $rc)" ;;
    esac
  fi
  RF_CODE="${out##*$'\n'}"
  RF_BODY="${out%$'\n'*}"
}

# code_to_exit <code>: 0 for 2xx, else the contract exit code.
code_to_exit() {
  case "$1" in
    2??) return 0 ;;
    401 | 403 | 409) return 3 ;;
    404 | 405 | 501) return 5 ;;
    *) return 1 ;;
  esac
}

# rf_check <what>: exit with the mapped code unless the last request was 2xx.
rf_check() {
  local rc=0
  code_to_exit "$RF_CODE" || rc=$?
  if [[ $rc -ne 0 ]]; then
    die "$rc" "$1: HTTP $RF_CODE"
  fi
}

find_system() {
  if [[ -n "$RF_SYSTEM_DEFAULT" ]]; then
    RF_SYSTEM="$RF_SYSTEM_DEFAULT"
    return 0
  fi
  rf_req GET /redfish/v1/Systems
  rf_check "list systems"
  RF_SYSTEM="$(jq -r '.Members[0]["@odata.id"] // empty' <<< "$RF_BODY")"
  [[ -n "$RF_SYSTEM" ]] || die 1 "no ComputerSystem found"
}

load_system() {
  find_system
  rf_req GET "$RF_SYSTEM"
  rf_check "read system"
  RF_SYSJSON="$RF_BODY"
}

find_manager_path() {
  if [[ -n "$RF_MANAGER_DEFAULT" ]]; then
    printf '%s' "$RF_MANAGER_DEFAULT"
    return 0
  fi
  rf_req GET /redfish/v1/Managers
  rf_check "list managers"
  jq -r '.Members[0]["@odata.id"] // empty' <<< "$RF_BODY"
}

act_status() {
  local power model serial fw mgr
  load_system
  power="$(jq -r '(.PowerState // "") | ascii_downcase | if . == "on" then "on" elif . == "off" then "off" else "unknown" end' <<< "$RF_SYSJSON")"
  model="$(jq -r '.Model // ""' <<< "$RF_SYSJSON")"
  serial="$(jq -r '.SerialNumber // ""' <<< "$RF_SYSJSON")"
  fw=""
  mgr="$(find_manager_path || true)"
  if [[ -n "$mgr" ]]; then
    rf_req GET "$mgr"
    if [[ "$RF_CODE" == 2?? ]]; then
      fw="$(jq -r '.FirmwareVersion // ""' <<< "$RF_BODY")"
    fi
  fi
  jq -cn --arg power "$power" --arg model "$model" --arg serial "$serial" --arg fw "$fw" \
    '{power: $power, model: $model, serial: $serial, bmc_firmware: $fw}'
}

# reset_target: the ComputerSystem.Reset action URI from the loaded system.
reset_target() {
  local t
  t="$(jq -r '.Actions["#ComputerSystem.Reset"].target // empty' <<< "$RF_SYSJSON")"
  if [[ -z "$t" ]]; then
    t="${RF_SYSTEM%/}/Actions/ComputerSystem.Reset"
  fi
  printf '%s' "$t"
}

# pick_reset_type <candidate...>: the first candidate the system lists in
# ResetType@Redfish.AllowableValues (the first candidate when it lists none).
# Exit 5 when none is allowed.
pick_reset_type() {
  local allowed c
  allowed="$(jq -r '(.Actions["#ComputerSystem.Reset"]["ResetType@Redfish.AllowableValues"] // [])[]' <<< "$RF_SYSJSON")"
  if [[ -z "$allowed" ]]; then
    printf '%s' "$1"
    return 0
  fi
  for c in "$@"; do
    if grep -qx "$c" <<< "$allowed"; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 5
}

do_reset() {
  local rtype rc=0
  rtype="$(pick_reset_type "$@")" || rc=$?
  [[ $rc -eq 0 ]] || die 5 "none of ($*) is an allowed ResetType"
  printf '%s: ComputerSystem.Reset %s\n' "${RF_NAME:-redfish}" "$rtype" >&2
  rf_req POST "$(reset_target)" "$(jq -cn --arg t "$rtype" '{ResetType: $t}')"
  rf_check "ComputerSystem.Reset $rtype"
}

current_power() {
  jq -r '(.PowerState // "") | ascii_downcase' <<< "$RF_SYSJSON"
}

act_power() {
  load_system
  case "$1" in
    on)
      if [[ "$(current_power)" == on ]]; then
        printf '%s: already on\n' "${RF_NAME:-redfish}" >&2
        return 0
      fi
      do_reset On ForceOn
      ;;
    # PushPowerButton when GracefulShutdown is not offered (iLO 4 v2.76 lists
    # On, ForceOff, ForceRestart, Nmi, PushPowerButton; lab 2026-11-11). A
    # button press toggles, so an Off system is left alone.
    off)
      if [[ "$(current_power)" == off ]]; then
        printf '%s: already off\n' "${RF_NAME:-redfish}" >&2
        return 0
      fi
      do_reset GracefulShutdown PushPowerButton
      ;;
    force-off) do_reset ForceOff ;;
    reset) do_reset ForceRestart PowerCycle GracefulRestart ;;
    *) die 1 "unknown power action $1" ;;
  esac
}

act_pxe_once() {
  local allowed mode_json target_json
  load_system
  # Host options (hps-bmc set <host> --option k=v):
  #   pxe_override=boot-order  no override: power on or restart and let the boot
  #                            order (network first) decide
  #   pxe_uefi_target=<id>     override to that UEFI boot device (an entry of
  #                            UefiTargetBootSourceOverrideSupported), so the
  #                            firmware cannot pick an uncabled PXE port. Lab
  #                            2026-11-10: a plain Pxe override on the DL360
  #                            gave no DHCP at all on the cabled FlexLOM port.
  if [[ "${BMC_OPT_pxe_override:-}" == boot-order ]]; then
    printf '%s: pxe-once by boot order (no override)\n' "${RF_NAME:-redfish}" >&2
    if [[ "$(current_power)" == on ]]; then
      do_reset ForceRestart PowerCycle GracefulRestart
    else
      do_reset On ForceOn
    fi
    return 0
  fi
  if [[ -n "${BMC_OPT_pxe_uefi_target:-}" ]]; then
    if ! jq -e --arg t "$BMC_OPT_pxe_uefi_target" '(.Boot.UefiTargetBootSourceOverrideSupported // []) | index($t)' <<< "$RF_SYSJSON" > /dev/null; then
      die 3 "pxe_uefi_target '$BMC_OPT_pxe_uefi_target' is not a UEFI boot target of this system"
    fi
    # Two PATCHes, device first: iLO 4 refuses BootSourceOverrideTarget
    # UefiTarget in the same request ("BootSourceOverrideTarget cannot be set
    # before UefiTargetBootSourceOverride is set", HTTP 400, lab 2026-11-10);
    # the order is also valid on any Redfish system.
    printf '%s: one-time boot override -> UEFI target %s\n' "${RF_NAME:-redfish}" "$BMC_OPT_pxe_uefi_target" >&2
    target_json="$(jq -cn --arg t "$BMC_OPT_pxe_uefi_target" '{Boot: {UefiTargetBootSourceOverride: $t}}')"
    rf_req PATCH "$RF_SYSTEM" "$target_json"
    rf_check "UEFI boot target"
    rf_req PATCH "$RF_SYSTEM" '{"Boot":{"BootSourceOverrideTarget":"UefiTarget","BootSourceOverrideEnabled":"Once"}}'
    rf_check "boot override"
    if [[ "$(current_power)" == on ]]; then
      do_reset ForceRestart PowerCycle GracefulRestart
    else
      do_reset On ForceOn
    fi
    return 0
  fi
  # Standard annotation, else iLO 4's BootSourceOverrideSupported list.
  allowed="$(jq -r '(.Boot["BootSourceOverrideTarget@Redfish.AllowableValues"] // .Boot.BootSourceOverrideSupported // [])[]' <<< "$RF_SYSJSON")"
  if [[ -n "$allowed" ]] && ! grep -qx Pxe <<< "$allowed"; then
    die 5 "Pxe is not an allowed BootSourceOverrideTarget"
  fi
  local mode="$RF_PXE_MODE_VALUE"
  if [[ "${BMC_OPT_boot_mode:-}" == bios ]]; then
    mode=Legacy
  fi
  local send_mode=0
  case "$RF_PXE_MODE" in
    send) send_mode=1 ;;
    auto) jq -e '.Boot | has("BootSourceOverrideMode")' <<< "$RF_SYSJSON" > /dev/null && send_mode=1 ;;
    *) send_mode=0 ;;
  esac
  mode_json='{}'
  if [[ $send_mode -eq 1 ]]; then
    mode_json="$(jq -cn --arg m "$mode" '{BootSourceOverrideMode: $m}')"
  fi
  target_json="$(jq -cn --argjson m "$mode_json" '{Boot: ({BootSourceOverrideTarget: "Pxe", BootSourceOverrideEnabled: "Once"} + $m)}')"
  printf '%s: one-time boot override -> PXE\n' "${RF_NAME:-redfish}" >&2
  rf_req PATCH "$RF_SYSTEM" "$target_json"
  rf_check "boot override"
  if [[ "$(current_power)" == on ]]; then
    do_reset ForceRestart PowerCycle GracefulRestart
  else
    do_reset On ForceOn
  fi
}

act_identify() {
  load_system
  local body
  if jq -e 'has("LocationIndicatorActive")' <<< "$RF_SYSJSON" > /dev/null; then
    body='{"LocationIndicatorActive":true}'
  elif jq -e 'has("IndicatorLED")' <<< "$RF_SYSJSON" > /dev/null; then
    body='{"IndicatorLED":"Blinking"}'
  else
    die 5 "no indicator LED property on the system"
  fi
  rf_req PATCH "$RF_SYSTEM" "$body"
  rf_check "identify"
}

# rf_try <path>: GET the path; 0 when it answered 2xx (RF_BODY is JSON), 1 when
# the BMC does not have it (404, 405, 501, or a body that is not JSON); any other
# answer exits with the contract code (401/403 give 3, the rest 1).
rf_try() {
  rf_req GET "$1"
  case "$RF_CODE" in
    404 | 405 | 501) return 1 ;;
  esac
  rf_check "read $1"
  jq -e . <<< "$RF_BODY" > /dev/null 2>&1 || return 1
}

# find_chassis: the Chassis paths in RF_CHASSIS (the quirk default, else every
# member of the collection).
find_chassis() {
  RF_CHASSIS=()
  if [[ -n "$RF_CHASSIS_DEFAULT" ]]; then
    RF_CHASSIS=("$RF_CHASSIS_DEFAULT")
    return 0
  fi
  rf_req GET /redfish/v1/Chassis
  rf_check "list chassis"
  mapfile -t RF_CHASSIS < <(jq -r '(.Members // [])[]["@odata.id"] // empty' <<< "$RF_BODY")
  [[ ${#RF_CHASSIS[@]} -gt 0 ]] || die 5 "no Chassis found"
}

# The sensors document (docs/BMC.md "Sensors"): one jq program over
# {thermal: [Thermal documents], power: [Power documents]}. Only names, readings,
# thresholds and health are kept: no serial number, model or address.
# shellcheck disable=SC2016  # jq program, not shell
RF_SENSORS_JQ='
def health: ((.Status // {}).Health // "" | ascii_downcase) | if . == "ok" or . == "warning" or . == "critical" then . else "unknown" end;
def present: ((.Status // {}).State // "" | ascii_downcase) != "absent";
def opt($k; $v): if $v == null then {} else {($k): $v} end;
{
  fans: [ .thermal[] | (.Fans // [])[] | select(present)
    | ((.ReadingUnits // .Units // "") | ascii_downcase) as $u
    | (.Reading // .CurrentReading) as $r
    | {name: (.Name // .FanName // .MemberId // "fan"), health: health}
      + (if $u == "rpm" then opt("rpm"; $r) elif $u == "percent" then opt("percent"; $r) else {} end) ],
  temperatures: [ .thermal[] | (.Temperatures // [])[] | select(present)
    | (.ReadingCelsius // .CurrentReading) as $r | select($r != null)
    | {name: (.Name // .MemberId // "temperature"), celsius: $r, health: health}
      + opt("upper_warning"; .UpperThresholdNonCritical)
      + opt("upper_critical"; .UpperThresholdCritical)
      + opt("upper_fatal"; .UpperThresholdFatal) ],
  power: (
    ([ .power[] | (.PowerControl // []) | (if type == "array" then . else [.] end)[]
       | (.PowerConsumedWatts // (.PowerMetrics // {}).AverageConsumedWatts) | select(. != null) ] | .[0]) as $w
    | opt("consumed_watts"; $w)
      + {supplies: [ .power[] | (.PowerSupplies // [])[] | select(present)
          | {name: (.Name // .MemberId // "power supply"), health: health}
            + opt("watts"; (.PowerOutputWatts // .LastPowerOutputWatts)) ]} )
}'

# act_sensors: fans, temperatures and power from the Thermal and Power resources
# of the chassis. Read-only (GET only). stdout: one JSON line. Exit 5 when the
# BMC has neither resource.
act_sensors() {
  local c cp tp pp thermals='[]' powers='[]' got=0
  find_chassis
  for c in "${RF_CHASSIS[@]}"; do
    tp="${c%/}/Thermal"
    pp="${c%/}/Power"
    if [[ -z "$RF_CHASSIS_DEFAULT" ]]; then
      # discovered: follow the chassis document's own links when it has them
      if rf_try "$c"; then
        cp="$RF_BODY"
        tp="$(jq -r '.Thermal["@odata.id"] // empty' <<< "$cp")"
        pp="$(jq -r '.Power["@odata.id"] // empty' <<< "$cp")"
        [[ -n "$tp" ]] || tp="${c%/}/Thermal"
        [[ -n "$pp" ]] || pp="${c%/}/Power"
      fi
    fi
    if rf_try "$tp"; then
      thermals="$(jq -c --argjson d "$RF_BODY" '. + [$d]' <<< "$thermals")"
      got=1
    fi
    if rf_try "$pp"; then
      powers="$(jq -c --argjson d "$RF_BODY" '. + [$d]' <<< "$powers")"
      got=1
    fi
  done
  [[ $got -eq 1 ]] || die 5 "no Thermal or Power resource on this BMC"
  jq -cn --argjson thermal "$thermals" --argjson power "$powers" \
    '{thermal: $thermal, power: $power}' | jq -c "$RF_SENSORS_JQ"
}

# rf_console: the serial console, by the driver's method.
rf_console() {
  local method="$RF_CONSOLE"
  if [[ -z "$method" && "$RF_CONSOLE_OPTION" == 1 ]]; then
    method="${BMC_OPT_console:-}"
  fi
  case "$method" in
    ssh-vsp) console_ssh_vsp ;;
    "") die 5 "no serial console method for this device (host option console=ssh-vsp selects the iLO method)" ;;
    *) die 5 "unknown console method '$method'" ;;
  esac
}

rf_main() {
  local action="${1:-}"
  case "$action" in
    console) rf_console; return ;;
    status | on | off | force-off | reset | pxe-once | identify | sensors | storage) ;;
    *) die 1 "usage: <driver> status|on|off|force-off|reset|pxe-once|identify|sensors|storage|console" ;;
  esac
  # storage is the driver's own (a driver that defines act_storage, hpe-ilo): the others answer that it is not supported
  if [[ "$action" == storage ]] && ! declare -F act_storage > /dev/null; then
    die 5 "storage is not supported by this driver"
  fi
  read_credential
  case "$action" in
    status) act_status ;;
    sensors) act_sensors ;;
    storage) act_storage ;;
    pxe-once) act_pxe_once ;;
    identify) act_identify ;;
    *) act_power "$action" ;;
  esac
}
