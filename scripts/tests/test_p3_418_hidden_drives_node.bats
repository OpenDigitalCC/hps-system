#!/usr/bin/env bats
#
# The drives a storage controller holds and does not present to the OS, as the
# audit node collects the evidence (hps-audit.sh, hidden_sources) and as the IPS
# merges it (bin/hps-audit-hidden, HPS::HiddenDrives): smartctl --scan and the
# read-only -d cciss,N / -d megaraid,N -i queries, SAS end devices, SES slots, the
# controller driver's device lines. A serial number, WWN or revision is in the
# smartctl fixtures and must not be in the stored document. A source that is
# missing or fails is recorded with its reason; the audit never fails for it.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-418.XXXXXX")"
  export TEST_DIR
  export SHIM_LOG="$TEST_DIR/shim.log"
  export HPS_SYS="$TEST_DIR/sys"
  export HPS_PROC="$TEST_DIR/proc"
  export HPS_DEV="$TEST_DIR/dev"
  export HPS_CMDLINE="$TEST_DIR/proc/cmdline"
  export HPS_CONSOLES="$TEST_DIR/console"
  export HPS_AUDIT_OUT="$TEST_DIR/run/audit.json"
  export HPS_REBOOT_CMD=true HPS_REBOOT_DELAY=0
  export FIX="$TEST_DIR/fix"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  AUDIT="$ROOT/node-manager/nixos-26/audit/hps-audit.sh"
  HIDDEN="$ROOT/bin/hps-audit-hidden"
  export PATH="$TEST_DIR/bin:$PATH"
  mkdir -p "$TEST_DIR/bin" "$FIX" "$HPS_DEV" "$HPS_PROC/scsi" "$HPS_SYS/class/dmi/id" "$HPS_SYS/class/scsi_host" "$HPS_SYS/class/scsi_device"
  : > "$TEST_DIR/console"
  echo "hps.ips=10.99.1.1" > "$HPS_CMDLINE"
  printf 'MemTotal: 1 kB\n' > "$HPS_PROC/meminfo"

  # the DL360 shape: hpsa host0 with its controller device (and generic node), two
  # SSDs the OS presents
  mkdir -p "$HPS_SYS/class/scsi_host/host0" "$HPS_SYS/class/scsi_device/0:0:0:0/device/scsi_generic/sg0"
  echo hpsa > "$HPS_SYS/class/scsi_host/host0/proc_name"
  touch "$HPS_DEV/sg0"
  mkdir -p "$HPS_SYS/bus/pci/drivers/hpsa"
  touch "$HPS_SYS/bus/pci/drivers/hpsa/0000:03:00.0"
  printf '03:00.0 "RAID bus controller" "Hewlett-Packard Company" "Smart Array Gen9 Controllers" -r01 "Hewlett-Packard Company" "Smart Array P440ar"\n' > "$TEST_DIR/lspci.txt"

  cat > "$FIX/sas.txt" <<'TXT'
smartctl 7.4 2023-08-01 r5530 [x86_64-linux-6.12.0] (local build)
=== START OF INFORMATION SECTION ===
Vendor:               HP
Product:              EG0300FCVBF
Revision:             HPD9
Compliance:           SPC-3
User Capacity:        300,000,000,000 bytes [300 GB]
Logical block size:   512 bytes
Rotation Rate:        10020 rpm
Form Factor:          2.5 inches
Logical Unit id:      0x5000cca0aabbccdd
Serial number:        SECRETSERIALSAS
Device type:          disk
Transport protocol:   SAS (SPL-3)
TXT
  cat > "$FIX/sata.txt" <<'TXT'
