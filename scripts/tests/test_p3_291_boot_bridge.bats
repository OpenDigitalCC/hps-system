#!/usr/bin/env bats
#
# The starter carries the boot bridge (docs/BUNDLE.md "The boot bridge"): the kernel line has
# hps.bridge= when the host has the key boot_bridge, as a pinned line does; the bundle's first
# step puts the boot NIC under that bridge through NetworkManager, the stock starter's own
# network, keeping the address; it is idempotent, and when the address does not return it rolls
# back and fails. Shims of ip, nmcli and curl hold a small model of the NIC and the bridge.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-291.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log" NET="$TEST_DIR/net"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/bin" "$NET"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  echo "BOOT_IMAGE=bzImage console=ttyS0 hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.os=x86_64:nixos:26.05 hps.profile=STARTER hps.bridge=br-prov" > "$HPS_CMDLINE"
  export HPS_BRIDGE_WAIT=2 HPS_BRIDGE_ROLLBACK_WAIT=2
  # the model: nic has an address and the stock profile; nmcli changes it
  echo "10.100.1.10/24" > "$NET/nic.addr"
  echo "Wired connection 1" > "$NET/nic.con"
  : > "$NET/nic.master"
  rm -f "$NET/br.addr"
  shims
  # init's helpers, as a harness script: a function of the adapter runs in a shell of its own
  cat > "$TEST_DIR/h.sh" <<'H'
log() { echo "log: $*" >> "$CALLS"; }
run() { echo "+ $*" >> "$CALLS"; "$@"; }
ips_log() { echo "ips: $*" >> "$CALLS"; }
sleep() { :; }
source "$ROOT/node-manager/bundle/adapter/nixos.sh"
"$@"
H
}

teardown() {
  rm -rf "$TEST_DIR"
}

shims() {
  cat > "$TEST_DIR/bin/ip" <<'EOF'
#!/bin/bash
# ip -o link show | ip -o link show dev X | ip -o -4 addr show dev X scope global
case "$*" in
  "-o link show")
    echo "2: enp1s0: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:ff brd ff:ff:ff:ff:ff:ff"
    echo "3: enp2s0: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:00 brd ff:ff:ff:ff:ff:ff"
    if [[ -e "$NET/br.exists" ]]; then
      echo "9: br-prov: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:ff brd ff:ff:ff:ff:ff:ff"
    fi ;;
  "-o link show dev enp1s0") echo "2: enp1s0: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq $(cat "$NET/nic.master") state UP" ;;
  "-o -4 addr show dev enp1s0 scope global") [[ -s "$NET/nic.addr" ]] && echo "2: enp1s0    inet $(cat "$NET/nic.addr") brd 10.100.1.255 scope global enp1s0\       valid_lft forever" ;;
  "-o -4 addr show dev br-prov scope global") [[ -s "$NET/br.addr" ]] && echo "9: br-prov    inet $(cat "$NET/br.addr") brd 10.100.1.255 scope global br-prov\       valid_lft forever" ;;
  *) exit 1 ;;
esac
exit 0
EOF
  cat > "$TEST_DIR/bin/nmcli" <<'EOF'
#!/bin/bash
echo "nmcli $*" >> "$CALLS"
a="$*"; a="${a#-w * }"
case "$a" in
  "-g GENERAL.CONNECTION device show enp1s0") cat "$NET/nic.con" ;;
  "-t general status") [[ -z "${FAKE_NO_NM:-}" ]] || exit 8; echo "connected:full" ;;
  "-t -f DEVICE,TYPE device status") printf 'enp1s0:ethernet\nenp2s0:ethernet\nbr-prov:bridge\nlo:loopback\n' ;;
  "connection add type bridge "*) touch "$NET/br.exists" ;;
  "connection up hps-boot-member")
    # the NIC joins the bridge; the bridge gets the NIC's address back, unless the test says not
    echo "master br-prov" > "$NET/nic.master"; : > "$NET/nic.addr"
    [[ -n "${FAKE_NO_ADDR:-}" ]] || echo "10.100.1.10/24" > "$NET/br.addr" ;;
  "connection delete hps-boot-member"|"connection delete hps-boot-bridge")
    rm -f "$NET/br.exists" "$NET/br.addr"; : > "$NET/nic.master" ;;
  "connection up Wired connection 1 ifname enp1s0"|"device connect enp1s0")
    [[ -n "${FAKE_NO_ROLLBACK_ADDR:-}" ]] || echo "10.100.1.10/24" > "$NET/nic.addr" ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/nmcli"
}

# --- the kernel line -------------------------------------------------------------------

