#!/usr/bin/env bats
#
# storage-controller (node script): show, and release of two named drives, with a fake
# ssacli. No byte of HPE's package is used: the fake prints hand-written text in the
# layout of the tool's documented output (scripts/tests/data/storage-controller/).
# Every refusal is tried in both directions: refused with the drives as they are, and
# let through (a dry-run plan) once the one thing that makes it refuse is put right.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-530.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  S="$ROOT/node-manager/nixos-26/scripts/storage-controller"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/proc" "$TEST_DIR/sys/class/scsi_host/host0" "$TEST_DIR/sys/class/scsi_host/host1"
  : > "$TEST_DIR/proc/mounts"
  : > "$TEST_DIR/cmds"
  echo hpsa > "$TEST_DIR/sys/class/scsi_host/host0/proc_name"
  echo ahci > "$TEST_DIR/sys/class/scsi_host/host1/proc_name"
  : > "$TEST_DIR/sys/class/scsi_host/host0/scan"
  : > "$TEST_DIR/sys/class/scsi_host/host1/scan"
  # the fake ssacli: records its arguments, answers the two reads from files, exits 0 for
  # anything else (or 1 when FAKE_FAIL names the command)
  cat > "$TEST_DIR/ssacli" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/cmds"
case "$*" in
  "ctrl all show config detail")
    if [[ -n "${FAKE_NOCTRL:-}" ]]; then echo "Error: No controllers detected" >&2; exit "${FAKE_NOCTRL}"; fi
    if [[ -n "${FAKE_CONFIG_RC:-}" ]]; then echo "Serial Number: CFGFAILSN0011"; echo "config failed" >&2; echo "Serial Number: CFGERRSN0022" >&2; exit "$FAKE_CONFIG_RC"; fi
    grep -v '^#' "$TEST_DIR/config" ;;
  "ctrl all show status")
    if [[ -n "${FAKE_STATUS_RC:-}" ]]; then echo "Serial Number: STATOUTSN33"; echo "partial status output"; echo "Serial Number: STATERRSN44" >&2; echo "status exploded" >&2; exit "$FAKE_STATUS_RC"; fi
    cat "$TEST_DIR/status" ;;
  help\ *)
    echo "help text for ${*:2}"; echo "Serial Number: HELPSN55"
    [[ -z "${FAKE_HELP_RC:-}" ]] || { echo "help failed" >&2; exit "$FAKE_HELP_RC"; }
    exit 0 ;;
  *) [[ -n "${FAKE_FAIL:-}" && "$*" == *"$FAKE_FAIL"* ]] && { echo "Error: fake failure" >&2; exit 1; }; exit 0 ;;
esac
EOT
  chmod +x "$TEST_DIR/ssacli"
  cat > "$TEST_DIR/bin/lsblk" <<'EOT'
#!/bin/bash
if [[ "$*" == *"-nlo FSTYPE,MOUNTPOINTS"* ]]; then
  [[ -f "$TEST_DIR/lsblk-fs" ]] && cat "$TEST_DIR/lsblk-fs"
  exit 0
fi
echo "NAME SIZE TYPE MODEL"
echo "sda 279.4G disk LOGICAL-VOLUME"
EOT
  chmod +x "$TEST_DIR/bin/lsblk"
  cat > "$TEST_DIR/bin/zpool" <<'EOT'
#!/bin/bash
[[ -f "$TEST_DIR/zpool-status" ]] && cat "$TEST_DIR/zpool-status"
exit 0
EOT
  chmod +x "$TEST_DIR/bin/zpool"
  printf 'Smart Array P440ar in Slot 0 (Embedded)\n   Controller Status: OK\n   Cache Status: OK\n' > "$TEST_DIR/status"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_SSACLI_BIN="$TEST_DIR/ssacli" HPS_SSACLI_LOADER=none HPS_PROC="$TEST_DIR/proc" HPS_SYS="$TEST_DIR/sys"
  export HPS_RUN_ROOT="$TEST_DIR/root"
  # the sg module is there, with a node, unless a test says otherwise; modprobe is a fake that records its calls
  export HPS_DEV="$TEST_DIR/dev"
  mkdir -p "$TEST_DIR/dev" "$TEST_DIR/sys/module/sg"
  : > "$TEST_DIR/dev/sg0"
  : > "$TEST_DIR/modprobes"
  export HPS_SG_WAIT=0
  cat > "$TEST_DIR/bin/modprobe" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/modprobes"
if [[ -n "${FAKE_MODPROBE_FAIL:-}" ]]; then echo "modprobe: FATAL: Module sg not found in directory /lib/modules/6.12.1" >&2; exit 1; fi
mkdir -p "$HPS_SYS/module/sg"
: > "$HPS_DEV/sg0"
EOT
  chmod +x "$TEST_DIR/bin/modprobe"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# cfg <mode> <body>: write the controller text the fake answers with.
cfg() {
  {
    printf 'Smart Array P440ar in Slot 0 (Embedded)\n   Slot: 0\n   Serial Number: PDNNF0ARH1X2Y3\n'
    [[ "$1" == - ]] || printf '   Controller Mode: %s\n' "$1"
    printf '%s\n' "$2"
  } > "$TEST_DIR/config"
}

pd() { # pd <addr> <status> [array extras...]
  printf '      physicaldrive %s\n         Status: %s\n         Serial Number: SN%s\n         WWID: 5000C500%s\n' "$1" "$2" "${1//[^0-9A-Z]/}" "${1//[^0-9A-Z]/}00FF00"
}

