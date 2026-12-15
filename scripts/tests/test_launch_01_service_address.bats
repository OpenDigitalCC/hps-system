#!/usr/bin/env bats
#
# The movable boot server address and the layout at creation (docs/CLUSTER-CONFIG.md, "The service address"):
# scripts/cluster-bootstrap.sh --service-address, --storage-count and --prov-network (the validation through --check, the keys through
# one real run against a temporary base), bin/hps-service-address against a fake `ip` and a fake `arping`, and the stand-down that
# takes the address off. Nothing here touches a network or a machine.

bats_require_minimum_version 1.5.0

setup_file() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export HPS_SYSTEM_PATH="$ROOT"
  mkdir -p "$BATS_FILE_TMPDIR/bin"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/logger.log"\n' "$BATS_FILE_TMPDIR" > "$BATS_FILE_TMPDIR/bin/logger"
  chmod +x "$BATS_FILE_TMPDIR/bin/logger"
  export PATH="$BATS_FILE_TMPDIR/bin:$PATH"
  export HPS_RESOLV_CONF="$BATS_FILE_TMPDIR/resolv.conf"
  export HPS_BASE="$BATS_FILE_TMPDIR/base"
  # one real run, with every new option: the keys it writes are read by the tests below
  "$ROOT/scripts/cluster-bootstrap.sh" --name lab --dhcp-iface ens9 --network 10.100.1.0/24 --ips-ip 10.100.1.1 \
    --dhcp-range 10.100.1.100-10.100.1.199 --dns-domain lab.hps --service-address 10.100.1.20 \
    --storage-network 10.31.0.0/24 --storage-count 2 --prov-network > "$BATS_FILE_TMPDIR/real.out" 2>&1
}

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/cluster-bootstrap.sh"
  SA="$ROOT/bin/hps-service-address"
  T="$BATS_TEST_TMPDIR"
  BASE=(--name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254)
}

DB() { echo "$BATS_FILE_TMPDIR/base/hps-config/clusters/lab/cluster.db"; }
key() { jq -r . "$(DB)/$1.json"; }

# --- validation, through --check ---

@test "check: a service address shows as the boot server, with the interface's own address beside it" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.2
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot server        192.0.2.2 on eth1 (service address: the container adds it; the interface's own address is 192.0.2.1)"* ]]
  [[ "$output" == *"reserved           none"* ]]
}

@test "check: an address inside the derived static range is reserved, so no host is given it" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.20
  [ "$status" -eq 0 ]
  [[ "$output" == *"static range       192.0.2.10-192.0.2.154"* ]]
  [[ "$output" == *"reserved           192.0.2.20"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --reserve 192.0.2.20,192.0.2.30 --service-address 192.0.2.20
  [[ "$output" == *"reserved           192.0.2.20 192.0.2.30"* ]]
}

@test "check: an address in an explicit static range is reserved too" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --static-range 192.0.2.2-192.0.2.50 --service-address 192.0.2.2
  [ "$status" -eq 0 ]
  [[ "$output" == *"reserved           192.0.2.2"* ]]
}

@test "check: refused when it is the interface's own address, inside the DHCP range, outside the network, not an address, or the network's ends" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.1
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"the address of the interface itself"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.160
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"inside --dhcp-range"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 198.51.100.2
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a usable host address inside 192.0.2.0/24"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.256
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"invalid --service-address"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.255
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --service-address 192.0.2.0
  [ "$status" -eq 1 ]
}

@test "check: without --service-address the plan is today's: the interface's address is the boot server, nothing reserved" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot server        192.0.2.1 on eth1"$'\n'* ]]
  [[ "$output" != *"service address"* ]]
  [[ "$output" == *"reserved           none"* ]]
  [[ "$output" == *"storage network    none"* ]]
}

