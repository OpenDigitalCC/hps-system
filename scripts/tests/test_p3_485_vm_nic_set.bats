#!/usr/bin/env bats
#
# vm-nic-set: move a card of a guest to another bridge (link down, update-device --live and --config with the card's own
# element, link up), add a card, remove a card. Stateful virsh shim: the cards of a guest are lines "mac bridge mtu" in $STATE/cards.<vm>.

bats_require_minimum_version 1.5.0
load p2_30_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-485.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  SCRIPT="$S/vm-nic-set"
  export HPS_NIC_TMP="$TEST_DIR/nic" HPS_SYS_NET="$TEST_DIR/sys"
  mkdir -p "$HPS_SYS_NET/br-a" "$HPS_SYS_NET/br-b" "$HPS_SYS_NET/br-j"
  echo 1500 > "$HPS_SYS_NET/br-a/mtu"; echo 1500 > "$HPS_SYS_NET/br-b/mtu"; echo 9000 > "$HPS_SYS_NET/br-j/mtu"
  echo running > "$STATE/domstate.g1"
  echo "52:54:00:00:00:01 br-a 1500" > "$STATE/cards.g1"
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
shift 2  # -c qemu:///system
case "$1" in
  domstate) cat "$STATE/domstate.$2" 2> /dev/null || { echo "error: no domain" >&2; exit 1; } ;;
  dumpxml)
    if [[ "${3:-}" == --xpath ]]; then
      m=$(printf '%s' "$4" | sed -E "s/.*@address='([^']+)'.*/\1/")
      line=$(grep "^$m " "$STATE/cards.$2" || true)
      [[ -n "$line" ]] || exit 0
      read -r mac br mtu <<< "$line"
      if [[ -n "${FAKE_DUMP_NOBRIDGE:-}" && -e "$STATE/updated" ]]; then   # the lab: after update-device the card's dump has no <source bridge>
        printf "<interface type='bridge'>\n  <mac address='%s'/>\n  <target dev='vnet0'/>\n  <model type='virtio'/>\n</interface>\n" "$mac"; exit 0
      fi
      printf "<interface type='bridge'>\n  <mac address='%s'/>\n  <source bridge='%s'/>\n  <target dev='vnet0'/>\n  <model type='virtio'/>\n  <mtu size='%s'/>\n</interface>\n" "$mac" "$br" "$mtu"
    else
      cat "$STATE/domxml.$2" 2> /dev/null || echo "<domain/>"
    fi ;;
  domif-setlink) ;;
  update-device)
    [[ -n "${FAKE_UPDATE_RC:-}" && "$4" == --live ]] && { echo "error: ${FAKE_UPDATE_ERR:-internal error: unable to execute QEMU command}" >&2; exit "$FAKE_UPDATE_RC"; }
    [[ -n "${FAKE_UPDATE_NOOP:-}" ]] && exit 0   # the lab: it answers, and the guest's card stays where it was
    if [[ "$4" == --live ]]; then   # libvirt moves the tap (virNetDevTapReattachBridge)
      br2=$(sed -E -n "s/.*<source bridge='([^']+)'.*/\1/p" "$3"); ln -sfn "../$br2" "$HPS_SYS_NET/vnet0/master"; : > "$STATE/updated"
    fi
    m=$(sed -E -n "s/.*<mac address='([^']+)'.*/\1/p" "$3"); br=$(sed -E -n "s/.*<source bridge='([^']+)'.*/\1/p" "$3"); mt=$(sed -E -n "s/.*<mtu size='([0-9]+)'.*/\1/p" "$3")
    grep -v "^$m " "$STATE/cards.$2" > "$STATE/c.new" || true; echo "$m $br $mt" >> "$STATE/c.new"; mv "$STATE/c.new" "$STATE/cards.$2" ;;
  attach-device)
    [[ -n "${FAKE_ATTACH_RC:-}" ]] && exit "$FAKE_ATTACH_RC"
    m=$(sed -E -n "s/.*<mac address='([^']+)'.*/\1/p" "$3"); br=$(sed -E -n "s/.*<source bridge='([^']+)'.*/\1/p" "$3"); mt=$(sed -E -n "s/.*<mtu size='([0-9]+)'.*/\1/p" "$3")
    echo "$m $br $mt" >> "$STATE/cards.$2" ;;
  detach-device)
    m=$(sed -E -n "s/.*<mac address='([^']+)'.*/\1/p" "$3")
    grep -v "^$m " "$STATE/cards.$2" > "$STATE/c.new" || true; mv "$STATE/c.new" "$STATE/cards.$2" ;;
esac
SHIM
  mkdir -p "$HPS_SYS_NET/vnet0"; ln -sfn ../br-a "$HPS_SYS_NET/vnet0/master"
  cat > "$TEST_DIR/bin/ip" <<'SHIM'