ld() { # ld <id> <disk> <mounts> [boot]
  printf '      Logical Drive: %s\n         Status: OK\n         Unique Identifier: 600508B1001C%s0000000000000000\n         Disk Name: %s\n         Mount Points: %s\n' "$1" "$1" "$2" "$3"
  [[ -z "${4:-}" ]] || printf '         Boot Volume: %s\n' "$4"
}

# the usual: array A is a RAID 1 logical drive on 1I:1:1 and 1I:1:2, controller in RAID mode
raid1() {
  cfg "${1:-RAID}" "   Array: A
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)
$(ld 1 /dev/sdb None "${2:-}")"
}

unassigned2() { # unassigned2 <mode> [status of the first]
  cfg "$1" "   unassigned
$(pd 1I:1:1 "${2:-OK}")
$(pd 1I:1:2 OK)"
}

rel() { run bash "$S" release --slot 0 --drives "${1:-1I:1:1,1I:1:2}" --confirm-drives "${2:-1I:1:2,1I:1:1}" "${@:3}"; }

changes() { grep -v -e '^ctrl all show' "$TEST_DIR/cmds" || true; }

# --- show

@test "show: the two reads, serial numbers and WWIDs filtered to -, the last line says ok" {
  cp "$ROOT/scripts/tests/data/storage-controller/config-detail-sample.txt" "$TEST_DIR/config"
  run bash "$S" show --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[-1]}" = "CONTROLLER-SHOW ok" ]
  [[ "$output" == *"=== ctrl all show config detail ==="* ]]
  [[ "$output" == *"=== ctrl all show status ==="* ]]
  [[ "$output" == *"Serial Number: -"* ]]
  [[ "$output" == *"WWID: -"* ]]
  [[ "$output" == *"Unique Identifier: -"* ]]
  [[ "$output" == *"Model: HP EG0300FBVFL"* ]]
  [[ "$output" == *"physicaldrive 1I:1:3"* ]]
  for s in PDNNF0ARH1X2Y3 S0K1AAAA0000BBBB S0K1CCCC1111DDDD S0K1EEEE2222FFFF 5000C50012345678 5000C500ABCDEF01 5000C500FEDCBA98 600508B1001C0123456789ABCDEF0001; do
    [[ "$output" != *"$s"* ]] || { echo "leaked: $s"; false; }
  done
  [ "$(cat "$TEST_DIR/cmds")" = $'ctrl all show config detail\nctrl all show status' ]
}

@test "show: a serial number under a key the filter does not know is still caught by its shape" {
  cfg RAID "   Array: A
      Expander Thing: 5000C50012345678ABCD
      Note: plain text"
  run bash "$S" show --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 0 ]
  [[ "$output" != *"5000C50012345678ABCD"* ]]
  [[ "$output" == *"Note: plain text"* ]]
}

@test "show: takes no release arguments, and a call without a checksum is refused" {
  run bash "$S" show --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})" --slot 0
  [ "$status" -eq 2 ]
  unset HPS_SSACLI_BIN
  run bash "$S" show --tool-url http://ips/vendor/hpe/x.deb
  [ "$status" -eq 2 ]
}

# --- release: the starting states

@test "release, drives in a RAID logical drive: dry run prints the delete, changes nothing" {
  raid1
  rel
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"starting state: raid-ld"* ]]
  [[ "$output" == *"COMMAND 1: ssacli ctrl slot=0 logicaldrive 1 delete forced"* ]]
  [[ "$output" == *"COMMAND 2: ssacli ctrl slot=0 create type=ld drives=1I:1:1 raid=0 arrayaccelerator=disable"* ]]
  [[ "$output" == *"to confirm on the node with"* ]]
  [[ "$output" == *"Dry run: nothing was changed"* ]]
  [ "${lines[-1]}" = "RELEASE dry-run slot=0 drives=1I:1:1,1I:1:2 start=raid-ld" ]
  [ -z "$(changes)" ]
  [ ! -s "$TEST_DIR/sys/class/scsi_host/host0/scan" ]
}

@test "release, RAID logical drive, controller in HBA mode: only the delete" {
  raid1 HBA
  rel
  [ "$status" -eq 0 ]
  [[ "$output" == *"COMMAND 1: ssacli ctrl slot=0 logicaldrive 1 delete forced"* ]]
  [[ "$output" != *"COMMAND 2"* ]]
}

@test "release --apply, RAID logical drive: runs the commands in order, rescans the hpsa host only, lists the disks" {
  raid1
  rel 1I:1:1,1I:1:2 1I:1:1,1I:1:2 --apply
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(changes)" = $'ctrl slot=0 logicaldrive 1 delete forced\nctrl slot=0 create type=ld drives=1I:1:1 raid=0 arrayaccelerator=disable\nctrl slot=0 create type=ld drives=1I:1:2 raid=0 arrayaccelerator=disable' ]
  [ "$(cat "$TEST_DIR/sys/class/scsi_host/host0/scan")" = "- - -" ]
  [ ! -s "$TEST_DIR/sys/class/scsi_host/host1/scan" ]
  [[ "$output" == *"=== disks the OS sees ==="* ]]
  [[ "$output" == *"sda 279.4G disk"* ]]
  [ "${lines[-1]}" = "RELEASE applied slot=0 drives=1I:1:1,1I:1:2 start=raid-ld" ]
}

