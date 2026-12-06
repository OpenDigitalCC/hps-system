#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 2: bootstrap/scripts/layer-network (the boot bridge from bootstrap.conf) and
# bootstrap/scripts/layer-init (what the BASE role steps do, done by the layer for itself).

load bsl2_helpers

setup() {
  bsl2_setup
  N="$ROOT/bootstrap/scripts/layer-network"
  I="$ROOT/bootstrap/scripts/layer-init"
  export HPS_NETWORK_DIR="$TEST_DIR/net" HPS_HOSTNAME_FILE="$TEST_DIR/hostname"
  CONF_F="$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/hostname" << 'EOF'
#!/bin/bash
echo "hostname $*" >> "$TEST_DIR/calls"
EOF
  chmod +x "$TEST_DIR/bin/hostname"
}

teardown() { bsl2_teardown; }

conf() { printf '%s\n' "$@" > "$CONF_F"; }

good_conf() {
  conf 'HOST_ADDRESS=192.0.2.10/24' 'HOST_GATEWAY=192.0.2.1' 'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' 'HOST_NAME=bsl1'
}

@test "layer-network with no bootstrap.conf writes nothing and exits 0 (DHCP)" {
  run bash "$N"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_DIR/net" ]
}

@test "layer-network with a conf that names no address and no NIC writes nothing" {
  conf 'HOST_NAME=bsl1'
  run bash "$N"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_DIR/net" ]
}

@test "layer-network writes the bridge, the NIC port, the address and the route, and sets the name" {
  good_conf
  run bash "$N"
  [ "$status" -eq 0 ]
  grep -q '^Name=br-prov$' "$TEST_DIR/net/05-hps-br-prov.netdev"
  grep -q '^MACAddress=aa:bb:cc:dd:ee:01$' "$TEST_DIR/net/05-hps-br-prov.netdev"
  grep -q '^MACAddress=aa:bb:cc:dd:ee:01$' "$TEST_DIR/net/05-hps-nic.network"
  grep -q '^Bridge=br-prov$' "$TEST_DIR/net/05-hps-nic.network"
  grep -q '^Address=192.0.2.10/24$' "$TEST_DIR/net/06-hps-br-prov.network"
  grep -q '^Gateway=192.0.2.1$' "$TEST_DIR/net/06-hps-br-prov.network"
  [ "$(cat "$TEST_DIR/hostname")" == bsl1 ]
}

@test "layer-network without a gateway writes no route; a named bridge is used" {
  conf 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' 'BOOT_BRIDGE=br-lab'
  run bash "$N"
  [ "$status" -eq 0 ]
  ! grep -q Gateway "$TEST_DIR/net/06-hps-br-lab.network"
  [ -f "$TEST_DIR/net/05-hps-br-lab.netdev" ]
}

@test "layer-network refuses each bad value (exit 3) and writes nothing" {
  local bad
  for bad in 'HOST_ADDRESS=192.0.2.10' 'HOST_ADDRESS=192.0.2.10/31' 'HOST_ADDRESS=300.0.2.10/24' 'BOOT_NIC_MAC=AA:BB:CC:DD:EE:01' \
    'BOOT_BRIDGE=eth0' 'HOST_GATEWAY=gw' 'HOST_NAME=Bad_Name'; do
    rm -rf "$TEST_DIR/net"
    good_conf
    k=${bad%%=*}
    grep -v "^$k=" "$CONF_F" > "$CONF_F.n"
    echo "$bad" >> "$CONF_F.n"
    mv "$CONF_F.n" "$CONF_F"
    run bash "$N"
    [ "$status" -eq 3 ] || { echo "$bad: status $status"; return 1; }
    [ ! -e "$TEST_DIR/net" ] || { echo "$bad: wrote files"; return 1; }
  done
}

@test "layer-network refuses an address without a NIC and a NIC without an address" {
  conf 'HOST_ADDRESS=192.0.2.10/24'
  run bash "$N"
  [ "$status" -eq 3 ]
  conf 'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01'
  run bash "$N"
  [ "$status" -eq 3 ]
}

@test "layer-network refuses a conf that is not NAME=value, and a name set twice" {
  conf 'HOST_ADDRESS=$(reboot)'
  run bash "$N"
  [ "$status" -eq 3 ]
  conf 'HOST_NAME=a' 'HOST_NAME=b'
  run bash "$N"
  [ "$status" -eq 3 ]
  [[ "$output" == *"set twice"* ]]
}