@test "check: the storage count needs a storage network, 1 to 10, and a /24 for more than one" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-count 2
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"needs --storage-network"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-network 10.31.0.0/24 --storage-count 11
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"1 to 10"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-network 10.31.0.0/24 --storage-count 0
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-network 10.31.0.0/16 --storage-count 2
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"needs a /24"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-network 10.31.0.0/24 --storage-count 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"storage network    10.31.0.0/24 (3 network(s), VLAN 31 up)"* ]]
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --storage-network 10.31.0.0/24
  [[ "$output" == *"(1 network(s)"* ]]
}

@test "check: the layout it will write is shown, and a storage span that reaches the network is refused" {
  run --separate-stderr "$SCRIPT" --check "${BASE[@]}" --prov-network
  [ "$status" -eq 0 ]
  [[ "$output" == *'network layout     {"prov":{"cidr":"192.0.2.0/24","bridge":"br-prov","purpose":"provisioning","uplink":"boot"}}'* ]]
  run --separate-stderr "$SCRIPT" --check --name lab --dhcp-iface eth1 --network 10.31.1.0/24 --ips-ip 10.31.1.1 --dhcp-range 10.31.1.100-10.31.1.199 \
    --storage-network 10.31.0.0/24 --storage-count 3
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"overlaps --network"* ]]
}

# --- one real run: the keys ---

@test "run: the boot server address is the service address in every key that carries it, and the key that records it is written" {
  [ "$(key network_dhcp_ip)" = "10.100.1.20" ]
  [ "$(key network_dhcp_cidr)" = "10.100.1.20/24" ]
  [ "$(key network_syslog_server)" = "10.100.1.20" ]
  [ "$(key network_name_server)" = "10.100.1.20" ]
  [ "$(key network_time_server)" = "10.100.1.20" ]
  [ "$(key network_service_address)" = "10.100.1.20" ]
  [ "$(key network_dhcp_iface)" = "ens9" ]
  [ "$(key network_cidr)" = "10.100.1.0/24" ]
}

@test "run: the service address is in the reserved addresses, because it lies in the static range" {
  [ "$(key network_reserved)" = "10.100.1.20" ]
  [ "$(key network_static_start)" = "10.100.1.10" ]
}

@test "run: the prov layout entry is written, and the storage networks are as many as asked" {
  [ "$(jq -c .prov "$(DB)/network_layout.json")" = '{"cidr":"10.100.1.0/24","bridge":"br-prov","purpose":"provisioning","uplink":"boot"}' ]
  [ "$(key network_storage_count)" = "2" ]
  [ "$(key network_storage_vlan31_subnet)" = "10.31.0.0/24" ]
  [ "$(key network_storage_vlan32_subnet)" = "10.31.1.0/24" ]
  [ "$(key network_storage_vlan32_gateway)" = "10.31.1.1" ]
  [ "$(key network_storage_vlan32_domain)" = "storage2.lab.hps" ]
  [ "$(key network_storage_vlan32_allocated)" = "false" ]
}

@test "run: the key is in the registry catalogue" {
  run "$ROOT/bin/hps-registry-keys" --type cluster network_service_address
  [ "$status" -eq 0 ]
  [ "$output" = "ip" ]
}

# --- hps-service-address, against a fake ip and a fake arping ---

fake_world() {
  CB="$T/config"
  mkdir -p "$CB/system.db" "$CB/clusters/lab/cluster.db" "$T/fakebin"
  printf '"lab"\n' > "$CB/system.db/ACTIVE_CLUSTER.json"
  printf '"192.0.2.2"\n' > "$CB/clusters/lab/cluster.db/network_service_address.json"
  printf '"eth1"\n' > "$CB/clusters/lab/cluster.db/network_dhcp_iface.json"
  printf '"192.0.2.2/24"\n' > "$CB/clusters/lab/cluster.db/network_dhcp_cidr.json"
  printf '2: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1\n' > "$T/addrs"
  : > "$T/ip.log"
  cat > "$T/fakebin/ip" << 'EOF'
#!/bin/bash
# a fake ip: the addresses live in $FAKE_ADDRS; every call is logged
echo "$*" >> "$FAKE_IPLOG"
case "$*" in
  "-4 -o addr show") cat "$FAKE_ADDRS" ;;
  "addr add "*) printf '2: %s    inet %s scope global %s\n' "$5" "$3" "$5" >> "$FAKE_ADDRS" ;;
  "addr del "*) grep -v " inet $3 " "$FAKE_ADDRS" > "$FAKE_ADDRS.new"; mv "$FAKE_ADDRS.new" "$FAKE_ADDRS" ;;