@test "release --apply: a failing command stops the run, the later commands are not sent" {
  raid1
  FAKE_FAIL="delete" rel 1I:1:1,1I:1:2 1I:1:1,1I:1:2 --apply
  [ "$status" -eq 1 ]
  [ "$(changes)" = "ctrl slot=0 logicaldrive 1 delete forced" ]
  [ ! -s "$TEST_DIR/sys/class/scsi_host/host0/scan" ]
}

@test "release, drives unassigned in a controller that hides them: one RAID 0 volume each, the narrowest, no delete" {
  unassigned2 RAID
  rel
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"starting state: unassigned"* ]]
  [[ "$output" == *"COMMAND 1: ssacli ctrl slot=0 create type=ld drives=1I:1:1 raid=0 arrayaccelerator=disable"* ]]
  [[ "$output" == *"COMMAND 2: ssacli ctrl slot=0 create type=ld drives=1I:1:2 raid=0 arrayaccelerator=disable"* ]]
  [[ "$output" != *"delete"* ]]
  [[ "$output" != *"hbamode"* && "$output" != *"portmode"* ]]
  [ -z "$(changes)" ]
}

@test "release, drives unassigned in a controller that shows them (HBA or mixed): nothing to run" {
  local m
  for m in HBA Mixed; do
    unassigned2 "$m"
    rel
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == *"No command is needed"* ]]
    [[ "$output" != *"COMMAND"* ]]
  done
  [ -z "$(changes)" ]
}

@test "release reads the mode from 'HBA Mode Enabled' when there is no Controller Mode line" {
  cfg - "   HBA Mode Enabled: True
   unassigned
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)"
  rel
  [ "$status" -eq 0 ]
  [[ "$output" == *"No command is needed"* ]]
}

# --- release: every refusal, both directions

@test "refused: a drive that is failed" {
  unassigned2 RAID Failed
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:1 has status 'Failed'"* ]]
  unassigned2 RAID OK
  rel
  [ "$status" -eq 0 ]
}

@test "refused: a drive that is rebuilding or in predictive failure is not OK either" {
  unassigned2 RAID "Predictive Failure"
  rel
  [ "$status" -eq 3 ]
}

@test "refused: a logical drive that holds a drive not named" {
  cfg RAID "   Array: A
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)
$(pd 1I:1:3 OK)
$(ld 1 /dev/sdb None)"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"array A holds 3 drives"* ]]
  [ -z "$(changes)" ]
  rel 1I:1:1,1I:1:3 1I:1:1,1I:1:3
  [ "$status" -eq 3 ]
}

@test "refused: an array with a second logical drive" {
  cfg RAID "   Array: A
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)
$(ld 1 /dev/sdb None)
$(ld 2 /dev/sdc None)"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"2 logical drives"* ]]
}

@test "refused: the two drives in different states, or one on another slot" {
  cfg RAID "   Array: A
$(pd 1I:1:1 OK)
$(ld 1 /dev/sdb None)
   unassigned
$(pd 1I:1:2 OK)"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"not in the same state"* ]]
  unassigned2 RAID
  rel 1I:1:1,1I:1:9 1I:1:1,1I:1:9
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:9 is not on the controller in slot 0"* ]]
  run bash "$S" release --slot 4 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"no controller in slot 4"* ]]
}

@test "refused: the logical drive is a boot volume of the controller" {
  raid1 RAID Primary
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"boot volume"* ]]
  raid1 RAID None
  rel
  [ "$status" -eq 0 ]
}

@test "refused: the node booted from it or uses it (a mounted filesystem on the disk or a partition)" {
  raid1
  printf '/dev/sdb2 / ext4 rw 0 0\n' > "$TEST_DIR/proc/mounts"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"has a mounted filesystem (/)"* ]]
  printf '/dev/sdb1 /boot/efi vfat rw 0 0\n/dev/sdbb /x ext4 rw 0 0\n' > "$TEST_DIR/proc/mounts"
  rel
  [ "$status" -eq 3 ]
  # another disk, and a name that only starts like it, are not it
  printf '/dev/sdc1 /data ext4 rw 0 0\n/dev/sdbb /x ext4 rw 0 0\n' > "$TEST_DIR/proc/mounts"
  rel
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "refused: the logical drive has mount points in the tool's own view" {
  cfg RAID "   Array: A
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)
$(ld 1 /dev/sdb '/boot, /')"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"has mount points"* ]]
}

@test "refused: a pool label on the logical drive, and a pool the node has imported on it" {
  raid1
  printf 'zfs_member \n' > "$TEST_DIR/lsblk-fs"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"carries a pool label"* ]]
  rm -f "$TEST_DIR/lsblk-fs"
  printf '        /dev/sdb1   ONLINE       0     0     0\n' > "$TEST_DIR/zpool-status"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"member of an imported pool"* ]]
  printf '        /dev/sdc1   ONLINE       0     0     0\n' > "$TEST_DIR/zpool-status"
  rel
  [ "$status" -eq 0 ]
}

@test "refused: a named unassigned drive the OS already sees with a mounted filesystem" {
  cfg HBA "   unassigned
      physicaldrive 1I:1:1
         Status: OK
         Disk Name: /dev/sdd
$(pd 1I:1:2 OK)"
  printf '/dev/sdd1 /data ext4 rw 0 0\n' > "$TEST_DIR/proc/mounts"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:1: /dev/sdd has a mounted filesystem"* ]]
  : > "$TEST_DIR/proc/mounts"
  rel
  [ "$status" -eq 0 ]
}

@test "refused: the controller mode cannot be read (an unassigned drive then depends on it)" {
  unassigned2 -
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"mode of the controller in slot 0 cannot be read"* ]]
}

