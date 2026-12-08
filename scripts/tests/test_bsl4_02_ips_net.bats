#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the bridge and the address of the boot server container. bootstrap/scripts/bootstrap-ips-net sets
# IPS_BRIDGE and IPS_CONTAINER_ADDRESS in bootstrap.conf (never IPS_ADDRESS); layer-network makes a bridge of another name with no
# port; bootstrap-ips-prepare probes the DHCP guard on that bridge and writes ips.env naming it and the container's address.

load bsl2_helpers

setup() {
  bsl2_setup
  N="$ROOT/bootstrap/scripts/bootstrap-ips-net"
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  L="$ROOT/bootstrap/scripts/layer-network"
  printf '%s\n' '# written by bootstrap-deploy' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' \
    'BOOT_NIC_MAC=aa:bb:cc:dd:ee:01' 'BOOT_BRIDGE=br-prov' 'KEY_SERVERS="http://k1.local http://k2.local"' 'IPS_IMAGE=hps-ips:1' \
    'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
echo "systemctl $*" >> "$TEST_DIR/calls"
[[ $1 == is-active && -e $TEST_DIR/running ]]
EOF
  cat > "$TEST_DIR/bin/guard" << 'EOF'
#!/bin/bash
echo "guard $*" >> "$TEST_DIR/calls"
echo "${SHIM_GUARD_OUT:-no foreign DHCP server}"
exit "${SHIM_GUARD_RC:-0}"
EOF
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $*" >> "$TEST_DIR/calls"
[[ $1 == image ]] && exit 0
exit 0
EOF
  chmod +x "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/guard" "$TEST_DIR/bin/podman"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl"
  export HPS_IPS_DIR="$TEST_DIR/ipsdir" HPS_GUARD="$TEST_DIR/bin/guard" HPS_NET_DIR="$TEST_DIR/sysnet" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/ips-storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/ips-run"
  mkdir -p "$TEST_DIR/sysnet"
  : > "$TEST_DIR/calls"
  cp -p "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find persist -type f -exec sha256sum {} + | sort -k2); }

# a refusal: exit 3, the line, and nothing written
refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$TEST_DIR/persist/bootstrap.conf.prev" ]
}

@test "a dry run says what it would set and writes nothing" {
  before=$(snap)
  run bash "$N" --bridge br-ips --address 10.9.0.5/24
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-NET bridge=br-ips address=10.9.0.5/24"*"dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [[ "$output" == *"made, with no port, by hps-network.service"* ]]
  [ "$before" == "$(snap)" ]
}

@test "--apply sets the two keys, keeps every other line and IPS_ADDRESS, and keeps the old file as .prev" {
  run bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-NET done"* ]]
  grep -qx 'IPS_BRIDGE=br-ips' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_CONTAINER_ADDRESS=10.9.0.5/24' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_ADDRESS=192.0.2.5' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'KEY_SERVERS="http://k1.local http://k2.local"' "$TEST_DIR/persist/bootstrap.conf"
  [ "$(grep -vE '^(IPS_BRIDGE|IPS_CONTAINER_ADDRESS)=' "$TEST_DIR/persist/bootstrap.conf")" == "$(cat "$TEST_DIR/conf.orig")" ]
  cmp "$TEST_DIR/persist/bootstrap.conf.prev" "$TEST_DIR/conf.orig"
  [ -z "$(find "$TEST_DIR/persist" -name '*.new*')" ]
  # a second run replaces the values and does not add lines
  run bash "$N" --bridge br-two --address 10.9.0.6/24 --apply
  [ "$status" -eq 0 ]
  [ "$(grep -c '^IPS_BRIDGE=' "$TEST_DIR/persist/bootstrap.conf")" -eq 1 ]
  grep -qx 'IPS_BRIDGE=br-two' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_CONTAINER_ADDRESS=10.9.0.6/24' "$TEST_DIR/persist/bootstrap.conf"
}

@test "refused: hps-ips.service running" {
  touch "$TEST_DIR/running"
  refused "hps-ips.service is running" bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply
}

@test "refused: no bootstrap.conf, a bridge that is not br-NAME, an address that is not a.b.c.d/prefix, the layer's own address" {
  refused "--bridge is br-NAME" bash "$N" --bridge eth0 --address 10.9.0.5/24 --apply
  refused "--address is a.b.c.d/prefix" bash "$N" --bridge br-ips --address 10.9.0.5 --apply
  refused "--address is a.b.c.d/prefix" bash "$N" --bridge br-ips --address 10.9.0.300/24 --apply
  refused "is the layer's own address" bash "$N" --bridge br-ips --address 192.0.2.10/24 --apply
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"holds no deployment"* ]]
}

@test "refused: the cluster's boot server address on the boot bridge without --service-address (the cutover form), and the other combinations" {
  refused "CUTOVER form and takes --service-address" bash "$N" --bridge br-prov --address 192.0.2.5/24 --dhcp-ip 192.0.2.5 --apply
  refused "the prefix is that of HOST_ADDRESS" bash "$N" --bridge br-prov --address 192.0.2.77/16 --apply
  refused "--service-address is for the boot bridge" bash "$N" --bridge br-ips --address 10.9.0.5/24 --service-address --apply
}

@test "the cutover form with --service-address is accepted on the boot bridge and leaves IPS_BRIDGE out" {
  run bash "$N" --bridge br-prov --address 192.0.2.5/24 --dhcp-ip 192.0.2.5 --service-address --apply
  [ "$status" -eq 0 ]
  grep -qx 'IPS_CONTAINER_ADDRESS=192.0.2.5/24' "$TEST_DIR/persist/bootstrap.conf"
  ! grep -q '^IPS_BRIDGE=' "$TEST_DIR/persist/bootstrap.conf"
}