#!/usr/bin/env bash
echo "ip $*" >> "$SHIM_LOG"
[[ -n "${FAKE_IP_RC:-}" ]] && { echo "RTNETLINK answers: ${FAKE_IP_ERR:-Operation not supported}" >&2; exit "$FAKE_IP_RC"; }
# ip link set dev <tap> master <bridge>
ln -sfn "../$6" "$HPS_SYS_NET/$4/master"
SHIM
  export HPS_IP="$TEST_DIR/bin/ip"
  chmod +x "$TEST_DIR"/bin/*
}

teardown() { rm -rf "$TEST_DIR"; }

@test "is executable, env shebang, set -euo pipefail, shellcheck clean" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
}

@test "move of a running guest: link down, live update, config update, link up; the card keeps its MAC and place" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 moved br-b" ]
  grep -qx "52:54:00:00:00:01 br-b 1500" "$STATE/cards.g1"
  run grep -n -E "domif-setlink|update-device" "$SHIM_LOG"
  [[ "${lines[0]}" == *"domif-setlink g1 52:54:00:00:00:01 down"* ]]
  [[ "${lines[1]}" == *"update-device g1 "*" --live"* ]]
  [[ "${lines[2]}" == *"update-device g1 "*" --config"* ]]
  [[ "${lines[3]}" == *"domif-setlink g1 52:54:00:00:00:01 up"* ]]
  run ! grep -E "detach-device|attach-device" "$SHIM_LOG"
}

@test "move to the bridge the card is on is a no-op" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-a
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 already-on br-a" ]
  run ! grep -E "update-device|setlink" "$SHIM_LOG"
}

@test "move of a running guest to a bridge with another MTU is not applied, nothing changed (exit 5)" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-j
  [ "$status" -eq 5 ]
  grep -qx "52:54:00:00:00:01 br-a 1500" "$STATE/cards.g1"
  run ! grep -E "update-device|setlink" "$SHIM_LOG"
}

@test "a live update that fails, and a tap that cannot be moved either, puts the link up again on the old bridge (exit 1)" {
  FAKE_UPDATE_RC=1 FAKE_IP_RC=1 run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 1 ]
  grep -qx "52:54:00:00:00:01 br-a 1500" "$STATE/cards.g1"
  [ "$(grep -c 'domif-setlink g1 52:54:00:00:00:01 up' "$SHIM_LOG")" -eq 1 ]
}

@test "move of a shut-off guest changes its definition only, with the new bridge's MTU" {
  echo "shut off" > "$STATE/domstate.g1"
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-j
  [ "$status" -eq 0 ]
  grep -qx "52:54:00:00:00:01 br-j 9000" "$STATE/cards.g1"
  run ! grep -E -- "--live|setlink" "$SHIM_LOG"
}

@test "add plugs a new card live and in the definition; no free slot is exit 5 with nothing changed" {
  run --separate-stderr bash "$SCRIPT" g1 add 52:54:00:00:00:02 br-b
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:02 added br-b" ]
  grep -qx "52:54:00:00:00:02 br-b 1500" "$STATE/cards.g1"
  grep -q "attach-device g1 .* --live --config" "$SHIM_LOG"
  FAKE_ATTACH_RC=1 run --separate-stderr bash "$SCRIPT" g1 add 52:54:00:00:00:03 br-b
  [ "$status" -eq 5 ]
  run ! grep -q "^52:54:00:00:00:03" "$STATE/cards.g1"
}

@test "add of a card that is there is a no-op; remove detaches live and in the definition" {
  run --separate-stderr bash "$SCRIPT" g1 add 52:54:00:00:00:01 br-b
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 already-added" ]
  run --separate-stderr bash "$SCRIPT" g1 remove 52:54:00:00:00:01
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 removed" ]
  grep -q "detach-device g1 .* --live --config" "$SHIM_LOG"
  run --separate-stderr bash "$SCRIPT" g1 remove 52:54:00:00:00:01
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 already-removed" ]
}

@test "refusals: no such card (3), no such bridge (3), a guest that is paused (3), not defined (4), bad arguments (2)" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:09 br-b
  [ "$status" -eq 3 ]
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-none
  [ "$status" -eq 3 ]
  echo paused > "$STATE/domstate.g1"
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 3 ]
  run --separate-stderr bash "$SCRIPT" nope move 52:54:00:00:00:01 br-b
  [ "$status" -eq 4 ]
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" g1 move notamac br-b
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" g1 swap 52:54:00:00:00:01 br-b
  [ "$status" -eq 2 ]
}

@test "--probe changes nothing and counts the free PCIe root ports of a q35 guest" {
  cat > "$STATE/domxml.g1" <<'XML'
<domain><os><type machine='pc-q35-9.0'>hvm</type></os><devices>
<controller type='pci' index='1' model='pcie-root-port'>
<controller type='pci' index='2' model='pcie-root-port'>
<controller type='pci' index='3' model='pcie-root-port'>
<interface type='bridge'><address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/></interface>
<disk><address type='pci' domain='0x0000' bus='0x0a' slot='0x00' function='0x0'/></disk>
</devices></domain>
XML
  run --separate-stderr bash "$SCRIPT" --probe g1
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC-PROBE g1 running free-slots=2" ]
  run ! grep -E "update-device|attach-device|detach-device|setlink" "$SHIM_LOG"
}

@test "--probe: no root ports to count is unknown, or none on a q35 guest; not defined is 4; usage is 2" {
  run --separate-stderr bash "$SCRIPT" --probe g1
  [ "$output" = "VM-NIC-PROBE g1 running free-slots=unknown" ]
  echo "<domain><os><type machine='pc-q35-9.0'>hvm</type></os></domain>" > "$STATE/domxml.g1"
  run --separate-stderr bash "$SCRIPT" --probe g1
  [ "$output" = "VM-NIC-PROBE g1 running free-slots=0" ]
  run --separate-stderr bash "$SCRIPT" --probe nope
  [ "$status" -eq 4 ]
  run --separate-stderr bash "$SCRIPT" --probe
  [ "$status" -eq 2 ]
}

@test "a live move the guest did not take (update-device answers 0, the card stays) is exit 1, no 'moved' line, VM-NIC-FAILED last" {
  FAKE_UPDATE_NOOP=1 FAKE_IP_RC=1 run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 1 ]
  [[ "$output" != *moved* ]]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-NIC-FAILED g1 52:54:00:00:00:01 the card is not on br-b: tap vnet0 is on br-a, libvirt shows br-a"* ]]
  grep -qx "52:54:00:00:00:01 br-a 1500" "$STATE/cards.g1"
}

@test "a live move the guest took is read back and says moved <bridge>" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 moved br-b" ]
  [ "$(grep -c 'dumpxml g1 --xpath' "$SHIM_LOG")" -ge 2 ]
}

@test "(c) the failure line carries libvirt's own error, the ip error and the bridge the tap is really on" {
  FAKE_UPDATE_RC=1 FAKE_UPDATE_ERR="internal error: unable to execute QEMU command 'netdev_add': bridge helper failed" FAKE_IP_RC=2 FAKE_IP_ERR="Cannot find device vnet0" run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 1 ]
  last=$(tail -n 1 <<< "$stderr")
  [[ "$last" == "VM-NIC-FAILED g1 52:54:00:00:00:01 the card is not on br-b: tap vnet0 is on br-a, libvirt shows br-a; update-device said: internal error: unable to execute QEMU command 'netdev_add': bridge helper failed; ip link said: RTNETLINK answers: Cannot find device vnet0" ]]
  [ "$(grep -c 'domif-setlink g1 52:54:00:00:00:01 up' "$SHIM_LOG")" -eq 1 ]
}

@test "update-device answers and the tap does not move: ip link set moves it, the method is said, the persistent definition follows" {
  FAKE_UPDATE_NOOP=1 run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 moved br-b" ]
  [[ "$stderr" == *"VM-NIC-METHOD g1 52:54:00:00:00:01 ip-link"* ]]
  grep -q "^ip link set dev vnet0 master br-b" "$SHIM_LOG"
  [ "$(basename "$(readlink "$HPS_SYS_NET/vnet0/master")")" = br-b ]
  grep -q "update-device g1 .* --config" "$SHIM_LOG"
}

@test "update-device fails (libvirt refuses) and ip link set moves the tap: moved by ip-link" {
  FAKE_UPDATE_RC=1 run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"VM-NIC-METHOD g1 52:54:00:00:00:01 ip-link"* ]]
  [[ "$stderr" == *"update-device --live failed: internal error"* ]]
}

@test "update-device moves the tap and its answer is used as is: method update-device, no ip" {
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"VM-NIC-METHOD g1 52:54:00:00:00:01 update-device"* ]]
  run ! grep -q "^ip " "$SHIM_LOG"
}

@test "the lab's case: libvirt's dump has no bridge after the update, the kernel has the tap on the new one: moved (the kernel is the evidence)" {
  FAKE_DUMP_NOBRIDGE=1 run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  [ "$output" = "VM-NIC g1 52:54:00:00:00:01 moved br-b" ]
  [[ "$stderr" == *"libvirt's live view names no bridge"* ]]
}

@test "the element sent live is the card's own: its target, alias and address stay, only the bridge changes; the persistent one has no target or alias" {
  cat > "$TEST_DIR/bin/virsh.keep" <<'SH'
SH
  sed -i "s|update-device)|update-device)\n    cp \"\$3\" \"\$STATE/sent.\$4\" 2>/dev/null \|\| true|" "$TEST_DIR/bin/virsh"
  run --separate-stderr bash "$SCRIPT" g1 move 52:54:00:00:00:01 br-b
  [ "$status" -eq 0 ]
  grep -q "<target dev='vnet0'/>" "$STATE/sent.--live"
  grep -q "<source bridge='br-b'/>" "$STATE/sent.--live"
  ! grep -q "<target dev=" "$STATE/sent.--config"
  grep -q "<source bridge='br-b'/>" "$STATE/sent.--config"
}