@test "refused: the drives are not exactly the two confirmed, or not two" {
  raid1
  rel 1I:1:1,1I:1:2 1I:1:1,1I:1:3
  [ "$status" -eq 3 ]
  [[ "$output" == *"--confirm-drives does not name exactly"* ]]
  rel 1I:1:1 1I:1:1
  [ "$status" -eq 3 ]
  rel 1I:1:1,1I:1:2,1I:1:3 1I:1:1,1I:1:2,1I:1:3
  [ "$status" -eq 3 ]
  [[ "$output" == *"exactly two drives"* ]]
  rel 1I:1:1,1i:1:1 1I:1:1,1I:1:1
  [ "$status" -eq 3 ]
  [[ "$output" == *"the same drive"* ]]
  rel all all
  [ "$status" -eq 3 ]
  rel '1I:1:1;id,1I:1:2' '1I:1:1;id,1I:1:2'
  [ "$status" -eq 3 ]
  [ -z "$(changes)" ]
}

@test "release without --confirm-drives or --slot is a usage error, and so is an unknown action" {
  raid1
  run bash "$S" release --slot 0 --drives 1I:1:1,1I:1:2
  [ "$status" -eq 2 ]
  run bash "$S" release --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2
  [ "$status" -eq 2 ]
  run bash "$S" hbamode --slot 0
  [ "$status" -eq 2 ]
  run bash "$S" release --slot 0 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2 --mode hba
  [ "$status" -eq 2 ]
  [ -z "$(changes)" ]
}

@test "no run, dry or applied, ever sends a mode change, a clear of the configuration (or of the controller's NVRAM) or a command naming another drive; the one new command is the clearconfigdata of a named, confirmed, masked drive" {
  raid1
  rel 1I:1:1,1I:1:2 1I:1:1,1I:1:2 --apply
  unassigned2 RAID
  rel 1I:1:1,1I:1:2 1I:1:1,1I:1:2 --apply
  run grep -E 'hbamode|raidmode|portmode|clearconfig|clearnvram|ctrl slot=0 delete|array .* delete|modify' "$TEST_DIR/cmds"
  [ "$status" -eq 1 ]
  run grep -E '1I:1:3' "$TEST_DIR/cmds"
  [ "$status" -eq 1 ]
  # the masked case: the only modify is the per-drive clearconfigdata of the two named drives, never the controller-wide one
  : > "$TEST_DIR/cmds"
  hbamasked
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5 --apply
  [ "$status" -eq 0 ]
  run grep -c modify "$TEST_DIR/cmds"
  [ "$output" -eq 2 ]
  grep -qx 'ctrl slot=0 pd 1I:1:1 modify clearconfigdata' "$TEST_DIR/cmds"
  grep -qx 'ctrl slot=0 pd 2I:1:5 modify clearconfigdata' "$TEST_DIR/cmds"
  [ "$(grep -vc '^ctrl all show' "$TEST_DIR/cmds")" -eq 2 ]
}

# --- the tool: fetch, verify, unpack, loader

mkdeb() { # mkdeb <dest>: a deb-shaped ar archive that holds a fake ssacli (made here; not HPE's)
  local d="$TEST_DIR/debwork"
  mkdir -p "$d/opt/smartstorageadmin/ssacli/bin"
  cp "$TEST_DIR/ssacli" "$d/opt/smartstorageadmin/ssacli/bin/ssacli"
  tar -C "$d" --owner=0 --group=0 -cJf "$TEST_DIR/data.tar.xz" opt
  printf '2.0\n' > "$TEST_DIR/debian-binary"
  rm -f "$1"
  ar rc "$1" "$TEST_DIR/debian-binary" "$TEST_DIR/data.tar.xz"
}