@test "the starter kernel line carries hps.bridge= for a host with boot_bridge, as the pinned line does, and nothing without it" {
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  p1_50_stubs
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  local mac=52:54:00:aa:bb:91 sd="$TEST_DIR/res/starter/nixos/26.05"
  mkdir -p "$sd"; printf k > "$sd/bzImage"; printf i > "$sd/initrd"
  printf '{"schema":"hps-starter/1","cmdline":"init=/nix/store/abc-x/init initrd=initrd lsm=landlock,yama,bpf"}\n' > "$sd/manifest.json"
  p1_50_host "$mac" os_id x86_64:nixos:26.05
  run nixos_starter_boot_lines "$mac" 26.05
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" != *"hps.bridge"* ]]
  p1_50_host "$mac" boot_bridge br-prov
  run nixos_starter_boot_lines "$mac" 26.05
  [[ "${lines[0]}" == *" hps.bridge=br-prov"* ]]
  # a malformed value is left off, as on the pinned line
  p1_50_host "$mac" boot_bridge 'br-x y'
  run nixos_starter_boot_lines "$mac" 26.05
  [[ "${lines[0]}" != *"hps.bridge"* ]]
  # the same text the pinned line makes for the same key
  p1_50_host "$mac" boot_bridge br-prov
  p1_50_manifest pin1 node-converged
  p1_50_host "$mac" system_pin pin1
  run nixos_boot_lines "$mac" node-converged pin1
  [[ "${lines[0]}" == *" hps.bridge=br-prov"* ]]
}

@test "the starter kernel line carries the pinned line's console set, the last one being the one the pinned images end with, and the hostname" {
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  p1_50_stubs
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  local mac=52:54:00:aa:bb:92 sd="$TEST_DIR/res/starter/nixos/26.05"
  mkdir -p "$sd"; printf k > "$sd/bzImage"; printf i > "$sd/initrd"
  printf '{"schema":"hps-starter/1","cmdline":"init=/nix/store/abc-x/init initrd=initrd"}\n' > "$sd/manifest.json"
  p1_50_host "$mac" os_id x86_64:nixos:26.05
  p1_50_host "$mac" HOSTNAME sch-001
  run nixos_starter_boot_lines "$mac" 26.05
  [[ "${lines[0]}" == *" console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 "* ]]
  [[ "${lines[0]}" == *" hps.hostname=sch-001"* ]]
  # the pinned images' own boot.json cmdline ends in the same three, in the same order
  grep -q 'console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8' "$ROOT/nix/modules/hps-common.nix" || grep -q '"console=tty0" "console=ttyS0,115200n8" "console=ttyS1,115200n8"' "$ROOT/nix/modules/hps-common.nix"
}

# --- the capability and the code agree ---------------------------------------------------

@test "lib/starter/nixos.caps lists boot_bridge because the boot line and the bundle do it; alpine.caps does not, and its adapter refuses" {
  grep -qx 'boot_bridge' "$ROOT/lib/starter/nixos.caps"
  ! grep -qx 'boot_bridge' "$ROOT/lib/starter/alpine.caps"
  grep -q 'hps.bridge=' "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  grep -q '^boot_bridge_up()' "$ROOT/node-manager/bundle/adapter/nixos.sh"
  grep -q '^boot_bridge_up()' "$ROOT/node-manager/bundle/adapter/alpine.sh"
  run bash -c "source '$ROOT/node-manager/bundle/adapter/alpine.sh'; log() { echo \"\$*\"; }; boot_bridge_up br-prov aa:bb:cc:dd:ee:ff"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot carry a boot bridge"* ]]
}

# --- the bundle step ---------------------------------------------------------------------

@test "fresh: bridge profile with the NIC's MAC, member profile, stock profile off, both up, the same address on the bridge" {
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 0 ]
  grep -q "^nmcli connection add type bridge ifname br-prov con-name hps-boot-bridge bridge.stp no bridge.mac-address aa:bb:cc:dd:ee:ff ipv4.method auto" "$CALLS"
  # the profile never fails its activation for want of a DHCP answer (2147483647 is infinity)
  grep -q "^nmcli connection add type bridge ifname br-prov .* ipv4.method auto ipv4.dhcp-timeout 2147483647\$" "$CALLS"
  grep -q "^nmcli connection add type bridge-slave ifname enp1s0 master br-prov con-name hps-boot-member" "$CALLS"
  grep -q "^nmcli connection modify Wired connection 1 connection.autoconnect no" "$CALLS"
  # the bridge before the member
  [ "$(grep -n '^nmcli -w 0 connection up hps-boot-bridge' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^nmcli -w 0 connection up hps-boot-member' "$CALLS" | cut -d: -f1)" ]
  # no address is moved by hand
  ! grep -q -E '^(\+ )?ip .*addr (add|del|flush)' "$CALLS"
  grep -q "log: boot bridge: br-prov has 10.100.1.10/24, MAC aa:bb:cc:dd:ee:ff" "$CALLS"
}

@test "fresh: the bridge step leaves the other NICs alone (net_others_off set them aside before it, for every starter host: test_p3_292)" {
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 0 ]
  [ "$(grep -c '^nmcli device set' "$CALLS")" -eq 0 ]
}