esac
exit 0
EOF
  cat > "$T/fakebin/arping" << 'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_ARPLOG"
exit "$(cat "$FAKE_ARP_RC")"
EOF
  cat > "$T/fakebin/guard" << 'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_ARPLOG"
exit "$(cat "$FAKE_ARP_RC")"
EOF
  chmod +x "$T/fakebin/ip" "$T/fakebin/arping" "$T/fakebin/guard"
  echo 0 > "$T/arp.rc"
  : > "$T/arp.log"
  export HPS_CONFIG_BASE="$CB" HPS_DHCP_IFACE_FILE="$T/none" HPS_SERVICE_ADDRESS_IP="$T/fakebin/ip"
  export FAKE_ADDRS="$T/addrs" FAKE_IPLOG="$T/ip.log" FAKE_ARPLOG="$T/arp.log" FAKE_ARP_RC="$T/arp.rc"
  export HPS_SERVICE_ADDRESS_ARPING="$T/fakebin/arping" HPS_SERVICE_ADDRESS_GUARD="$T/fakebin/guard"
}

@test "ensure: adds the address with a label when no address of the host has it, after arping -D finds nobody" {
  fake_world
  run "$SA" ensure
  [ "$status" -eq 0 ]
  [[ "$output" == *"added the service address 192.0.2.2/24 to eth1 (label eth1:hps)"* ]]
  grep -q '^addr add 192.0.2.2/24 dev eth1 label eth1:hps$' "$T/ip.log"
  [ "$(cat "$T/arp.log")" = "-D -q -c 2 -w 3 -I eth1 192.0.2.2" ]
}

@test "ensure: a container restart finds the address there and adds nothing; a reboot of the host adds it again" {
  fake_world
  run "$SA" ensure
  : > "$T/ip.log"
  : > "$T/arp.log"
  run "$SA" ensure
  [ "$status" -eq 0 ]
  [[ "$output" == *"is on eth1: nothing to add"* ]]
  ! grep -q 'addr add' "$T/ip.log"
  [ ! -s "$T/arp.log" ]
  printf '2: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1\n' > "$T/addrs"
  run "$SA" ensure
  grep -q '^addr add 192.0.2.2/24' "$T/ip.log"
}

@test "ensure: another machine answering is refused with exit 3 and a clear line, and nothing is added" {
  fake_world
  echo 1 > "$T/arp.rc"
  run --separate-stderr "$SA" ensure
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"another machine answers for 192.0.2.2 on eth1 (arping -D): the service address is not added"* ]]
  ! grep -q 'addr add' "$T/ip.log"
}

@test "ensure: a check that cannot run is exit 1 and adds nothing" {
  fake_world
  echo 2 > "$T/arp.rc"
  run --separate-stderr "$SA" ensure
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"could not run"* ]]
  ! grep -q 'addr add' "$T/ip.log"
}

@test "ensure: without arping the holder check of hps-dhcp-guard is the duplicate check: it refuses with exit 3 and passes with 0" {
  fake_world
  # no arping: HPS_SERVICE_ADDRESS_ARPING unset and PATH without one
  unset HPS_SERVICE_ADDRESS_ARPING
  mkdir -p "$T/pathonly"
  for c in bash tr dirname cat grep mv; do ln -s "$(command -v $c)" "$T/pathonly/$c"; done
  PATH="$T/pathonly" run "$BASH" "$SA" ensure --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hps-dhcp-guard holder"* ]]
  [ "$(cat "$T/arp.log")" = "holder --iface eth1 --ip 192.0.2.2" ]
  echo 1 > "$T/arp.rc"
  PATH="$T/pathonly" run "$BASH" "$SA" ensure
  [ "$status" -eq 3 ]
  ! grep -q 'addr add' "$T/ip.log"
}

