#!/usr/bin/env bash
#
# hps-audit - read-only hardware audit of an unknown node, reported to the IPS.
#
# Runs once from the audit image (nix/modules/hps-audit.nix, oneshot after
# network-online). Collects CPU, memory, NUMA, PCI, storage-controller mode,
# block devices by id, existing filesystems and pools, NICs and DMI, assembles
# one JSON document and POSTs it to
#   http://<ips>/cgi-bin/boot_manager.sh?cmd=node_audit
# where <ips> is hps.ips= on the kernel command line (fallback: the default
# gateway). Besides the hardware inventory it keeps the evidence needed to
# explain a missing or mis-reported drive: the kernel log (capped), the SCSI
# host and device attributes, /proc/scsi/scsi and the hpsa/smartpqi driver
# bindings. The JSON is kept under HPS_AUDIT_TRIM_BYTES (the intake refuses
# more than HPS_AUDIT_MAX_BYTES, 256 KiB) by dropping the oldest dmesg lines.
# Then prints a banner to the consoles. After a post the IPS accepted (HTTP 200)
# it logs one line and reboots (IPS-14): the IPS then holds the node at iPXE
# until a role is set, so a node without power control needs no power action.
# A failed or skipped post leaves the system up (nothing was stored). The IPS
# turns the reboot off with hps.audit_reboot=0 on the kernel command line
# (cluster key held_reboot_after_audit=false).
#
# STRICTLY READ-ONLY: every command here only reads. `zpool import` with no
# pool name and no -f lists importable pools and imports nothing. Never add a
# command that writes to a disk (mdadm, wipefs, dd, zpool create/import <pool>,
# parted, mkfs) - test_p1_41 asserts their absence from the command log.
#
# Overrides for tests: HPS_CMDLINE (file, default /proc/cmdline), HPS_SYS
# (default /sys), HPS_PROC (default /proc), HPS_CONSOLES (space list of
# console devices), HPS_AUDIT_OUT (keep the JSON here), HPS_IPS (skip
# discovery), HPS_REBOOT_CMD (default `systemctl reboot`), HPS_REBOOT_DELAY
# (seconds the banner stays readable before the reboot, default 5),
# HPS_AUDIT_TRIM_BYTES
# (default 204800), HPS_DMESG_LINES (default 2000).
#
# BMC identity (IPS-08): `ipmitool lan print` and `ipmitool mc info` when a local
# IPMI (KCS) device node exists under HPS_DEV (read-only queries), and the DMI
# types 38 (IPMI device) and 42 (management controller host interface, i.e. a
# Redfish host interface) from $HPS_SYS/firmware/dmi/entries. The controller maps
# this, with dmi.sys_vendor and dmi.product_name, to a BMC driver
# (lib/bmc/drivers.map).
#
# Hidden drives: the drives a storage controller holds and does not present to the OS as
# a disk. The audit keeps the evidence under hidden_sources (collect_hidden_sources): the
# controller driver's device lines of the whole boot, smartctl --scan and read-only
# -d cciss,N / -d megaraid,N -i queries (vendor, model, size and transport only: no serial
# number, WWN, revision or SMART data is kept), SAS end devices without a SCSI target and
# SES enclosure slots without a device. The IPS merges them into the key hidden_drives.
# HPS_HIDDEN_PD_MAX (default 31) bounds the drive index asked behind a controller.
# HPS_SMARTCTL (default smartctl) names the tool, for tests.
# HPS_SMARTCTL_TIMEOUT (default 10) bounds each smartctl call in seconds (timeout, coreutils).

set -euo pipefail

: "${HPS_CMDLINE:=/proc/cmdline}"
: "${HPS_SYS:=/sys}"
: "${HPS_PROC:=/proc}"
: "${HPS_CONSOLES:=/dev/console /dev/tty0 /dev/ttyS0}"
: "${HPS_AUDIT_OUT:=/run/hps/audit.json}"
: "${HPS_AUDIT_TRIM_BYTES:=204800}"
: "${HPS_DMESG_LINES:=2000}"
: "${HPS_DEV:=/dev}"
: "${HPS_REBOOT_CMD:=systemctl reboot}"
: "${HPS_REBOOT_DELAY:=5}"

WORK="/tmp/hps-audit-$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

log() {
  printf '[hps-audit] %s\n' "$*" >&2
}

# capture <name> <command...>: log the command, run it, keep stdout in
# $WORK/<name>; a failing command leaves an empty file (partial output is not
# trusted) and is logged, never fatal: an audit with gaps is still an audit.
capture() {
  local name="$1"
  shift
  log "+ $*"
  set +e
  "$@" > "$WORK/$name" 2>> "$WORK/$name.err"
  local rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    log "  rc=$rc (continuing; output discarded)"
    : > "$WORK/$name"
    printf '%s\n' "$rc" > "$WORK/$name.rc"
  fi
}