fakecurl() {
  cat > "$TEST_DIR/bin/curl" <<'EOT'
#!/bin/bash
echo "curl $*" >> "$TEST_DIR/curl-log"
out=""
while [[ $# -gt 0 ]]; do [[ "$1" == --output ]] && out=$2; shift; done
cp "$TEST_DIR/served.deb" "$out"
EOT
  chmod +x "$TEST_DIR/bin/curl"
}

@test "fetch: http only from the boot server, verified, unpacked under /run, the tool runs from there" {
  mkdeb "$TEST_DIR/served.deb"
  fakecurl
  local sum
  sum=$(sha256sum "$TEST_DIR/served.deb")
  sum=${sum%% *}
  raid1
  unset HPS_SSACLI_BIN
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/ssacli-6.60-8.0_amd64.deb --tool-sha256 "$sum"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qF -- "--proto =http --max-redirs 0" "$TEST_DIR/curl-log"
  [ -x "$TEST_DIR/root/run/hps/vendor/hpe/ssacli-${sum:0:16}/opt/smartstorageadmin/ssacli/bin/ssacli" ]
  [ ! -e "$TEST_DIR/root/run/hps/vendor/hpe/.ssacli-$sum.deb" ]
  [ "$(cat "$TEST_DIR/cmds")" = $'ctrl all show config detail\nctrl all show status' ]
  # a second call uses what is unpacked: no second download
  : > "$TEST_DIR/curl-log"
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/ssacli-6.60-8.0_amd64.deb --tool-sha256 "$sum"
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/curl-log" ]
}

@test "fetch: a wrong checksum is refused and nothing is unpacked" {
  mkdeb "$TEST_DIR/served.deb"
  fakecurl
  raid1
  unset HPS_SSACLI_BIN
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/ssacli-6.60-8.0_amd64.deb --tool-sha256 "$(printf 'b%.0s' {1..64})"
  [ "$status" -eq 3 ]
  [[ "$output" == *"sha256 mismatch"* ]]
  [ -z "$(ls "$TEST_DIR/root/run/hps/vendor/hpe" -A)" ]
  [ ! -s "$TEST_DIR/cmds" ]
}

@test "fetch: a URL that is not plain http on a plain path is refused, and a package that climbs out of its directory" {
  raid1
  unset HPS_SSACLI_BIN
  local u
  for u in https://10.1.1.1/vendor/hpe/x.deb ftp://x/y file:///etc/passwd 'http://10.1.1.1/../x' 'http://10.1.1.1/a b'; do
    run bash "$S" show --tool-url "$u" --tool-sha256 "$(printf 'a%.0s' {1..64})"
    [ "$status" -eq 3 ] || { echo "accepted: $u"; false; }
  done
  # a data member with a ../ path
  mkdir -p "$TEST_DIR/evil/x"
  echo hi > "$TEST_DIR/evil/x/f"
  tar -C "$TEST_DIR/evil/x" -cf "$TEST_DIR/data.tar" --transform 's,^,../,' f
  printf '2.0\n' > "$TEST_DIR/debian-binary"
  rm -f "$TEST_DIR/served.deb"
  ar rc "$TEST_DIR/served.deb" "$TEST_DIR/debian-binary" "$TEST_DIR/data.tar"
  fakecurl
  local sum
  sum=$(sha256sum "$TEST_DIR/served.deb")
  sum=${sum%% *}
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$sum"
  [ "$status" -eq 3 ]
  [[ "$output" == *"absolute or climbing path"* ]]
}

@test "loader: the binary runs through the loader of the running system with an explicit library path" {
  local loader
  loader=$(awk '$6 ~ /\/ld-linux-x86-64\.so\.2$/ { print $6; exit }' /proc/self/maps)
  [ -n "$loader" ] || skip "no ld-linux-x86-64.so.2 mapped in this process"
  mkdir -p "$TEST_DIR/libs"
  : > "$TEST_DIR/libs/libstdc++.so.6"
  : > "$TEST_DIR/libs/libgcc_s.so.1"
  export HPS_SSACLI_LIBPATH="$TEST_DIR/libs"
  export HPS_SSACLI_LOADER="$TEST_DIR/loader-wrap"
  cat > "$TEST_DIR/ssacli-elf" <<'EOT'
#!/bin/bash
echo "ARGS $*"
EOT
  chmod +x "$TEST_DIR/ssacli-elf"
  export HPS_SSACLI_BIN="$TEST_DIR/ssacli-elf"
  # the wrapper stands in for the loader: it is called as <loader> --library-path <path> <binary> <args>
  cat > "$TEST_DIR/loader-wrap" <<'EOT'
#!/bin/bash
echo "LOADER $1 $2 $3 $4 $5 $6 $7" >> "$TEST_DIR/loader-log"
exit 0
EOT
  chmod +x "$TEST_DIR/loader-wrap"
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q "LOADER --library-path $TEST_DIR:$TEST_DIR/libs $TEST_DIR/ssacli-elf ctrl all show" "$TEST_DIR/loader-log"
}

@test "loader: without HPS_SSACLI_LOADER the loader comes from the running system's maps, not from a fixed path" {
  run grep -nE '/nix/store/[a-z0-9]{32}' "$S"
  [ "$status" -eq 1 ]
  grep -q 'ld-linux-x86-64' "$S"
  grep -q '/self/maps' "$S"
}

@test "loader: found from the running system (no HPS_SSACLI_LOADER): a real ELF runs through it with the explicit path" {
  local loader
  loader=$(awk '$6 ~ /\/ld-linux-x86-64\.so\.2$/ { print $6; exit }' /proc/self/maps)
  [ -n "$loader" ] || skip "no ld-linux-x86-64.so.2 mapped in this process"
  mkdir -p "$TEST_DIR/libs"
  : > "$TEST_DIR/libs/libstdc++.so.6"
  : > "$TEST_DIR/libs/libgcc_s.so.1"
  unset HPS_SSACLI_LOADER HPS_PROC
  export HPS_SSACLI_LIBPATH="$TEST_DIR/libs"
  export HPS_SSACLI_BIN=/usr/bin/echo
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"ctrl all show config detail"* ]]
  [[ "$output" == *"ctrl all show status"* ]]
}

@test "loader: libstdc++ or libgcc_s not found on the system is a plain failure that names the library" {
  local loader
  loader=$(awk '$6 ~ /\/ld-linux-x86-64\.so\.2$/ { print $6; exit }' /proc/self/maps)
  [ -n "$loader" ] || skip "no loader mapped"
  export HPS_SSACLI_LOADER="$loader"
  export HPS_PROC="$TEST_DIR/proc"
  mkdir -p "$TEST_DIR/proc/1"
  : > "$TEST_DIR/proc/1/maps"
  export HPS_RUN_ROOT="$TEST_DIR/root"
  # self/maps must be readable for the loader lookup: provide a copy
  mkdir -p "$TEST_DIR/proc/self"
  cp /proc/self/maps "$TEST_DIR/proc/self/maps"
  export HPS_SSACLI_LIBPATH="$TEST_DIR/nolibs"
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  # on a host that has libstdc++ in /run/current-system or the store this finds it; only the
  # message of the failing case is pinned
  if [ "$status" -ne 0 ]; then
    [ "$status" -eq 1 ]
    [[ "$output" == *"was not found on this system"* ]]
  fi
}