@test "ensure --dry-run says what it would add and adds nothing" {
  fake_world
  run "$SA" ensure --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"add the service address 192.0.2.2/24 to eth1 (label eth1:hps); no machine answers for it"* ]]
  ! grep -q 'addr add' "$T/ip.log"
}

@test "ensure: a cluster without the key is left alone, silently, with no call" {
  fake_world
  rm "$CB/clusters/lab/cluster.db/network_service_address.json"
  run "$SA" ensure
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$T/ip.log" ]
  run "$SA" remove
  [ -z "$output" ]
  [ ! -s "$T/ip.log" ]
}

@test "ensure: the stand-down mark keeps the address off, and --ignore-standdown (the resume) adds it" {
  fake_world
  : > "$CB/STANDDOWN"
  run "$SA" ensure
  [ "$status" -eq 0 ]
  [[ "$output" == *"is stood down"* ]]
  ! grep -q 'addr add' "$T/ip.log"
  run "$SA" ensure --ignore-standdown
  grep -q '^addr add' "$T/ip.log"
}

@test "ensure: the interface the host gave stands before the cluster key, and a long name gets no label" {
  fake_world
  printf 'abcdefghijkl\n' > "$T/served"
  HPS_DHCP_IFACE_FILE="$T/served" run "$SA" ensure
  [ "$status" -eq 0 ]
  grep -q '^addr add 192.0.2.2/24 dev abcdefghijkl$' "$T/ip.log"
}

@test "remove: takes the address off the interface it is on; a dry run says so and removes nothing" {
  fake_world
  "$SA" ensure > /dev/null
  run "$SA" remove --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"remove the service address 192.0.2.2/24 from eth1"* ]]
  ! grep -q 'addr del' "$T/ip.log"
  run "$SA" remove
  [ "$status" -eq 0 ]
  grep -q '^addr del 192.0.2.2/24 dev eth1$' "$T/ip.log"
  run "$SA" remove
  [[ "$output" == *"not on this host: nothing to remove"* ]]
}

@test "status: key = value lines" {
  fake_world
  run "$SA" status
  [ "$output" = $'service_address=192.0.2.2\ninterface=eth1\nprefix=24\npresent=no' ]
  "$SA" ensure > /dev/null
  run "$SA" status
  [[ "$output" == *"present=yes" ]]
}

@test "usage: a verb is named, and an option belongs to its verb" {
  run -2 --separate-stderr "$SA"
  run -2 --separate-stderr "$SA" frobnicate
  run -2 --separate-stderr "$SA" status --dry-run
  run -2 --separate-stderr "$SA" remove --ignore-standdown
}

# --- the stand-down ---

stand_world() {
  fake_world
  export HPS_STANDDOWN_CONF="$CB/services.conf" HPS_STANDDOWN_SUPERVISORCTL="$T/fakebin/sctl" HPS_STANDDOWN_SERVICE_ADDRESS="$SA"
  printf '[program:dnsmasq]\ncommand=/bin/true\nautostart=true\n' > "$HPS_STANDDOWN_CONF"
  cat > "$T/fakebin/sctl" << 'EOF'
#!/bin/bash
shift 2
case $1 in
  pid) echo 1 ;;
  status) printf '%s   %s   pid 9, uptime 0:01:00\n' "$2" "$(cat "$FAKE_SCTL_STATE" 2> /dev/null || echo RUNNING)" ;;
  stop) echo STOPPED > "$FAKE_SCTL_STATE" ;;
  start) echo RUNNING > "$FAKE_SCTL_STATE" ;;
esac
exit 0
EOF
  chmod +x "$T/fakebin/sctl"
  export FAKE_SCTL_STATE="$T/sctl.state"
  "$SA" ensure > /dev/null
  : > "$T/ip.log"
}