# json_or_null <file>: the file's content if it parses as JSON, else null.
json_or_null() {
  local file="$1"
  if [[ -s "$file" ]] && jq -e . "$file" > /dev/null 2>&1; then
    cat "$file"
  else
    printf 'null\n'
  fi
}

cmdline_value() {
  local key="$1"
  local word
  for word in $(cat "$HPS_CMDLINE"); do
    if [[ "$word" == "$key="* ]]; then
      printf '%s\n' "${word#"$key"=}"
      return 0
    fi
  done
  return 1
}

discover_ips() {
  if [[ -n "${HPS_IPS:-}" ]]; then
    printf '%s\n' "$HPS_IPS"
    return 0
  fi
  if cmdline_value hps.ips; then
    return 0
  fi
  log "+ ip -j route (hps.ips absent from the command line; using the default gateway)"
  ip -j route | jq -r '[.[] | select(.dst == "default")][0].gateway // empty'
}

# read_sys <path>: file content or empty, one line, never fatal.
read_sys() {
  local path="$1"
  if [[ -r "$path" ]]; then
    tr -d '\n' < "$path"
  fi
}

collect_dmi() {
  local base="$HPS_SYS/class/dmi/id"
  jq -n \
    --arg sys_vendor "$(read_sys "$base/sys_vendor")" \
    --arg product_name "$(read_sys "$base/product_name")" \
    --arg product_serial "$(read_sys "$base/product_serial")" \
    --arg board_name "$(read_sys "$base/board_name")" \
    --arg bios_version "$(read_sys "$base/bios_version")" \
    '$ARGS.named' > "$WORK/dmi.json"
}

# ipmi_device_present: a local IPMI interface node exists (needs ipmi_si and
# ipmi_devintf loaded; hps-audit.nix loads them).
ipmi_device_present() {
  local n
  for n in "$HPS_DEV/ipmi0" "$HPS_DEV/ipmi/0" "$HPS_DEV/ipmidev/0"; do
    [[ -e "$n" ]] && return 0
  done
  return 1
}

# dmi_entry_count <type>: number of DMI entries of that type (0 when none).
dmi_entry_count() {
  local type="$1" n=0 e
  for e in "$HPS_SYS/firmware/dmi/entries/$type-"*; do
    [[ -e "$e" ]] && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# collect_bmc: bmc.json {ipmi_device, lan:{mac,ip_source,ip}, mc:{manufacturer_id,
# product_id, firmware}, dmi38, dmi42}. The ipmitool calls only read.
collect_bmc() {
  local present=false
  if ipmi_device_present; then
    present=true
    capture bmc-lan ipmitool lan print
    capture bmc-mc ipmitool mc info
  else
    log "no local IPMI device node; skipping ipmitool"
    : > "$WORK/bmc-lan"
    : > "$WORK/bmc-mc"
  fi
  jq -n \
    --argjson present "$present" \
    --rawfile lan "$WORK/bmc-lan" \
    --rawfile mc "$WORK/bmc-mc" \
    --argjson dmi38 "$(dmi_entry_count 38)" \
    --argjson dmi42 "$(dmi_entry_count 42)" \
    'def val($txt; $k): ($txt | split("\n") | map(select(test("^" + $k + "\\s*:"))) | .[0] // "" | sub("^[^:]*:\\s*"; "") | sub("\\s+$"; ""));
     {
       ipmi_device: $present,
       lan: { mac: val($lan; "MAC Address"), ip_source: val($lan; "IP Address Source"), ip: val($lan; "IP Address") },
       mc: { manufacturer_id: (val($mc; "Manufacturer ID")), product_id: (val($mc; "Product ID") | sub("\\s.*$"; "")), firmware: val($mc; "Firmware Revision") },
       dmi38: $dmi38,
       dmi42: $dmi42
     }' > "$WORK/bmc.json"
}

collect_memory() {
  log "+ awk on $HPS_PROC/meminfo"
  awk '/^(MemTotal|MemFree|MemAvailable|SwapTotal|HugePages_Total|Hugepagesize):/ {
         gsub(":", "", $1); printf "%s%s\"%s\":%s", sep, "", $1, $2; sep="," }
       BEGIN { printf "{" } END { printf "}\n" }' "$HPS_PROC/meminfo" > "$WORK/meminfo.json"
}