@test "refused: an array with no logical drive to delete" {
  cfg RAID "   Array: A
$(pd 1I:1:1 OK)
$(pd 1I:1:2 OK)"
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"has no logical drive to delete"* ]]
}

@test "refused: a drive that is not an address is named as such, before the controller is asked for it" {
  raid1
  rel 'all,1I:1:2' 'all,1I:1:2'
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 'all' is not an address"* ]]
  rel '1I:1:1;id,1I:1:2' '1I:1:1;id,1I:1:2'
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not an address"* ]]
  rel '1I:1:*,1I:1:2' '1I:1:*,1I:1:2'
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not an address"* ]]
}

@test "refused: a URL that is not http, named as such" {
  unset HPS_SSACLI_BIN
  run bash "$S" show --tool-url https://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 3 ]
  [[ "$output" == *"must be an http:// URL"* ]]
}

# --- show: what the tool printed is shown, whichever way it ended

SHOW=(show --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)

@test "show: a failing show status is a line, not a failure, when config detail was read; its words are shown, filtered" {
  raid1
  FAKE_STATUS_RC=1 run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[-1]}" = "CONTROLLER-SHOW ok" ]
  [[ "$output" == *"=== ctrl all show config detail ==="* ]]
  [[ "$output" == *"=== ctrl all show status ==="* ]]
  [[ "$output" == *"exit status: 1"* ]]
  [[ "$output" == *"partial status output"* ]]
  [[ "$output" == *"status exploded"* ]]
  [[ "$output" == *"ctrl all show status failed (exit 1); the configuration was read"* ]]
  [[ "$output" != *STATOUTSN33* ]]
  [[ "$output" != *STATERRSN44* ]]
}

@test "show: a failing config detail fails show (exit 1) with its exit status, stdout and stderr, filtered" {
  raid1
  FAKE_CONFIG_RC=2 run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"exit status: 2"* ]]
  [[ "$output" == *"--- stdout ---"* ]]
  [[ "$output" == *"config failed"* ]]
  [[ "$output" == *"ssacli ctrl all show config detail failed (exit 2)"* ]]
  [[ "$output" != *CFGFAILSN0011* ]]
  [[ "$output" != *CFGERRSN0022* ]]
  [[ "$output" != *"CONTROLLER-SHOW ok"* ]]
}

@test "show: No controllers detected is its own refusal (exit 3) naming what to check, and the script loads nothing but sg" {
  raid1
  FAKE_NOCTRL=1 run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: the tool printed \"No controllers detected\""* ]]
  [[ "$output" == *"/dev/sg*"* ]]
  [[ "$output" == *"the sg module: this script loads it itself when it is absent, and loads nothing else"* ]]
  [[ "$output" == *"hpsa or smartpqi"* ]]
  [ "$(cat "$TEST_DIR/cmds")" = "ctrl all show config detail" ]
  FAKE_NOCTRL=0 run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"No controllers detected"* ]]
}

# --- release: a refusal that comes from reading the controller says what the tool saw

@test "release: no controller in the slot is followed by the tool's first 40 lines and what the parser found" {
  {
    printf 'Smart Array P440ar in Slot 0 (Embedded)\n   Controller Mode: RAID\n   Serial Number: SLOTSERIAL99\n'
    for i in $(seq 1 60); do printf '   Filler Line %s: x\n' "$i"; done
  } > "$TEST_DIR/config"
  run bash "$S" release --slot 5 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: no controller in slot 5"* ]]
  [[ "$output" == *"=== what the tool printed"* ]]
  [[ "$output" == *"Smart Array P440ar in Slot 0"* ]]
  [[ "$output" == *"Filler Line 30: x"* ]]
  [[ "$output" != *"Filler Line 45: x"* ]]
  [[ "$output" == *"=== what the parser found ==="* ]]
  [[ "$output" == *"controller: slot 0, mode RAID"* ]]
  [[ "$output" != *SLOTSERIAL99* ]]
  # the refusal line comes first, the diagnostics after it
  [[ "$output" == *"refused: no controller in slot 5"*"what the tool printed"* ]]
}

@test "release: a drive that is not on the controller names the drives the parser found" {
  raid1
  rel 1I:1:1,1I:1:9 1I:1:9,1I:1:1
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:9 is not on the controller in slot 0"* ]]
  [[ "$output" == *"controller: slot 0, mode RAID"* ]]
  [[ "$output" == *"drive 1I:1:1 status OK"* ]]
  [[ "$output" == *"drive 1I:1:2 status OK"* ]]
  [[ "$output" != *PDNNF0ARH1X2Y3* ]]
  [[ "$output" != *SN1I11* ]]
}

@test "release: a controller mode that cannot be read is followed by what the tool saw" {
  unassigned2 -
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"the mode of the controller in slot 0 cannot be read"* ]]
  [[ "$output" == *"=== what the tool printed"* ]]
  [[ "$output" == *"controller: slot 0, mode unknown"* ]]
}

@test "release: a failing config detail shows its exit status and words (exit 1), and No controllers detected is its own refusal" {
  raid1
  FAKE_CONFIG_RC=4 run bash "$S" release --slot 0 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2
  [ "$status" -eq 1 ]
  [[ "$output" == *"exit status: 4"* ]]
  [[ "$output" == *"config failed"* ]]
  [[ "$output" != *CFGFAILSN0011* ]]
  FAKE_NOCTRL=1 run bash "$S" release --slot 0 --drives 1I:1:1,1I:1:2 --confirm-drives 1I:1:1,1I:1:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"No controllers detected"* ]]
  [[ "$output" == *"/dev/sg*"* ]]
}