smartctl 7.4 2023-08-01 r5530 [x86_64-linux-6.12.0] (local build)
=== START OF INFORMATION SECTION ===
Model Family:     Samsung based SSDs
Device Model:     Samsung SSD 870 EVO 500GB
Serial Number:    SECRETSERIALSATA
LU WWN Device Id: 5 002538 f1234567
Firmware Version: SVT01B6Q
User Capacity:    500,107,862,016 bytes [500 GB]
Sector Size:      512 bytes logical/physical
Rotation Rate:    Solid State Device
SATA Version is:  SATA 3.3, 6.0 Gb/s (current: 6.0 Gb/s)
TXT
  # cciss,0 and 1 are the two SSDs the OS presents, 2 and 3 the SAS pair
  cp "$FIX/sata.txt" "$FIX/cciss-0.txt"
  cp "$FIX/sata.txt" "$FIX/cciss-1.txt"
  cp "$FIX/sas.txt" "$FIX/cciss-2.txt"
  cp "$FIX/sas.txt" "$FIX/cciss-3.txt"

  for n in lscpu numactl blkid zpool; do
    printf '#!/bin/bash\necho "%s $*" >> "$SHIM_LOG"\necho "{}"\n' "$n" > "$TEST_DIR/bin/$n"
  done
  printf '#!/bin/bash\necho "lspci $*" >> "$SHIM_LOG"\ncat "$TEST_DIR/lspci.txt"\n' > "$TEST_DIR/bin/lspci"
  cat > "$TEST_DIR/bin/lsblk" <<'SH'
#!/bin/bash
echo "lsblk $*" >> "$SHIM_LOG"
echo '{"blockdevices":[{"name":"sda","type":"disk","size":"465.8G","model":"Samsung SSD 870 EVO 500GB"},{"name":"sdb","type":"disk","size":"465.8G","model":"Samsung SSD 870 EVO 500GB"}]}'
SH
  printf '#!/bin/bash\necho "ip $*" >> "$SHIM_LOG"\necho "[]"\n' > "$TEST_DIR/bin/ip"
  printf '#!/bin/bash\necho "curl $*" >> "$SHIM_LOG"\n' > "$TEST_DIR/bin/curl"
  cat > "$TEST_DIR/bin/dmesg" <<'SH'
#!/bin/bash
echo "dmesg $*" >> "$SHIM_LOG"
[[ "$1" == "--json" ]] && exit 1
[[ -n "${FAKE_DMESG_FILE:-}" ]] && cat "$FAKE_DMESG_FILE"
exit 0
SH
  # smartctl: --scan prints $FAKE_SCAN (fails when FAKE_SCAN_FAIL), -d <kind>,<n> -i
  # prints $FIX/<kind>-<n>.txt or fails like a missing drive; FAKE_SMARTCTL_DIE
  # makes every call fail
  cat > "$TEST_DIR/bin/smartctl" <<'SH'
#!/bin/bash
echo "smartctl $*" >> "$SHIM_LOG"
[[ -n "${FAKE_SMARTCTL_DIE:-}" ]] && { echo "smartctl: fatal" >&2; exit 4; }
if [[ "$1" == "--scan" ]]; then
  [[ -n "${FAKE_SCAN_FAIL:-}" ]] && exit 1
  [[ -n "${FAKE_SCAN:-}" ]] && cat "$FAKE_SCAN"
  exit 0
fi
if [[ "$1" == "-d" && "$3" == "-i" ]]; then
  kind="${2%%,*}"; n="${2##*,}"
  [[ -n "${FAKE_SLEEP_ALL:-}" || "${FAKE_SLEEP_INDEX:-x}" == "$n" ]] && exec sleep 30
  if [[ -f "$FIX/$kind-$n.txt" ]]; then cat "$FIX/$kind-$n.txt"; exit 4; fi
  echo "Smartctl open device: $4 failed: no such device" >&2
  exit 2