# read_attr <path>: file content, trailing blanks trimmed (SCSI vendor/model
# are space padded), empty if unreadable. Never fatal.
read_attr() {
  local path="$1" v=""
  if [[ -r "$path" ]]; then
    v=$(tr -d '\n' < "$path" 2>/dev/null || true)
  fi
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

# Every SCSI host, whatever attributes it has: proc_name (driver), and when
# the driver provides them hba_mode_enabled (hpsa: 1 = HBA, 0 = RAID),
# transport_mode, firmware_revision. A missing attribute is left out of that
# host's object; the host is never skipped.
collect_scsi_hosts() {
  local host
  log "+ reading $HPS_SYS/class/scsi_host/*/{proc_name,hba_mode_enabled,transport_mode,firmware_revision}"
  : > "$WORK/hosts.ndjson"
  for host in "$HPS_SYS"/class/scsi_host/*; do
    [[ -d "$host" ]] || continue
    jq -nc \
      --arg host "$(basename "$host")" \
      --arg driver "$(read_attr "$host/proc_name")" \
      --arg hba "$(read_attr "$host/hba_mode_enabled")" \
      --arg transport_mode "$(read_attr "$host/transport_mode")" \
      --arg firmware_revision "$(read_attr "$host/firmware_revision")" \
      '{host: $host}
       + (if $driver != "" then {driver: $driver} else {} end)
       + (if $hba != "" then {hba_mode_enabled: ($hba | tonumber? // $hba)} else {} end)
       + (if $transport_mode != "" then {transport_mode: $transport_mode} else {} end)
       + (if $firmware_revision != "" then {firmware_revision: $firmware_revision} else {} end)' \
      >> "$WORK/hosts.ndjson"
  done
  jq -s '.' "$WORK/hosts.ndjson" > "$WORK/hosts.json"
}

# Every SCSI device (the layer that names a drive the controller exposes, with
# or without a block device): vendor, model, state, type.
collect_scsi_devices() {
  local dev
  log "+ reading $HPS_SYS/class/scsi_device/*/device/{vendor,model,state,type}"
  : > "$WORK/scsidev.ndjson"
  for dev in "$HPS_SYS"/class/scsi_device/*; do
    [[ -d "$dev" ]] || continue
    jq -nc \
      --arg id "$(basename "$dev")" \
      --arg vendor "$(read_attr "$dev/device/vendor")" \
      --arg model "$(read_attr "$dev/device/model")" \
      --arg state "$(read_attr "$dev/device/state")" \
      --arg type "$(read_attr "$dev/device/type")" \
      '{id: $id}
       + (if $vendor != "" then {vendor: $vendor} else {} end)
       + (if $model != "" then {model: $model} else {} end)
       + (if $state != "" then {state: $state} else {} end)
       + (if $type != "" then {type: $type} else {} end)' \
      >> "$WORK/scsidev.ndjson"
  done
  jq -s '.' "$WORK/scsidev.ndjson" > "$WORK/scsidev.json"
}

# Driver binding: the directory listing of /sys/bus/pci/drivers/<driver>/ for
# the Smart Array drivers; PCI addresses in it are the bound controllers. null
# when the driver is not loaded.
collect_pci_drivers() {
  local drv dir
  log "+ ls $HPS_SYS/bus/pci/drivers/{hpsa,smartpqi}/"
  : > "$WORK/pcidrv.ndjson"
  for drv in hpsa smartpqi; do
    dir="$HPS_SYS/bus/pci/drivers/$drv"
    if [[ -d "$dir" ]]; then
      ls -1 "$dir" > "$WORK/pcidrv.list" 2>/dev/null || : > "$WORK/pcidrv.list"
      jq -nc --arg drv "$drv" --rawfile list "$WORK/pcidrv.list" \
        '{($drv): ($list | split("\n") | map(select(length > 0)))}' >> "$WORK/pcidrv.ndjson"
    else
      jq -nc --arg drv "$drv" '{($drv): null}' >> "$WORK/pcidrv.ndjson"
    fi
  done
  jq -s 'add' "$WORK/pcidrv.ndjson" > "$WORK/pcidrv.json"
}

# Every network interface the kernel lists (not lo), with what tells a real
# device from a virtual one (IPS-15): `physical` is true when the interface has
# a device link (a PCI/USB/virtio bus device; veth, bridge, bond, vlan, tap and
# dummy interfaces have none), driver is the bound kernel driver, speed is Mb/s
# (null when the link is down), perm_mac the permanent address when the kernel
# reports one that differs from the current address. The IPS builds the host's
# MAC list from this (host_audit_macs).
collect_nics() {
  local ifc name addr drv speed
  log "+ reading $HPS_SYS/class/net/*/{address,speed,device/driver}"
  : > "$WORK/nics.ndjson"
  for ifc in "$HPS_SYS"/class/net/*; do
    [[ -e "$ifc" ]] || continue
    name=$(basename "$ifc")
    [[ "$name" == "lo" ]] && continue
    addr=$(read_attr "$ifc/address")
    drv=""
    if [[ -e "$ifc/device/driver" ]]; then
      drv=$(basename "$(readlink -f "$ifc/device/driver" 2> /dev/null || true)")
    fi
    speed=$(read_attr "$ifc/speed")
    jq -nc \
      --arg ifname "$name" \
      --arg mac "$addr" \
      --argjson physical "$([[ -e "$ifc/device" ]] && echo true || echo false)" \
      --arg driver "$drv" \
      --arg speed "$speed" \
      '{ifname: $ifname, mac: $mac, physical: $physical,
        driver: (if $driver != "" then $driver else null end),
        speed: ((try ($speed | tonumber) catch null) as $s | if $s != null and $s > 0 then $s else null end)}' \
      >> "$WORK/nics.ndjson"
  done
  jq -s '.' "$WORK/nics.ndjson" > "$WORK/nics.json"
}

collect_proc_scsi() {
  log "+ cat $HPS_PROC/scsi/scsi"
  if [[ -r "$HPS_PROC/scsi/scsi" ]]; then
    cat "$HPS_PROC/scsi/scsi" > "$WORK/procscsi" 2>/dev/null || : > "$WORK/procscsi"
  else
    : > "$WORK/procscsi"
  fi
}

# The kernel log: dmesg --json when the installed dmesg has it, else plain
# text; kept as one line per message, newest HPS_DMESG_LINES only. This is how
# a drive the OS cannot see gets explained (hpsa logs what it masks/skips).
collect_dmesg() {
  capture dmesg-json dmesg --json
  if [[ ! -f "$WORK/dmesg-json.rc" ]] && jq -e '.dmesg | type == "array"' "$WORK/dmesg-json" > /dev/null 2>&1; then
    jq -r '.dmesg[] | "[\(.time // 0)] \(.msg)"' "$WORK/dmesg-json" > "$WORK/dmesg-all"
  else
    capture dmesg-text dmesg
    cp "$WORK/dmesg-text" "$WORK/dmesg-all"
  fi
  # every device line of the controller driver, kept whole before the log is cut to its newest lines
  # (hpsa logs them in the first seconds of the boot; hidden_sources.kernel_lines)
  grep -E 'hpsa [^ ]+: scsi [0-9]+:[0-9]+:[0-9]+:[0-9]+: (added|removed|masked)' "$WORK/dmesg-all" > "$WORK/kernel-lines.all" || true
  tail -n 500 "$WORK/kernel-lines.all" | jq -R -s 'split("\n") | map(select(length > 0))' > "$WORK/kernel-lines.json"
  tail -n "$HPS_DMESG_LINES" "$WORK/dmesg-all" > "$WORK/dmesg.lines"
  rm -f "$WORK/dmesg-json" "$WORK/dmesg-text" "$WORK/dmesg-all"
}

# ---- drives a controller holds and does not present to the OS (hidden_sources) ----
#
# Presence and visibility only. The node keeps, for such a drive, no serial number,
# WWN, firmware revision, SMART data or capability: smartctl is asked for -i (the
# identity page) alone and only vendor, model, size and transport are copied out of
# it by an allowlist (hidden_identity). Nothing here writes to a drive or a
# controller or changes a mode. The IPS merges these sources with the kernel
# messages into the audit key hidden_drives (HPS::HiddenDrives, bin/hps-audit-hidden).
# A source that is absent or fails is recorded with its reason and never fails the
# audit. HPS_HIDDEN_PD_MAX (default 31) is the highest drive index tried behind a
# controller; the scan stops early after a run of indexes that answer nothing.
: "${HPS_HIDDEN_PD_MAX:=31}"
: "${HPS_SMARTCTL:=smartctl}"
: "${HPS_SMARTCTL_TIMEOUT:=10}"

# hidden_source_json <status> <reason> <field> <list file>: the object of a source:
# its status, the reason it is not available (or a note), and the list under <field>.
hidden_source_json() {
  local status="$1" reason="$2" field="$3" list="$4"
  jq -n --arg status "$status" --arg reason "$reason" --arg field "$field" --slurpfile list "$list" \
    '{status: $status} + (if $reason != "" then {reason: $reason} else {} end) + {($field): $list[0]}'
}

# hidden_identity <smartctl -i text file>: {vendor, model, size_bytes, transport} and
# nothing else. Revision, serial number, logical unit id/WWN and the rest of the
# page are not copied.
hidden_identity() {
  local file="$1"
  jq -nc --rawfile txt "$file" '
    def fld($re): ($txt | split("\n") | map(select(test($re))) | .[0] // "" | sub("^[^:]*:[ \\t]*"; "") | sub("[ \\t]+$"; ""));
    fld("^Vendor:") as $v
    | fld("^Product:") as $p
    | fld("^Device Model:") as $dm
    | (fld("^User Capacity:") | (capture("^(?<n>[0-9][0-9,]*) bytes") // {n: ""}) | .n | gsub(","; "")) as $cap
    | (fld("^Transport protocol:") | sub(" .*$"; "")) as $tp
    | {vendor: (if $v != "" then $v elif $dm != "" then "ATA" else "" end),
       model: (if $p != "" then $p else $dm end),
       size_bytes: (if $cap == "" then null else ($cap | tonumber) end),
       transport: (if ($txt | test("(^|\n)SATA Version is:")) then "SATA" else $tp end)}'
}

# host_pci <host number>: the PCI address the SCSI host sits on ("" if the tree does not say).
host_pci() {
  local p
  p=$(readlink -f "$HPS_SYS/class/scsi_host/host$1" 2> /dev/null || true)
  if [[ "$p" =~ .*/([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])/host ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

# host_ctl_device <host number>: a device node on that host smartctl can address the
# controller through: its scsi_generic node, else a block device ("" when none).
host_ctl_device() {
  local h="$1" d n
  for d in "$HPS_SYS"/class/scsi_device/"$h":*; do
    [[ -d "$d" ]] || continue
    for n in "$d"/device/scsi_generic/*; do
      [[ -e "$n" ]] && { printf '%s/%s' "$HPS_DEV" "$(basename "$n")"; return 0; }
    done
  done
  for d in "$HPS_SYS"/class/scsi_device/"$h":*; do
    [[ -d "$d" ]] || continue
    for n in "$d"/device/block/*; do
      [[ -e "$n" ]] && { printf '%s/%s' "$HPS_DEV" "$(basename "$n")"; return 0; }
    done
  done
  return 0
}

# smartctl_targets: lines "<device> <cciss|megaraid> <driver> <host> <index|*>" to ask.
# From smartctl --scan (lines naming -d cciss,N or -d megaraid,N), and from every SCSI
# host of a controller driver (index * = every index up to HPS_HIDDEN_PD_MAX).
smartctl_targets() {
  local line dev kind idx host drv dd scankinds=" "
  : > "$WORK/sm-targets"
  while IFS= read -r line; do
    if [[ "$line" =~ ^([^[:space:]]+)[[:space:]]+-d[[:space:]]+(cciss|megaraid),([0-9]+) ]]; then
      dev="${BASH_REMATCH[1]}"
      kind="${BASH_REMATCH[2]}"
      idx="${BASH_REMATCH[3]}"
      printf '%s %s %s %s %s\n' "$dev" "$kind" "scan" "-" "$idx" >> "$WORK/sm-targets"
      case "$scankinds" in *" $kind "*) ;; *) scankinds="$scankinds$kind " ;; esac
    fi
  done < "$WORK/sm-scan"
  for host in "$HPS_SYS"/class/scsi_host/host*; do
    [[ -d "$host" ]] || continue
    drv=$(read_attr "$host/proc_name")
    kind=""
    case "$drv" in
      hpsa | smartpqi) kind=cciss ;;
      megaraid_sas) kind=megaraid ;;
    esac
    [[ -n "$kind" ]] || continue
    case "$scankinds" in *" $kind "*) continue ;; esac
    idx="${host##*/host}"
    dd=$(host_ctl_device "$idx")
    [[ -n "$dd" ]] || continue
    printf '%s %s %s %s %s\n' "$dd" "$kind" "$drv" "$idx" "*" >> "$WORK/sm-targets"
  done
}

# smartctl_ask <device> <kind> <index>: one read-only identity query; 0 and the
# record on stdout when the drive answered.
smartctl_ask() {
  local dev="$1" kind="$2" idx="$3"
  log "+ $HPS_SMARTCTL -d $kind,$idx -i $dev"
  local rc=0
  timeout "$HPS_SMARTCTL_TIMEOUT" "$HPS_SMARTCTL" -d "$kind,$idx" -i "$dev" > "$WORK/sm-id.txt" 2> /dev/null || rc=$?
  if [[ "$rc" -eq 124 ]]; then
    log "  smartctl -d $kind,$idx timed out after ${HPS_SMARTCTL_TIMEOUT}s"
    printf 'x\n' >> "$WORK/sm-timeouts"
    return 1
  fi
  grep -Eq '^(Product|Device Model):' "$WORK/sm-id.txt" || return 1
  hidden_identity "$WORK/sm-id.txt"
}

collect_hidden_smartctl() {
  local line dev kind drv host idx i misses hits pci status reason rec t0 n gave_up=0
  : > "$WORK/hs-sm.ndjson"
  : > "$WORK/sm-timeouts"
  : > "$WORK/sm-scan"
  status="ok"
  reason=""
  if ! command -v "$HPS_SMARTCTL" > /dev/null 2>&1; then
    status="not available"
    reason="smartctl is not installed"
  else
    log "+ $HPS_SMARTCTL --scan"
    local scanrc=0
    timeout "$HPS_SMARTCTL_TIMEOUT" "$HPS_SMARTCTL" --scan > "$WORK/sm-scan" 2> /dev/null || scanrc=$?
    if [[ "$scanrc" -ne 0 ]]; then
      : > "$WORK/sm-scan"
      reason="smartctl --scan failed (the controllers are still tried by their drivers)"
      if [[ "$scanrc" -eq 124 ]]; then
        printf 'x\n' >> "$WORK/sm-timeouts"
        reason="smartctl --scan timed out after ${HPS_SMARTCTL_TIMEOUT}s (the controllers are still tried by their drivers)"
      fi
    fi
    smartctl_targets
    if [[ ! -s "$WORK/sm-targets" ]]; then
      reason="no controller it can ask"
    fi
    while read -r dev kind drv host idx; do
      [[ -n "$dev" ]] || continue
      pci=""
      if [[ "$host" == "-" ]]; then host=""; else pci=$(host_pci "$host"); fi
      if [[ "$drv" == "scan" ]]; then drv=""; fi
      if [[ "$idx" != "*" ]]; then
        if rec=$(smartctl_ask "$dev" "$kind" "$idx"); then
          jq -c --arg driver "$drv" --arg pci "$pci" --arg host "$host" --argjson index "$idx" \
            '. + {index: $index} + (if $driver != "" then {driver: $driver} else {} end) + (if $pci != "" then {pci: $pci} else {} end) + (if $host != "" then {host: $host} else {} end)' <<< "$rec" >> "$WORK/hs-sm.ndjson"
        fi
        continue
      fi
      misses=0
      hits=0
      t0=$(wc -l < "$WORK/sm-timeouts")
      for ((i = 0; i <= HPS_HIDDEN_PD_MAX; i++)); do
        if [[ $(($(wc -l < "$WORK/sm-timeouts") - t0)) -gt 3 ]]; then
          log "  $dev did not answer in time; not asking it again"
          gave_up=1
          break
        fi
        if rec=$(smartctl_ask "$dev" "$kind" "$i"); then
          hits=$((hits + 1))
          misses=0
          jq -c --arg driver "$drv" --arg pci "$pci" --arg host "$host" --argjson index "$i" \
            '. + {index: $index} + (if $driver != "" then {driver: $driver} else {} end) + (if $pci != "" then {pci: $pci} else {} end) + {host: $host}' <<< "$rec" >> "$WORK/hs-sm.ndjson"
        else
          misses=$((misses + 1))
          if [[ "$hits" -eq 0 && "$misses" -ge 8 ]] || [[ "$hits" -gt 0 && "$misses" -ge 4 ]]; then
            break
          fi
        fi
      done
      if [[ "$hits" -eq 0 && -z "$reason" ]]; then
        reason="$dev answered no -d $kind,N identity query"
      fi
    done < "$WORK/sm-targets"
    n=$(wc -l < "$WORK/sm-timeouts")
    if [[ "$gave_up" -eq 1 ]]; then
      status="not available"
      reason="the controller did not answer in time ($n smartctl calls timed out after ${HPS_SMARTCTL_TIMEOUT}s each)"
    elif [[ "$n" -gt 0 ]]; then
      reason="$n smartctl call(s) timed out after ${HPS_SMARTCTL_TIMEOUT}s each"
    fi
  fi
  # the same drive found twice (the scan and the sysfs walk): keep one
  jq -s 'unique_by([.driver // "", .index, .host // "", .pci // ""])' "$WORK/hs-sm.ndjson" > "$WORK/hs-sm.list"
  hidden_source_json "$status" "$reason" drives "$WORK/hs-sm.list" > "$WORK/hs-smartctl.json"
}

# SAS end devices the kernel knows and that have no SCSI target: a drive on a SAS
# controller that is not presented (a RAID member on mpt3sas, for example). Only the
# bay is read, never the SAS address.
collect_hidden_sysfs() {
  local ed name bay t has host
  : > "$WORK/hs-sysfs.ndjson"
  local status="ok" reason=""
  if [[ ! -d "$HPS_SYS/class/sas_end_device" ]]; then
    reason="the kernel exposes no SAS end devices (no SAS transport class on this host)"
  else
    log "+ reading $HPS_SYS/class/sas_end_device/*"
    for ed in "$HPS_SYS"/class/sas_end_device/*; do
      [[ -e "$ed" ]] || continue
      name=$(basename "$ed")
      has=0
      for t in "$ed"/device/target* "$ed"/target*; do
        [[ -e "$t" ]] && has=1
      done
      [[ "$has" -eq 0 ]] || continue
      bay=$(read_attr "$HPS_SYS/class/sas_device/$name/bay_identifier")
      host="${name#end_device-}"
      host="${host%%:*}"
      jq -nc --arg name "$name" --arg bay "$bay" --arg host "$host" \
        '{name: $name, host: $host} + (if $bay != "" then {bay: ($bay | tonumber? // $bay)} else {} end)' >> "$WORK/hs-sysfs.ndjson"
    done
  fi
  jq -s '.' "$WORK/hs-sysfs.ndjson" > "$WORK/hs-sysfs.list"
  hidden_source_json "$status" "$reason" drives "$WORK/hs-sysfs.list" > "$WORK/hs-sysfs.json"
}

# An SES enclosure the kernel exposes (class/enclosure): a slot that holds a drive
# (status other than not installed) and has no SCSI device linked is a drive that is
# there and not presented. The slot number is what it gives.
collect_hidden_ses() {
  local enc comp type st slot
  : > "$WORK/hs-ses.ndjson"
  local status="ok" reason=""
  if [[ ! -d "$HPS_SYS/class/enclosure" ]] || [[ -z "$(ls -A "$HPS_SYS/class/enclosure" 2> /dev/null)" ]]; then
    reason="no SES enclosure is exposed to the OS"
  else
    log "+ reading $HPS_SYS/class/enclosure/*/*/{type,status,slot,device}"
    for enc in "$HPS_SYS"/class/enclosure/*; do
      [[ -d "$enc" ]] || continue
      for comp in "$enc"/*/; do
        [[ -d "$comp" ]] || continue
        type=$(read_attr "${comp}type")
        [[ "$type" == "array device" || "$type" == "device" ]] || continue
        if [[ -e "${comp}device" || -L "${comp}device" ]]; then
          continue
        fi
        st=$(read_attr "${comp}status")
        case "${st,,}" in
          "" | "not installed" | "unsupported" | "unknown") continue ;;
        esac
        slot=$(read_attr "${comp}slot")
        jq -nc --arg enclosure "$(basename "$enc")" --arg slot "$slot" --arg status "$st" \
          '{enclosure: $enclosure, status: $status} + (if $slot != "" then {slot: ($slot | tonumber? // $slot)} else {} end)' >> "$WORK/hs-ses.ndjson"
      done
    done
  fi
  jq -s '.' "$WORK/hs-ses.ndjson" > "$WORK/hs-ses.list"
  hidden_source_json "$status" "$reason" slots "$WORK/hs-ses.list" > "$WORK/hs-ses.json"
}