@test "already bridged (a bundle-refresh run): success and no network command at all" {
  echo "master br-prov" > "$NET/nic.master"; : > "$NET/nic.addr"; echo "10.100.1.10/24" > "$NET/br.addr"; touch "$NET/br.exists"
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 0 ]
  ! grep -q "^nmcli connection" "$CALLS"
  ! grep -q "^nmcli device set" "$CALLS"
  grep -q "already a member of br-prov" "$CALLS"
}

@test "the address does not return: both profiles deleted, the stock profile back, the step FAILS and says so" {
  export FAKE_NO_ADDR=1
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 1 ]
  grep -q "^nmcli connection delete hps-boot-member" "$CALLS"
  grep -q "^nmcli connection delete hps-boot-bridge" "$CALLS"
  grep -q "^nmcli connection modify Wired connection 1 connection.autoconnect yes" "$CALLS"
  grep -q "^nmcli -w 20 connection up Wired connection 1 ifname enp1s0" "$CALLS"
  grep -q "log: rolled back: enp1s0 has 10.100.1.10/24 again; the boot bridge is NOT in place" "$CALLS"
  grep -q "ips: error: boot bridge rolled back" "$CALLS"
  # the other NICs are left as they were: nothing was set unmanaged
  ! grep -q "^nmcli device set" "$CALLS"
}

@test "rollback that cannot bring the address back is said loudly (host may be unreachable)" {
  export FAKE_NO_ADDR=1 FAKE_NO_ROLLBACK_ADDR=1
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 1 ]
  grep -q "THIS HOST MAY BE UNREACHABLE" "$CALLS"
  grep -q "ips: error: boot bridge rollback did not bring 10.100.1.10/24 back" "$CALLS"
}

@test "a NIC with no address, or no NIC with the MAC: refused before anything changes" {
  : > "$NET/nic.addr"
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 1 ]
  ! grep -q "^nmcli connection" "$CALLS"
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov 00:11:22:33:44:55
  [ "$status" -eq 1 ]
  grep -q "no interface carries the boot MAC 00:11:22:33:44:55" "$CALLS"
}

# --- the role step and its place in the sequence ---------------------------------------------

@test "role_boot_bridge: no hps.bridge is a no-op; a malformed one is ignored; a good one calls the adapter with the booted MAC" {
  cat > "$TEST_DIR/r.sh" <<'R'
log() { echo "log: $*" >> "$CALLS"; }
source "$ROOT/node-manager/bundle/role"
cmdline_value() { local w; for w in $(cat "$HPS_CMDLINE"); do [[ "$w" == "$1="* ]] && { printf '%s\n' "${w#"$1"=}"; return 0; }; done; return 1; }
boot_bridge_up() { echo "adapter $*" >> "$CALLS"; }
role_boot_bridge
R
  sed -i 's/ hps.bridge=br-prov//' "$HPS_CMDLINE"
  run bash "$TEST_DIR/r.sh"
  [ "$status" -eq 0 ]
  ! grep -q "^adapter" "$CALLS"
  sed -i 's/$/ hps.bridge=br-x_y/' "$HPS_CMDLINE"
  run bash "$TEST_DIR/r.sh"
  [ "$status" -eq 0 ]
  ! grep -q "^adapter" "$CALLS"
  echo "hps.ips=10.9.9.9 hps.mac=AA:BB:CC:DD:EE:FF hps.bridge=br-prov" > "$HPS_CMDLINE"
  run bash "$TEST_DIR/r.sh"
  [ "$status" -eq 0 ]
  grep -q "^adapter br-prov aa:bb:cc:dd:ee:ff" "$CALLS"
}

@test "init runs the boot bridge step before anything that fetches, pairs or needs the bridge" {
  local init="$ROOT/node-manager/bundle/init"
  local bb sy pk pr
  bb="$(grep -n 'role_try "boot bridge" role_boot_bridge' "$init" | head -1 | cut -d: -f1)"
  sy="$(grep -n '^init_run "sysadmin" step_sysadmin$' "$init" | cut -d: -f1)"
  pk="$(grep -n '^init_run "packages" step_packages$' "$init" | cut -d: -f1)"
  pr="$(grep -n '^role_pre$' "$init" | cut -d: -f1)"
  [ -n "$bb" ] && [ "$bb" -lt "$sy" ] && [ "$bb" -lt "$pk" ] && [ "$bb" -lt "$pr" ]
}

@test "NetworkManager not answering (networkd, dhcpcd or nothing else holds the lease): refused before anything changes, said loudly" {
  export FAKE_NO_NM=1
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  [ "$status" -eq 1 ]
  grep -q "NetworkManager does not answer" "$CALLS"
  ! grep -q "^nmcli connection" "$CALLS"
}