# --- help

HELP=(help --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)

@test "help: the tool's own help for create, delete, modify and show, read only, filtered" {
  run bash "$S" "${HELP[@]}"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[-1]}" = "CONTROLLER-HELP ok" ]
  for w in create delete modify show; do [[ "$output" == *"help text for $w"* ]]; done
  [[ "$output" != *HELPSN55* ]]
  [ "$(cat "$TEST_DIR/cmds")" = $'help create\nhelp delete\nhelp modify\nhelp show' ]
}

@test "help: one topic, and only the fixed words" {
  run bash "$S" "${HELP[@]}" --topic modify
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/cmds")" = "help modify" ]
  : > "$TEST_DIR/cmds"
  run bash "$S" "${HELP[@]}" --topic 'ctrl all show config detail'
  [ "$status" -eq 3 ]
  [[ "$output" == *"--topic is one of create, delete, modify, show"* ]]
  [ ! -s "$TEST_DIR/cmds" ]
  run bash "$S" "${HELP[@]}" --slot 0
  [ "$status" -eq 2 ]
  run bash "$S" "${SHOW[@]}" --topic show
  [ "$status" -eq 2 ]
}

@test "help: a topic the tool fails on is shown with its exit status, and help fails (exit 1)" {
  FAKE_HELP_RC=3 run bash "$S" "${HELP[@]}" --topic create
  [ "$status" -eq 1 ]
  [[ "$output" == *"exit status: 3"* ]]
  [[ "$output" == *"help failed"* ]]
  [ "${lines[-1]}" = "CONTROLLER-HELP failed" ]
}

@test "loader: on a Debian node the C++ runtime is found in its multiarch directory (the bootstrap image)" {
  local loader
  loader=$(awk '$6 ~ /\/ld-linux-x86-64\.so\.2$/ { print $6; exit }' /proc/self/maps)
  [ -n "$loader" ] || skip "no loader mapped"
  mkdir -p "$TEST_DIR/root/usr/lib/x86_64-linux-gnu" "$TEST_DIR/proc/self"
  : > "$TEST_DIR/root/usr/lib/x86_64-linux-gnu/libstdc++.so.6"
  : > "$TEST_DIR/root/usr/lib/x86_64-linux-gnu/libgcc_s.so.1"
  cp /proc/self/maps "$TEST_DIR/proc/self/maps"
  export HPS_SSACLI_LOADER="$loader" HPS_PROC="$TEST_DIR/proc" HPS_RUN_ROOT="$TEST_DIR/root"
  unset HPS_SSACLI_LIBPATH
  export HPS_SSACLI_BIN=/usr/bin/echo
  run bash "$S" show --tool-url http://10.1.1.1/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[-1]}" = "CONTROLLER-SHOW ok" ]
}

# --- the sg module: the tool reaches the controller through /dev/sg*

sgabsent() { rm -rf "$TEST_DIR/sys/module/sg" "$TEST_DIR/dev/sg0"; }

@test "sg: present with a node: modprobe is not called and nothing is said about it" {
  raid1
  run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/modprobes" ]
  [[ "$output" != *"loaded kernel module"* ]]
}

@test "sg: absent: modprobe sg (only that) is run, said so, and show goes on" {
  raid1
  sgabsent
  run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/modprobes")" = "sg" ]
  [[ "$output" == *"loaded kernel module sg (SCSI generic), needed by the tool"* ]]
  [[ "$output" == *"CONTROLLER-SHOW ok"* ]]
}

@test "sg: absent, release (a dry run) loads it too, and a second run finds it present" {
  unassigned2 HBA
  sgabsent
  rel
  [ "$status" -eq 0 ]
  [[ "$output" == *"loaded kernel module sg (SCSI generic)"* ]]
  rel
  [ "$(wc -l < "$TEST_DIR/modprobes")" -eq 1 ]
}

@test "sg: the module is there but no /dev/sg* node: modprobe runs, without claiming a load" {
  raid1
  rm -f "$TEST_DIR/dev/sg0"
  run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/modprobes")" = "sg" ]
  [[ "$output" != *"loaded kernel module"* ]]
}

@test "sg: the load fails: refused (exit 3) with modprobe's message and the kernel release, before the tool runs" {
  raid1
  sgabsent
  FAKE_MODPROBE_FAIL=1 run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: the kernel module sg (SCSI generic) is needed by the tool"* ]]
  [[ "$output" == *"Module sg not found"* ]]
  [[ "$output" == *"kernel $(uname -r)"* ]]
  [ ! -s "$TEST_DIR/cmds" ]
}

@test "sg: help does not load anything" {
  sgabsent
  run bash "$S" help --tool-url http://ips/vendor/hpe/x.deb --tool-sha256 "$(printf 'a%.0s' {1..64})" --topic show
  [ ! -s "$TEST_DIR/modprobes" ]
}

@test "sg: the tool's own Missing sg module text is its own refusal naming the cause, in show and in release" {
  cat > "$TEST_DIR/ssacli" <<'EOT2'
#!/bin/bash
echo "$*" >> "$TEST_DIR/cmds"
printf '\nSmart Array P440ar (Error: Missing sg module)\n   Driver Name: hpsa\n'
EOT2
  run bash "$S" "${SHOW[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: the tool printed \"Missing sg module\""* ]]
  [[ "$output" == *"kernel $(uname -r)"* ]]
  [[ "$output" != *"CONTROLLER-SHOW ok"* ]]
  rel
  [ "$status" -eq 3 ]
  [[ "$output" == *"Missing sg module"* ]]
}

