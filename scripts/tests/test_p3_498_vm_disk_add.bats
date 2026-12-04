#!/usr/bin/env bats
#
# vm-disk-add: add a disk to a guest that exists, appended, hot-plugged when it runs; a READ-BACK of the guest's disks says whether it is
# there. Stateful virsh shim: the disks of a guest are lines "target bus serial source" in $STATE/disks.<vm>.

bats_require_minimum_version 1.5.0
load p2_30_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-498.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  SCRIPT="$S/vm-disk-add"
  export HPS_DISK_TMP="$TEST_DIR/diskadd" HPS_DEV="$TEST_DIR/dev"
  mkdir -p "$HPS_DEV"
  : > "$HPS_DEV/md-new"
  echo running > "$STATE/domstate.g1"
  echo "vda virtio g1-d1 /dev/md/g1-root" > "$STATE/disks.g1"
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
shift 2  # -c qemu:///system
case "$1" in
  domstate) cat "$STATE/domstate.$2" 2> /dev/null || { echo "error: no domain" >&2; exit 1; } ;;
  dumpxml)
    if [[ "${3:-}" == --xpath ]]; then
      x=$4
      [[ -s "$STATE/disks.$2" ]] || exit 0
      case "$x" in
        "//devices/disk[@device='disk']/target/@dev") while read -r t b s d; do echo " dev=\"$t\""; done < "$STATE/disks.$2" ;;
        "//devices/disk[@device='disk'][1]/target/@bus") read -r t b s d < "$STATE/disks.$2"; echo " bus=\"$b\"" ;;
        "//devices/disk[serial='"*"']/target/@dev") m=${x#*serial=\'}; m=${m%%\'*}; line=$(grep " $m " "$STATE/disks.$2" || true); [[ -z "$line" ]] || { read -r t b s d <<< "$line"; echo " dev=\"$t\""; } ;;
        "//devices/disk[serial='"*"']") m=${x#*serial=\'}; m=${m%%\'*}; line=$(grep " $m " "$STATE/disks.$2" || true); [[ -z "$line" ]] || { read -r t b s d <<< "$line"; echo "<disk type='block'><target dev='$t' bus='$b'/><serial>$s</serial></disk>"; } ;;
      esac
    else
      cat "$STATE/domxml.$2" 2> /dev/null || echo "<domain/>"
    fi ;;
  attach-device)
    [[ -n "${FAKE_ATTACH_RC:-}" ]] && exit "$FAKE_ATTACH_RC"
    t=$(sed -E -n "s/.*<target dev='([a-z]+)'.*/\1/p" "$3"); b=$(sed -E -n "s/.*bus='([a-z]+)'.*/\1/p" "$3" | head -n 1)
    s=$(sed -E -n "s/.*<serial>([^<]+)<.*/\1/p" "$3"); d=$(sed -E -n "s/.*<source dev='([^']+)'.*/\1/p" "$3")
    [[ -n "${FAKE_ATTACH_NOOP:-}" ]] && exit 0   # the lab: it answers and the guest lists nothing new
    echo "$t $b $s $d" >> "$STATE/disks.$2" ;;
esac
SHIM
  chmod +x "$TEST_DIR"/bin/*
}

teardown() { rm -rf "$TEST_DIR"; }

@test "is executable, env shebang, set -euo pipefail, shellcheck clean" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
}

@test "a running guest: the disk is attached live and in the definition, appended as vdb with serial g1-d2, and read back" {
  run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2 --mbps 50
  [ "$status" -eq 0 ]
  [ "$output" = "VM-DISK g1 vdb added g1-d2" ]
  grep -qx "vdb virtio g1-d2 $HPS_DEV/md-new" "$STATE/disks.g1"
  grep -qx "vda virtio g1-d1 /dev/md/g1-root" "$STATE/disks.g1"
  run grep -E "attach-device" "$SHIM_LOG"
  [[ "${lines[0]}" == *"attach-device g1 "*" --live --config"* ]]
}

@test "a shut-off guest: the definition only" {
  echo "shut off" > "$STATE/domstate.g1"
  run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 0 ]
  [ "$output" = "VM-DISK g1 vdb added g1-d2" ]
  run grep -E "attach-device" "$SHIM_LOG"
  [[ "${lines[0]}" == *"--config" ]]
  [[ "${lines[0]}" != *"--live"* ]]
}

@test "a disk that is there under the serial is not added twice" {
  bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  : > "$SHIM_LOG"
  run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 0 ]
  [ "$output" = "VM-DISK g1 vdb already-added g1-d2" ]
  run ! grep "attach-device" "$SHIM_LOG"
}

@test "the position must follow the disks the guest has: refused, nothing attached" {
  run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 3
  [ "$status" -eq 3 ]
  run ! grep "attach-device" "$SHIM_LOG"
  run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 4
  [ "$status" -eq 3 ]
}

@test "the lab case: attach-device answers and the guest lists nothing: exit 1 with the marked failure line" {
  FAKE_ATTACH_NOOP=1 run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"VM-DISK-FAILED g1 vdb the guest lists no disk with the serial g1-d2"* ]]
  [ -z "$output" ]
}

@test "no free slot on a running guest: exit 5, not applied" {
  FAKE_ATTACH_RC=1 run --separate-stderr bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 5 ]
  [[ "$stderr" == *"not applied, nothing changed"* ]]
}

@test "a serial longer than 20 characters keeps its last 20, as vm-define gives it" {
  echo "vda virtio ${HPS_DEV##*/}x /dev/md/x" > "$STATE/disks.long-vm-name-of-thirty-two-c"
  echo running > "$STATE/domstate.long-vm-name-of-thirty-two-c"
  run --separate-stderr bash "$SCRIPT" long-vm-name-of-thirty-two-c "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 0 ]
  [ "$output" = "VM-DISK long-vm-name-of-thirty-two-c vdb added e-of-thirty-two-c-d2" ]
}

@test "a guest that is not defined: exit 4; an odd state: refused; a missing device: refused; bad arguments: usage" {
  run bash "$SCRIPT" nope "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 4 ]
  echo paused > "$STATE/domstate.g1"
  run bash "$SCRIPT" g1 "$HPS_DEV/md-new" --position 2
  [ "$status" -eq 3 ]
  echo running > "$STATE/domstate.g1"
  run bash "$SCRIPT" g1 "$HPS_DEV/absent" --position 2
  [ "$status" -eq 3 ]
  run bash "$SCRIPT" g1 /etc/passwd --position 2
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" g1 "$HPS_DEV/md-new"
  [ "$status" -eq 2 ]
}

@test "--probe changes nothing and says the state, the free slots, the disks and the bus" {
  cat > "$STATE/domxml.g1" <<'XML'
<domain><os><type machine='pc-q35-8.2'>hvm</type></os>
<controller type='pci' index='1' model='pcie-root-port'>
<controller type='pci' index='2' model='pcie-root-port'>
<address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
</domain>
XML
  run --separate-stderr bash "$SCRIPT" --probe g1
  [ "$status" -eq 0 ]
  [ "$output" = "VM-DISK-PROBE g1 running free-slots=1 disks=1 bus=virtio" ]
  run ! grep -E "attach-device" "$SHIM_LOG"
  run bash "$SCRIPT" --probe nope
  [ "$status" -eq 4 ]
}