collect_hidden_sources() {
  collect_hidden_smartctl
  collect_hidden_sysfs
  collect_hidden_ses
  jq -n --slurpfile smartctl "$WORK/hs-smartctl.json" --slurpfile sysfs "$WORK/hs-sysfs.json" \
    --slurpfile ses "$WORK/hs-ses.json" --slurpfile kl "$WORK/kernel-lines.json" \
    '{schema: 1, kernel_lines: $kl[0], smartctl: $smartctl[0], sysfs: $sysfs[0], ses: $ses[0]}' > "$WORK/hidden-sources.json"
}

# assemble <dmesg-line-count>: the audit JSON with the last N dmesg lines.
assemble() {
  local keep="$1"
  local raid_indicator
  # Any disk whose model says "LOGICAL VOLUME" is a Smart Array logical drive:
  # the controller is still in RAID mode for that disk.
  raid_indicator=$(json_or_null "$WORK/lsblk" \
    | jq '[.. | objects | .model? // empty | tostring] | any(test("LOGICAL VOLUME"))')
  tail -n "$keep" "$WORK/dmesg.lines" > "$WORK/dmesg.keep"
  jq -n \
    --arg schema "hps-audit/1" \
    --arg collected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg hostname "$(hostname 2>/dev/null || true)" \
    --slurpfile dmi "$WORK/dmi.json" \
    --slurpfile bmc "$WORK/bmc.json" \
    --argjson cpu "$(json_or_null "$WORK/lscpu")" \
    --slurpfile memory "$WORK/meminfo.json" \
    --rawfile numa "$WORK/numactl" \
    --rawfile pci "$WORK/lspci" \
    --slurpfile hosts "$WORK/hosts.json" \
    --slurpfile scsidev "$WORK/scsidev.json" \
    --slurpfile pcidrv "$WORK/pcidrv.json" \
    --rawfile proc_scsi "$WORK/procscsi" \
    --rawfile dmesg_text "$WORK/dmesg.keep" \
    --argjson dmesg_total "$(wc -l < "$WORK/dmesg.lines")" \
    --argjson raid "$raid_indicator" \
    --argjson block "$(json_or_null "$WORK/lsblk")" \
    --rawfile disk_by_id "$WORK/by-id" \
    --rawfile blkid "$WORK/blkid" \
    --rawfile zpool_import "$WORK/zpool" \
    --argjson link "$(json_or_null "$WORK/iplink")" \
    --argjson addr "$(json_or_null "$WORK/ipaddr")" \
    --slurpfile nics "$WORK/nics.json" \
    --slurpfile hidden_sources "$WORK/hidden-sources.json" \
    '($dmesg_text | split("\n") | map(select(length > 0))) as $dm
    | {
      schema: $schema,
      collected_at: $collected_at,
      hostname: $hostname,
      dmi: $dmi[0],
      bmc: $bmc[0],
      cpu: $cpu,
      memory: $memory[0],
      numa: $numa,
      pci: $pci,
      storage_controllers: {
        scsi_hosts: $hosts[0],
        pci_drivers: $pcidrv[0],
        raid_mode_indicator: $raid
      },
      scsi_devices: $scsidev[0],
      proc_scsi: $proc_scsi,
      dmesg: $dm,
      dmesg_trimmed: (($dm | length) < $dmesg_total),
      block: $block,
      disk_by_id: $disk_by_id,
      blkid: $blkid,
      zpool_import: $zpool_import,
      net: { link: $link, addr: $addr, nics: $nics[0] },
      hidden_sources: $hidden_sources[0]
    }' > "$HPS_AUDIT_OUT"
}