# --- a controller in HBA mode: the drives are recorded by their own address, and a drive masked for controller configuration data
# is cleared by the one narrow command the tool names for it (real output of a P440ar: data/config-detail-p440ar-hba-masked.txt)

hbamasked() { grep -v '^#' "$ROOT/scripts/tests/data/storage-controller/config-detail-p440ar-hba-masked.txt" > /dev/null; { cat "$ROOT/scripts/tests/data/storage-controller/config-detail-p440ar-hba-masked.txt"; } > "$TEST_DIR/config"; }

@test "hba: the real P440ar output: the two masked SAS drives are found by address, the dry run prints the clear commands and what they destroy, and changes nothing" {
  hbamasked
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5
  [ "$status" -eq 0 ]
  [[ "$output" == *"starting state: masked-config-data"* ]]
  [[ "$output" == *"Drives masked from the HBA because they hold controller configuration data: 1I:1:1 2I:1:5."* ]]
  [[ "$output" == *"destroys the old array metadata on them: any data of the former array on these drives is no longer reachable through the controller."* ]]
  [[ "$output" == *"No other drive is touched and no controller mode is changed."* ]]
  [[ "$output" == *"COMMAND 1: ssacli ctrl slot=0 pd 1I:1:1 modify clearconfigdata"* ]]
  [[ "$output" == *"COMMAND 2: ssacli ctrl slot=0 pd 2I:1:5 modify clearconfigdata"* ]]
  [[ "$output" != *"COMMAND 3"* ]]
  [[ "$output" == *"Dry run: nothing was changed."* ]]
  [[ "$output" == *"RELEASE dry-run slot=0 drives=1I:1:1,2I:1:5 start=masked-config-data"* ]]
  [ -z "$(changes)" ]
}

@test "hba: applied, the two clears are run, then the rescan and the listing of the disks" {
  hbamasked
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5 --apply
  [ "$status" -eq 0 ]
  [ "$(changes)" = $'ctrl slot=0 pd 1I:1:1 modify clearconfigdata\nctrl slot=0 pd 2I:1:5 modify clearconfigdata' ]
  [[ "$output" == *"=== disks the OS sees ==="* ]]
  [[ "$output" == *"RELEASE applied slot=0 drives=1I:1:1,2I:1:5 start=masked-config-data"* ]]
}

@test "hba: a failing clear stops the run, exit 1" {
  hbamasked
  FAKE_FAIL="pd 1I:1:1" rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5 --apply
  [ "$status" -eq 1 ]
  [ "$(changes)" = "ctrl slot=0 pd 1I:1:1 modify clearconfigdata" ]
}

@test "hba: the drives not confirmed as named are refused, with the masked drives as they are" {
  hbamasked
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:6
  [ "$status" -ne 0 ]
  [ -z "$(changes)" ]
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5
  [ "$status" -eq 0 ]
}

@test "hba: a drive masked for another reason is refused with the reason quoted, and nothing is sent" {
  hbamasked
  sed -i '0,/Masked from HBA: The drive contains controller configuration data[^\n]*/s//Masked from HBA: The drive is a foreign member of a stranger array/' "$TEST_DIR/config"
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:1 is masked from the HBA for a reason this script does not clear: The drive is a foreign member of a stranger array"* ]]
  [ -z "$(changes)" ]
}

@test "hba: a masked drive that is not OK is refused" {
  hbamasked
  awk 'BEGIN{n=0} /physicaldrive 1I:1:1$/ {f=1} f && /Status: OK/ && !d { sub(/OK/, "Failed"); d=1 } {print}' "$TEST_DIR/config" > "$TEST_DIR/config2"; mv "$TEST_DIR/config2" "$TEST_DIR/config"
  rel 1I:1:1,2I:1:5 1I:1:1,2I:1:5 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:1 has status 'Failed'"* ]]
  [ -z "$(changes)" ]
}

@test "hba: two drives that the OS already sees need no command" {
  hbamasked
  rel 1I:1:2,2I:1:6 1I:1:2,2I:1:6
  [ "$status" -eq 0 ]
  [[ "$output" == *"No command is needed"* ]]
  [[ "$output" == *"start=unassigned"* ]]
}

@test "hba: a drive that is not on the controller is refused by name and the 40-line cut is no broken pipe (exit 3, not 141)" {
  hbamasked
  rel 1I:1:1,1I:1:9 1I:1:1,1I:1:9
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:9 is not on the controller in slot 0"* ]]
  [[ "$output" == *"what the parser found"* ]]
  [[ "$output" == *"drive 1I:1:1 status OK exposed false, masked"* ]]
}

@test "hba: only the named drives are cleared: naming one masked and one exposed drive clears that one, not the other masked drive of the controller" {
  hbamasked
  rel 1I:1:1,1I:1:2 1I:1:1,1I:1:2 --apply
  [ "$status" -eq 0 ]
  [ "$(changes)" = "ctrl slot=0 pd 1I:1:1 modify clearconfigdata" ]
}

@test "hba: a drive that is not exposed to the OS and has no mask reason is refused: not a state release changes" {
  hbamasked
  sed -i '/physicaldrive 1I:1:2$/,/Drive exposed to OS/ s/Drive exposed to OS: True/Drive exposed to OS: False/' "$TEST_DIR/config"
  rel 1I:1:2,2I:1:6 1I:1:2,2I:1:6
  [ "$status" -eq 3 ]
  [[ "$output" == *"drive 1I:1:2 is not exposed to the OS"* ]]
}