fi
exit 3
SH
  chmod +x "$TEST_DIR"/bin/*

  cat > "$FIX/dmesg-hpsa.txt" <<'TXT'
[    3.9] hpsa 0000:03:00.0: can't find IRQ for PCI INT A; probably buggy MP table
[    4.043400] hpsa 0000:03:00.0: scsi 0:3:0:0: added RAID           HP       P440ar           controller SSDSmartPathCap- En- Exp=1
[    4.043410] hpsa 0000:03:00.0: scsi 0:0:0:0: added Direct-Access     ATA      Samsung SSD 870  PHYS DRV SSDSmartPathCap- En- Exp=0
[    4.043420] hpsa 0000:03:00.0: scsi 0:0:2:0: added Direct-Access     ATA      Samsung SSD 870  PHYS DRV SSDSmartPathCap- En- Exp=0
[    4.043434] hpsa 0000:03:00.0: scsi 0:0:1:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0
[    4.043447] hpsa 0000:03:00.0: scsi 0:0:3:0: masked Direct-Access     HP       EG0300FCVBF      PHYS DRV SSDSmartPathCap- En- Exp=0
[    4.043460] hpsa 0000:03:00.0: scsi 0:0:4:0: added Enclosure          HPE      Smart Adapter    enclosure SSDSmartPathCap- En- Exp=0
TXT
}

teardown() {
  rm -rf "$TEST_DIR"
}

absent() { ! grep -qi "$1" "$2"; }

merge() {
  "$HIDDEN" < "$HPS_AUDIT_OUT" > "$TEST_DIR/merged.json"
}

@test "Smart Array: the SAS pair behind the controller is asked for, identity only, and the serials are not stored" {
  FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.hidden_sources.smartctl.status == "ok" and (.hidden_sources.smartctl.drives | length) == 4' "$HPS_AUDIT_OUT"
  jq -e '.hidden_sources.smartctl.drives[2] | .vendor == "HP" and .model == "EG0300FCVBF" and .size_bytes == 300000000000 and .transport == "SAS" and .index == 2' "$HPS_AUDIT_OUT"
  jq -e '.hidden_sources.smartctl.drives[0] | .vendor == "ATA" and .model == "Samsung SSD 870 EVO 500GB" and .transport == "SATA"' "$HPS_AUDIT_OUT"
  # what the fixtures hold and the document must not
  absent 'SECRETSERIAL' "$HPS_AUDIT_OUT"
  absent '5000cca0aabbccdd' "$HPS_AUDIT_OUT"
  absent 'f1234567' "$HPS_AUDIT_OUT"
  absent 'HPD9' "$HPS_AUDIT_OUT"
  absent 'SVT01B6Q' "$HPS_AUDIT_OUT"
  # only identity queries and the scan; nothing that writes, tests or reads health
  grep -q '^smartctl --scan$' "$SHIM_LOG"
  grep -q '^smartctl -d cciss,2 -i ' "$SHIM_LOG"
  run bash -c "grep '^smartctl' \"\$SHIM_LOG\" | grep -vE '^smartctl (--scan|-d (cciss|megaraid),[0-9]+ -i )'"
  [ "$status" -eq 1 ]
  # indexes past the last drive stop after a run of misses
  absent 'cciss,31 ' "$SHIM_LOG"
}

@test "the kernel's device lines of the whole boot are kept apart from the trimmed log" {
  FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.hidden_sources.kernel_lines | length == 6' "$HPS_AUDIT_OUT"
  jq -e '.hidden_sources.kernel_lines | map(select(test("masked"))) | length == 2' "$HPS_AUDIT_OUT"
}

@test "merged: exactly the two SAS drives, one record each, said by the kernel and smartctl" {
  FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  run merge
  [ "$status" -eq 0 ]
  jq -e '.hidden_drives.count == 2 and (.hidden_drives.drives | length) == 2' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.drives | all(.vendor == "HP" and .model == "EG0300FCVBF" and .size_bytes == 300000000000 and .size == "300 GB" and .transport == "SAS" and .why == "masked")' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.drives | all(.sources == ["kernel","smartctl"])' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.drives | map(.scsi_address) == ["0:0:1:0","0:0:3:0"]' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.drives[0].controller | .pci == "0000:03:00.0" and .driver == "hpsa" and (.model | test("Smart Array"))' "$TEST_DIR/merged.json"
  jq -e '[.hidden_drives.sources[].name] == ["kernel","smartctl","sysfs","ses"]' "$TEST_DIR/merged.json"
  absent 'SECRETSERIAL' "$TEST_DIR/merged.json"
}

@test "merged without the smartctl answer: the kernel alone still gives the two drives" {
  FAKE_SMARTCTL_DIE=1 FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  run merge
  jq -e '.hidden_drives.count == 2 and (.hidden_drives.drives | all(.sources == ["kernel"]))' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.sources[1].name == "smartctl" and (.hidden_drives.sources[1].reason | length > 0)' "$TEST_DIR/merged.json"
}

@test "megaraid: the controller's drives come from the scan, the presented one is not counted" {
  rm -rf "$HPS_SYS/class/scsi_host/host0" "$HPS_SYS/class/scsi_device/0:0:0:0" "$HPS_SYS/bus/pci/drivers/hpsa"
  mkdir -p "$HPS_SYS/class/scsi_host/host2" "$HPS_SYS/class/scsi_device/2:2:0:0/device/block/sda"
  echo megaraid_sas > "$HPS_SYS/class/scsi_host/host2/proc_name"
  printf '/dev/bus/0 -d megaraid,0 # /dev/bus/0 [megaraid_disk_00], SCSI device\n/dev/bus/0 -d megaraid,1 # /dev/bus/0 [megaraid_disk_01], SCSI device\n' > "$FIX/scan.txt"
  cp "$FIX/sata.txt" "$FIX/megaraid-0.txt"
  cp "$FIX/sas.txt" "$FIX/megaraid-1.txt"
  printf '#!/bin/bash\necho "lsblk $*" >> "$SHIM_LOG"\necho %s\n' "'{\"blockdevices\":[{\"name\":\"sda\",\"type\":\"disk\",\"size\":\"465.8G\",\"model\":\"Samsung SSD 870 EVO 500GB\"}]}'" > "$TEST_DIR/bin/lsblk"
  FAKE_SCAN="$FIX/scan.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  grep -q '^smartctl -d megaraid,1 -i ' "$SHIM_LOG"
  run merge
  jq -e '.hidden_drives.count == 1' "$TEST_DIR/merged.json"
  jq -e '.hidden_drives.drives[0] | .model == "EG0300FCVBF" and .transport == "SAS" and .why == "unknown" and .sources == ["smartctl"] and .index == 1' "$TEST_DIR/merged.json"
  absent 'SECRETSERIAL' "$TEST_DIR/merged.json"
}

@test "no controller: nothing is asked and the document says none was found, with the sources asked" {
  rm -rf "$HPS_SYS/class/scsi_host/host0" "$HPS_SYS/class/scsi_device/0:0:0:0" "$HPS_SYS/bus/pci/drivers/hpsa"
  run bash "$AUDIT"
  [ "$status" -eq 0 ]
  absent '^smartctl -d' "$SHIM_LOG"
  jq -e '.hidden_sources.smartctl.status == "ok" and (.hidden_sources.smartctl.drives | length) == 0' "$HPS_AUDIT_OUT"
  run merge
  jq -e '.hidden_drives.count == 0 and (.hidden_drives.sources | length) == 4' "$TEST_DIR/merged.json"
}

@test "smartctl missing: recorded as not available with the reason, the audit still completes" {
  HPS_SMARTCTL=smartctl-not-installed FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.hidden_sources.smartctl.status == "not available" and (.hidden_sources.smartctl.reason | test("not installed"))' "$HPS_AUDIT_OUT"
  run merge
  jq -e '.hidden_drives.count == 2 and (.hidden_drives.sources[1] | .status == "not available")' "$TEST_DIR/merged.json"
}

@test "smartctl erroring on every call: the audit completes and the failure is recorded" {
  FAKE_SMARTCTL_DIE=1 FAKE_SCAN_FAIL=1 run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.schema == "hps-audit/1" and (.hidden_sources.smartctl.drives | length) == 0 and (.hidden_sources.smartctl.reason | length) > 0' "$HPS_AUDIT_OUT"
}

@test "SES slot with a drive and no SCSI device, and a SAS end device without a target, name the bay" {
  mkdir -p "$HPS_SYS/class/enclosure/0:0:4:0/Slot01" "$HPS_SYS/class/enclosure/0:0:4:0/Slot02" "$HPS_SYS/class/enclosure/0:0:4:0/Slot03"
  for s in 01 02 03; do echo "array device" > "$HPS_SYS/class/enclosure/0:0:4:0/Slot$s/type"; done
  echo OK > "$HPS_SYS/class/enclosure/0:0:4:0/Slot01/status"; echo 1 > "$HPS_SYS/class/enclosure/0:0:4:0/Slot01/slot"
  ln -s ../../../../x "$HPS_SYS/class/enclosure/0:0:4:0/Slot01/device"
  echo OK > "$HPS_SYS/class/enclosure/0:0:4:0/Slot02/status"; echo 2 > "$HPS_SYS/class/enclosure/0:0:4:0/Slot02/slot"
  echo "not installed" > "$HPS_SYS/class/enclosure/0:0:4:0/Slot03/status"; echo 3 > "$HPS_SYS/class/enclosure/0:0:4:0/Slot03/slot"
  mkdir -p "$HPS_SYS/class/sas_end_device/end_device-1:0/device/target1:0:0" "$HPS_SYS/class/sas_end_device/end_device-1:1/device" "$HPS_SYS/class/sas_device/end_device-1:1"
  echo 5 > "$HPS_SYS/class/sas_device/end_device-1:1/bay_identifier"
  echo 0x5000cca0deadbeef > "$HPS_SYS/class/sas_device/end_device-1:1/sas_address"
  run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.hidden_sources.ses.slots == [{enclosure:"0:0:4:0",status:"OK",slot:2}]' "$HPS_AUDIT_OUT"
  jq -e '.hidden_sources.sysfs.drives | length == 1 and .[0].bay == 5' "$HPS_AUDIT_OUT"
  absent 'deadbeef' "$HPS_AUDIT_OUT"
}

@test "an audit with a hidden list of its own is the source of the display, not the kernel text" {
  FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  run merge
  run perl -I"$ROOT/lib/perl" -MHPS::Onboard -MJSON::PP -e 'local $/; my $a = decode_json(<STDIN>); print HPS::Onboard::render_audit($a, mac => "aa:bb:cc:dd:ee:ff")' < "$TEST_DIR/merged.json"
  [[ "$output" == *"Behind the controller, not presented to the OS: 2 drives"* ]]
  [[ "$output" == *"HP EG0300FCVBF, 300 GB, SAS, masked by the driver"* ]]
  [[ "$output" == *"Asked: kernel: 2 found; smartctl: none found"* ]] || [[ "$output" == *"Asked: kernel: 2 found; smartctl: 2 found"* ]]
  [[ "$output" == *"Drives the OS cannot see (last 6 hpsa kernel messages"* ]]
}

@test "a smartctl that does not answer is cut off after the bound: the audit completes, four timeouts stop the controller and the source is not available" {
  start=$SECONDS
  HPS_SMARTCTL_TIMEOUT=1 FAKE_SLEEP_ALL=1 FAKE_DMESG_FILE="$FIX/dmesg-hpsa.txt" run bash "$AUDIT"
  [ "$status" -eq 0 ]
  [ $((SECONDS - start)) -lt 45 ]
  jq -e '.hidden_sources.smartctl.status == "not available" and (.hidden_sources.smartctl.reason | test("^the controller did not answer in time"))' "$HPS_AUDIT_OUT"
  [ "$(grep -c '^smartctl -d cciss,' "$SHIM_LOG")" -eq 4 ]
  run merge
  jq -e '.hidden_drives.count == 2 and .hidden_drives.sources[1].status == "not available"' "$TEST_DIR/merged.json"
}

@test "one call that times out is a miss for that index and is counted once in the source" {
  HPS_SMARTCTL_TIMEOUT=1 FAKE_SLEEP_INDEX=3 run bash "$AUDIT"
  [ "$status" -eq 0 ]
  jq -e '.hidden_sources.smartctl.status == "ok" and (.hidden_sources.smartctl.drives | length) == 3 and (.hidden_sources.smartctl.reason | test("^1 smartctl call.s. timed out"))' "$HPS_AUDIT_OUT"
}

@test "a timeout is applied to every smartctl call, the scan included" {
  run grep -c 'timeout "\$HPS_SMARTCTL_TIMEOUT" "\$HPS_SMARTCTL"' "$AUDIT"
  [ "$output" -eq 2 ]
  run grep -E '^[^#]*"\$HPS_SMARTCTL" ' "$AUDIT"
  [[ "$output" != *'  "$HPS_SMARTCTL" -d'* ]]
}