# assemble_capped: assemble with all kept dmesg lines, then halve them until
# the JSON fits HPS_AUDIT_TRIM_BYTES (the intake limit is 256 KiB).
assemble_capped() {
  local keep size
  keep=$(wc -l < "$WORK/dmesg.lines")
  assemble "$keep"
  size=$(wc -c < "$HPS_AUDIT_OUT")
  while [[ "$size" -gt "$HPS_AUDIT_TRIM_BYTES" && "$keep" -gt 0 ]]; do
    keep=$((keep / 2))
    log "audit JSON is $size bytes (> $HPS_AUDIT_TRIM_BYTES); keeping the last $keep dmesg lines"
    assemble "$keep"
    size=$(wc -c < "$HPS_AUDIT_OUT")
  done
}

post_audit() {
  local ips="$1"
  local url="http://${ips}/cgi-bin/boot_manager.sh?cmd=node_audit"
  log "+ curl POST $url"
  curl -fsS -X POST -H 'Content-Type: application/json' \
    --data-binary "@$HPS_AUDIT_OUT" "$url"
}

banner() {
  local status="$1"
  local ips="$2"
  local text con
  printf -v text '\n==================== HPS AUDIT ====================\n%s\nIPS: %s\nThis node is held for onboarding. Nothing was written to any disk.\nAfter a stored audit the node reboots and waits at iPXE for a role.\n===================================================\n' \
    "$status" "$ips"
  printf '%s' "$text"
  for con in $HPS_CONSOLES; do
    if [[ -w "$con" ]]; then
      printf '%s' "$text" > "$con" 2>/dev/null || true
    fi
  done
}