@test "stand-down: the dry run says the service address would be taken off, and takes nothing off" {
  stand_world
  run "$ROOT/bin/hps-ips-standdown" --unfrozen-ok
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-STANDDOWN plan: remove the service address 192.0.2.2/24 from eth1 (after the programs are stopped)"* ]]
  ! grep -q 'addr del' "$T/ip.log"
  [ ! -e "$CB/STANDDOWN" ]
}

@test "stand-down: --apply stops the programs, then takes the address off, and says so" {
  stand_world
  run "$ROOT/bin/hps-ips-standdown" --unfrozen-ok --apply
  [ "$status" -eq 0 ]
  grep -q '^addr del 192.0.2.2/24 dev eth1$' "$T/ip.log"
  [[ "$output" == *"the service address was taken off the interface"* ]]
  run "$SA" status
  [[ "$output" == *"present=no" ]]
}

@test "stand-down: a container start with the mark does not put the address back, and --resume does" {
  stand_world
  "$ROOT/bin/hps-ips-standdown" --unfrozen-ok --apply > /dev/null
  : > "$T/ip.log"
  run "$SA" ensure
  [[ "$output" == *"is stood down"* ]]
  ! grep -q 'addr add' "$T/ip.log"
  run "$ROOT/bin/hps-ips-standdown" --resume
  [[ "$output" == *"plan: add the service address 192.0.2.2/24 to eth1"* ]]
  run "$ROOT/bin/hps-ips-standdown" --resume --apply
  [ "$status" -eq 0 ]
  grep -q '^addr add 192.0.2.2/24' "$T/ip.log"
  [ ! -e "$CB/STANDDOWN" ]
}

@test "stand-down: a resume that finds another machine on the address starts nothing and keeps the mark" {
  stand_world
  "$ROOT/bin/hps-ips-standdown" --unfrozen-ok --apply > /dev/null
  echo 1 > "$T/arp.rc"
  run "$ROOT/bin/hps-ips-standdown" --resume --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED: the service address was not put back on the interface"* ]]
  [ -e "$CB/STANDDOWN" ]
  [ "$(cat "$T/sctl.state")" = STOPPED ]
}

@test "the container's start adds the address before the services are prepared" {
  run grep -n 'supervisor_service_address_ensure\|supervisor_standdown_prepare\|supervisor_prepare_services' "$ROOT/lib/functions.d/supervisor-functions.sh"
  [ "$status" -eq 0 ]
  local a b c
  a=$(grep -n '^  supervisor_standdown_prepare$' "$ROOT/lib/functions.d/supervisor-functions.sh" | cut -d: -f1)
  b=$(grep -n '^  supervisor_service_address_ensure$' "$ROOT/lib/functions.d/supervisor-functions.sh" | cut -d: -f1)
  c=$(grep -n '^  supervisor_prepare_services$' "$ROOT/lib/functions.d/supervisor-functions.sh" | cut -d: -f1)
  [ "$a" -lt "$b" ]
  [ "$b" -lt "$c" ]
}

@test "supervisor_service_address_ensure runs the tool and never fails the start" {
  mkdir -p "$T/sys/bin"
  printf '#!/bin/bash\necho "$HPS_CONFIG_BASE $*" >> "%s/tool.log"\nexit 3\n' "$T" > "$T/sys/bin/hps-service-address"
  chmod +x "$T/sys/bin/hps-service-address"
  run bash -c "hps_log() { echo \"\$1: \$2\" >> '$T/log'; }; hps_get_config() { return 1; }; source '$ROOT/lib/functions.d/supervisor-functions.sh'; HPS_SYSTEM_BASE='$T/sys' HPS_CONFIG_BASE='$T/cb' supervisor_service_address_ensure"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/tool.log")" = "$T/cb ensure" ]
  grep -q '^error: supervisor_service_address_ensure: the service address was not added (exit 3' "$T/log"
}