@test "a test address that is not the cluster's network_dhcp_ip, or a bridge that is not network_dhcp_iface, is said" {
  run bash "$N" --bridge br-ips --address 10.9.0.5/24 --dhcp-ip 192.0.2.5 --dhcp-iface br-prov
  [ "$status" -eq 0 ]
  [[ "$output" == *"NOTE the container's services bind to network_dhcp_ip of its registry (192.0.2.5), not to 10.9.0.5"* ]]
  [[ "$output" == *"NOTE the container's DHCP and TFTP bind to network_dhcp_iface of its registry (br-prov), not to br-ips"* ]]
  run bash "$N" --bridge br-ips --address 192.0.2.5/24 --dhcp-ip 192.0.2.5 --dhcp-iface br-ips
  [ "$status" -eq 0 ]
  [[ "$output" != *"NOTE"* ]]
}

@test "--default removes both keys" {
  bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply > /dev/null
  run bash "$N" --default --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/persist/bootstrap.conf")" == "$(cat "$TEST_DIR/conf.orig")" ]
}

@test "prepare with no IPS_BRIDGE is today's behaviour: the boot bridge, IPS_ADDRESS with the prefix of HOST_ADDRESS" {
  printf 'x\n' > "$TEST_DIR/persist/ips-image.tar"
  sha=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf 'IPS_IMAGE_SHA256=%s\n' "$sha" >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 0 ]
  grep -q "guard probe --iface br-prov --own-ip 192.0.2.10" "$TEST_DIR/calls"
  [ "$(sed -n 's/^IFACE=//p;s/^ADDRESS=//p' "$HPS_IPS_DIR/ips.env")" == "$(printf 'br-prov\n192.0.2.5/24')" ]
}

@test "prepare on a separate bridge probes the guard on it and writes ips.env naming it and the container's address" {
  printf 'x\n' > "$TEST_DIR/persist/ips-image.tar"
  sha=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf 'IPS_IMAGE_SHA256=%s\n' "$sha" >> "$TEST_DIR/persist/bootstrap.conf"
  bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply > /dev/null
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"the bridge br-ips (IPS_BRIDGE) does not exist"* ]]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  mkdir "$TEST_DIR/sysnet/br-ips"
  run bash "$P"
  [ "$status" -eq 0 ]
  grep -q "guard probe --iface br-ips --own-ip 192.0.2.10" "$TEST_DIR/calls"
  ! grep -q "guard probe --iface br-prov" "$TEST_DIR/calls"
  [ "$(cat "$HPS_IPS_DIR/ips.env")" == "$(printf '%s\n' '# written by bootstrap-ips-prepare from bootstrap.conf at every start' 'IMAGE=hps-ips:1' 'IFACE=br-ips' 'ADDRESS=10.9.0.5/24')" ]
}

@test "prepare: another DHCP server answering on the separate bridge refuses the start, naming that bridge" {
  printf 'x\n' > "$TEST_DIR/persist/ips-image.tar"
  sha=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf 'IPS_IMAGE_SHA256=%s\n' "$sha" >> "$TEST_DIR/persist/bootstrap.conf"
  bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply > /dev/null
  mkdir "$TEST_DIR/sysnet/br-ips"
  SHIM_GUARD_RC=1 SHIM_GUARD_OUT="foreign DHCP server 10.9.0.99" run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"another DHCP server answers on br-ips"*"10.9.0.99"* ]]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
}

@test "prepare: an IPS_CONTAINER_ADDRESS that is not a.b.c.d/prefix is refused" {
  printf 'IPS_CONTAINER_ADDRESS=10.9.0.5\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPS_CONTAINER_ADDRESS is a.b.c.d/prefix"* ]]
}

@test "layer-network makes the container's bridge with no port and no address, and only when IPS_BRIDGE names another bridge" {
  export HPS_NETWORK_DIR="$TEST_DIR/netd" HPS_HOSTNAME_FILE=""
  run bash "$L"
  [ "$status" -eq 0 ]
  [ -f "$TEST_DIR/netd/05-hps-br-prov.netdev" ]
  [ -z "$(find "$TEST_DIR/netd" -name '*br-ips*')" ]
  bash "$N" --bridge br-ips --address 10.9.0.5/24 --apply > /dev/null
  run bash "$L"
  [ "$status" -eq 0 ]
  grep -q '^Name=br-ips$' "$TEST_DIR/netd/05-hps-br-ips.netdev"
  grep -q '^Kind=bridge$' "$TEST_DIR/netd/05-hps-br-ips.netdev"
  ! grep -q 'MACAddress' "$TEST_DIR/netd/05-hps-br-ips.netdev"
  grep -q '^Name=br-ips$' "$TEST_DIR/netd/06-hps-br-ips.network"
  ! grep -q '^Address=' "$TEST_DIR/netd/06-hps-br-ips.network"
  # the boot NIC is a port of the boot bridge only
  [ "$(grep -l 'Bridge=' "$TEST_DIR"/netd/*.network | wc -l)" -eq 1 ]
  grep -q '^Bridge=br-prov$' "$TEST_DIR/netd/05-hps-nic.network"
}

@test "layer-network refuses an IPS_BRIDGE that is not br-NAME and writes nothing" {
  export HPS_NETWORK_DIR="$TEST_DIR/netd" HPS_HOSTNAME_FILE=""
  printf 'IPS_BRIDGE=eth9\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$L"
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPS_BRIDGE is br-NAME"* ]]
  [ ! -d "$TEST_DIR/netd" ]
}