# reboot_after_audit: the audit is stored; reboot into the IPS hold loop unless
# the IPS asked for the node to stay up (hps.audit_reboot=0).
reboot_after_audit() {
  local flag=""
  local -a cmd
  flag=$(cmdline_value hps.audit_reboot || true)
  if [[ "$flag" == "0" ]]; then
    log "audit stored (HTTP 200); staying up (hps.audit_reboot=0)"
    return 0
  fi
  log "audit stored (HTTP 200); rebooting into the IPS hold loop"
  sleep "$HPS_REBOOT_DELAY"
  read -r -a cmd <<< "$HPS_REBOOT_CMD"
  if ! "${cmd[@]}"; then
    log "reboot command failed ($HPS_REBOOT_CMD); staying up"
  fi
}

main() {
  local ips status posted=0
  mkdir -p "$(dirname "$HPS_AUDIT_OUT")"
  ips=$(discover_ips || true)
  log "IPS: ${ips:-<none>}"

  collect_dmi
  collect_bmc
  capture lscpu lscpu -J
  collect_memory
  capture numactl numactl -H
  capture lspci lspci -k -mm
  collect_scsi_hosts
  collect_scsi_devices
  collect_pci_drivers
  collect_proc_scsi
  capture lsblk lsblk -O -J
  capture by-id ls -l /dev/disk/by-id
  capture blkid blkid
  capture zpool zpool import
  capture iplink ip -j link
  capture ipaddr ip -j addr
  collect_nics
  collect_dmesg
  collect_hidden_sources

  assemble_capped
  log "audit JSON: $HPS_AUDIT_OUT ($(wc -c < "$HPS_AUDIT_OUT") bytes)"

  if [[ -z "$ips" ]]; then
    status="NOT SENT: no IPS address (hps.ips= missing and no default gateway)"
  elif post_audit "$ips"; then
    status="Audit sent to the IPS."
    posted=1
  else
    status="SEND FAILED: the IPS did not accept the audit (see journal)."
  fi
  banner "$status" "${ips:-unknown}"
  if [[ "$posted" == 1 ]]; then
    reboot_after_audit
  fi
  return 0
}

main "$@"