# ---- layer-init

init_setup() {
  export HPS_RUN_DIR="$TEST_DIR/run-hps" HPS_OVMF_DIR="$TEST_DIR/ovmf" HPS_MODPROBE_DIR="$TEST_DIR/modprobe.d" \
    HPS_CPUINFO="$TEST_DIR/cpuinfo" HPS_DEFAULTS="$TEST_DIR/defaults" HPS_SBIN="$TEST_DIR/sbin" HPS_LIBVIRT_LOG_DIR="$TEST_DIR/log"
  mkdir -p "$TEST_DIR/sbin"
  printf 'vendor_id\t: GenuineIntel\n' > "$HPS_CPUINFO"
  : > "$TEST_DIR/OVMF_CODE.fd"
  : > "$TEST_DIR/OVMF_VARS.fd"
  printf 'HPS_OVMF_CODE=%s\nHPS_OVMF_VARS=%s\n' "$TEST_DIR/OVMF_CODE.fd" "$TEST_DIR/OVMF_VARS.fd" > "$HPS_DEFAULTS"
  cat > "$HPS_SBIN/host-reserve-apply" << 'EOF'
#!/bin/bash
echo "host-reserve-apply run=$HPS_RUN_DIR" >> "$TEST_DIR/calls"
mkdir -p "$HPS_RUN_DIR"
echo applied > "$HPS_RUN_DIR/host-reserve"
EOF
  cat > "$TEST_DIR/bin/modprobe" << 'EOF'
#!/bin/bash
echo "modprobe $*" >> "$TEST_DIR/calls"
[[ -n ${SHIM_MODPROBE_FAIL:-} && $1 == "$SHIM_MODPROBE_FAIL" ]] && exit 1
exit 0
EOF
  chmod +x "$HPS_SBIN/host-reserve-apply" "$TEST_DIR/bin/modprobe"
}

@test "layer-init does every step: run dir, modules with nested on, OVMF links, log dir, host reserve" {
  init_setup
  run bash "$I"
  [ "$status" -eq 0 ]
  [ -d "$HPS_RUN_DIR" ]
  [ -f "$HPS_RUN_DIR/host-reserve" ]
  grep -q '^options kvm_intel nested=1$' "$HPS_MODPROBE_DIR/hps-kvm.conf"
  grep -q 'modprobe kvm_intel' "$TEST_DIR/calls"
  grep -q 'modprobe vhost_net' "$TEST_DIR/calls"
  [ "$(readlink "$HPS_OVMF_DIR/edk2-x86_64-code.fd")" == "$TEST_DIR/OVMF_CODE.fd" ]
  [ "$(readlink "$HPS_OVMF_DIR/edk2-i386-vars.fd")" == "$TEST_DIR/OVMF_VARS.fd" ]
  [ -d "$HPS_LIBVIRT_LOG_DIR" ]
}

@test "layer-init uses kvm_amd on an AMD CPU and nested=0 when KVM_NESTED=no" {
  init_setup
  printf 'vendor_id\t: AuthenticAMD\n' > "$HPS_CPUINFO"
  conf 'KVM_NESTED=no'
  run bash "$I"
  [ "$status" -eq 0 ]
  grep -q '^options kvm_amd nested=0$' "$HPS_MODPROBE_DIR/hps-kvm.conf"
}

@test "layer-init with an unreadable KVM_NESTED value falls back to yes and says so" {
  init_setup
  conf 'KVM_NESTED=maybe'
  run bash "$I"
  [[ "$output" == *"KVM_NESTED 'maybe' is yes or no"* ]]
  grep -q 'nested=1' "$HPS_MODPROBE_DIR/hps-kvm.conf"
}

@test "layer-init: a failed step is said, the others still run, exit 1" {
  init_setup
  rm "$TEST_DIR/OVMF_CODE.fd"
  run bash "$I"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: the OVMF firmware links"* ]]
  [[ "$output" == *"failed steps: the OVMF firmware links"* ]]
  [ -f "$HPS_RUN_DIR/host-reserve" ]
  [ -d "$HPS_LIBVIRT_LOG_DIR" ]
}

@test "layer-init fails when host-reserve-apply is missing, and when the KVM module will not load" {
  init_setup
  rm "$HPS_SBIN/host-reserve-apply"
  run bash "$I"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: host reserve"* ]]
  init_setup
  SHIM_MODPROBE_FAIL=kvm_intel run bash "$I"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: kernel modules"* ]]
}
