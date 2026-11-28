#!/usr/bin/env bats
#
# A starter host never keeps an address, a route or DNS from a NIC that is not the boot NIC
# (docs/BUNDLE.md "Other NICs"): the first step of init, role_other_nics -> the NixOS adapter's
# net_others_off, runs for every starter host (with a bridge or without one). Shims of ip and
# nmcli hold a small model of six NICs: the boot NIC, a foreign NIC that took a lease and the
# default route from a home LAN, a foreign NIC with no address, a bridge port, and (not
# physical) the boot bridge, a guest tap and a VLAN device.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-292.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log" NET="$TEST_DIR/net"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/bin" "$NET" "$TEST_DIR/sysnet" "$TEST_DIR/root"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_ROOT="$TEST_DIR/root" HPS_SYS_NET="$TEST_DIR/sysnet"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  echo "BOOT_IMAGE=bzImage hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.os=x86_64:nixos:26.05 hps.profile=STARTER" > "$HPS_CMDLINE"
  : > "$NET/links"
  # physical: the kernel's device link and type 1 (Ethernet); the others have no device link
  dev enp1s0 aa:bb:cc:dd:ee:ff physical
  dev enp2s0 aa:bb:cc:00:00:02 physical
  dev enp3s0 aa:bb:cc:00:00:03 physical
  dev enp4s0 aa:bb:cc:00:00:04 physical
  dev vnet0 fe:54:00:00:00:09
  dev enp1s0.100 aa:bb:cc:dd:ee:ff
  echo "10.100.1.10/24" > "$NET/enp1s0.addr"
  echo "192.168.1.55/24" > "$NET/enp2s0.addr"
  echo "br-mgmt" > "$NET/enp4s0.master"
  printf 'default via 10.100.1.1 dev enp1s0\n' > "$NET/routes4"
  printf 'default via 192.168.1.1 dev enp2s0 metric 50\n' >> "$NET/routes4"
  : > "$NET/routes6"
  echo "192.168.1.1" > "$NET/enp2s0.dns"
  shims
  cat > "$TEST_DIR/h.sh" <<'H'
log() { echo "log: $*" >> "$CALLS"; }
run() { echo "+ $*" >> "$CALLS"; "$@"; }
ips_log() { echo "ips: $*" >> "$CALLS"; }
# sleep: counted, and, when FAKE_ADDR_AFTER=<n>, the boot NIC gets its lease at the n-th second
sleep() {
  local n=0
  [[ -s "$TEST_DIR/slept" ]] && n=$(cat "$TEST_DIR/slept")
  n=$((n + 1))
  echo "$n" > "$TEST_DIR/slept"
  if [[ -n "${FAKE_ADDR_AFTER:-}" && "$n" -ge "$FAKE_ADDR_AFTER" ]]; then echo "10.11.0.15/24" > "$NET/enp1s0.addr"; fi
}
source "$ROOT/node-manager/bundle/adapter/nixos.sh"
"$@"
H
}

teardown() {
  rm -rf "$TEST_DIR"
}

# dev <name> <mac> [physical]
dev() {
  printf '%s %s\n' "$1" "$2" >> "$NET/links"
  if [[ "${3:-}" == physical ]]; then
    mkdir -p "$TEST_DIR/sysnet/$1/device"
    echo 1 > "$TEST_DIR/sysnet/$1/type"
  else
    mkdir -p "$TEST_DIR/sysnet/$1"
    echo 1 > "$TEST_DIR/sysnet/$1/type"
  fi
  echo "$2" > "$TEST_DIR/sysnet/$1/address"
}

shims() {
  cat > "$TEST_DIR/bin/ip" <<'EOF'
#!/bin/bash
echo "ip $*" >> "$CALLS"
i=1
case "$*" in
  "-o link show")
    while read -r n m; do
      echo "$i: $n: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\\    link/ether $m brd ff:ff:ff:ff:ff:ff"
      i=$((i + 1))
    done < "$NET/links" ;;
  "-o link show dev "*)
    n="${*: -1}"
    echo "2: $n: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq $( [[ -s "$NET/$n.master" ]] && echo "master $(cat "$NET/$n.master")" ) state UP" ;;
  "addr flush dev "*) : > "$NET/${*: -1}.addr" ;;
  "-4 route flush dev "*) n="${*: -1}"; grep -v " dev $n\( \|\$\)" "$NET/routes4" > "$NET/r.new" || true; mv "$NET/r.new" "$NET/routes4" ;;
  "-6 route flush dev "*) : ;;
  "link set dev "*" down") echo down > "$NET/$4.state" ;;
  "-o addr show dev "*" scope global") n="$5"; [[ -s "$NET/$n.addr" ]] && echo "2: $n    inet $(cat "$NET/$n.addr") scope global $n" ;;
  "-o -4 addr show dev "*" scope global") n="$6"; [[ -s "$NET/$n.addr" ]] && echo "2: $n    inet $(cat "$NET/$n.addr") scope global $n" ;;
  "-o -4 route show default") cat "$NET/routes4" ;;
  "-o -6 route show default") cat "$NET/routes6" ;;
  "-4 route del default dev "*) n="${*: -1}"; grep -v " dev $n\( \|\$\)" "$NET/routes4" > "$NET/r.new" || true; mv "$NET/r.new" "$NET/routes4" ;;
  *) ;;
esac
exit 0
EOF
  cat > "$TEST_DIR/bin/nmcli" <<'EOF'
#!/bin/bash
echo "nmcli $*" >> "$CALLS"
a="$*"; a="${a#-w * }"
case "$a" in
  "-t general status") [[ -z "${FAKE_NO_NM:-}" ]] || exit 8; echo "connected:full" ;;
  "device disconnect "*) n="${a##* }"; [[ -n "${FAKE_DNS_STAYS:-}" ]] || rm -f "$NET/$n.dns" ;;
  "-g IP4.DNS,IP6.DNS device show "*) n="${a##* }"; cat "$NET/$n.dns" 2> /dev/null || true ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/nmcli"
}

others() {
  bash "$TEST_DIR/h.sh" net_others_off aa:bb:cc:dd:ee:ff "${1:-}"
}

conf() { cat "$HPS_ROOT/run/NetworkManager/conf.d/90-hps-other-nics.conf"; }

# never <grep args>: fails the test when grep finds the pattern (a bare `! grep` in the middle of
# a bats test does not fail it)
never() {
  if grep -q "$@"; then
    echo "found, but must not be there: $*" >&2
    return 1
  fi
  return 0
}
conf_never() { never "$1" "$HPS_ROOT/run/NetworkManager/conf.d/90-hps-other-nics.conf"; }

@test "every foreign Ethernet NIC is disconnected, set unmanaged, stripped of address and routes and set down; the boot NIC is not touched" {
  run others
  [ "$status" -eq 0 ]
  for n in enp2s0 enp3s0; do
    grep -q "^nmcli -w 10 device disconnect $n\$" "$CALLS"
    grep -q "^nmcli device set $n managed no\$" "$CALLS"
    grep -q "^ip addr flush dev $n\$" "$CALLS"
    grep -q "^ip -4 route flush dev $n\$" "$CALLS"
    grep -q "^ip link set dev $n down\$" "$CALLS"
  done
  [ ! -s "$NET/enp2s0.addr" ]
  # the boot NIC, its VLAN device (same MAC), the tap: nothing but a read
  never -E "^(\+ )?(nmcli|ip) .*(disconnect|managed|flush|down|del).*(enp1s0|vnet0)" "$CALLS"
  never -E "^(\+ )?(nmcli|ip) .*(enp1s0|vnet0).*(disconnect|managed|flush| down|del)" "$CALLS"
  [ "$(cat "$NET/enp1s0.addr")" = "10.100.1.10/24" ]
}

@test "the default route a foreign NIC took is removed and said; the boot NIC's stays and the log says the default route is via it" {
  run others
  [ "$status" -eq 0 ]
  grep -q "log: other NICs: the IPv4 default route had been taken by enp2s0, a foreign NIC: removed" "$CALLS"
  grep -q "^default via 10.100.1.1 dev enp1s0" "$NET/routes4"
  never "enp2s0" "$NET/routes4"
  grep -q "log: other NICs: the IPv4 default route is via enp1s0, the boot NIC" "$CALLS"
}

@test "after the bridge exists the default route via the bridge is the right answer too, and the bridge is not a foreign NIC" {
  dev br-prov aa:bb:cc:dd:ee:ff
  printf 'default via 10.100.1.1 dev br-prov\n' > "$NET/routes4"
  run others br-prov
  [ "$status" -eq 0 ]
  grep -q "log: other NICs: the IPv4 default route is via br-prov, the boot NIC or its bridge" "$CALLS"
  never "set br-prov\|dev br-prov down\|flush dev br-prov" "$CALLS"
}

@test "a default route via a device that is neither the boot NIC nor a foreign NIC is an error, not silently accepted" {
  printf 'default via 172.16.0.1 dev eth9\n' > "$NET/routes4"
  run others
  [ "$status" -eq 1 ]
  grep -q "ERROR: the IPv4 default route is via eth9, not the boot NIC enp1s0" "$CALLS"
}

@test "no default route at all is said (the boot network may give none) and is not a failure" {
  : > "$NET/routes4"
  run others
  [ "$status" -eq 0 ]
  grep -q "no IPv4 default route" "$CALLS"
}

@test "DNS that NetworkManager still lists for a foreign NIC after it was set aside fails the step" {
  export FAKE_DNS_STAYS=1
  run others
  [ "$status" -eq 1 ]
  grep -q "ERROR: NetworkManager still lists DNS servers for enp2s0: 192.168.1.1" "$CALLS"
}

@test "it holds across a NetworkManager restart: a conf.d file of this boot names the foreign NICs and the guests' taps, in device sections that add up with other files" {
  run others
  [ "$status" -eq 0 ]
  [ -f "$HPS_ROOT/run/NetworkManager/conf.d/90-hps-other-nics.conf" ]
  conf | grep -qx '\[device-hps-other-nics\]'
  conf | grep -qx 'match-device=interface-name:enp2s0;interface-name:enp3s0;interface-name:enp4s0'
  conf | grep -qx 'managed=0'
  conf | grep -qx '\[device-hps-guest-taps\]'
  conf | grep -qx 'match-device=interface-name:vnet\*'
  # not the boot NIC, not the bridge, not the VLAN device; and not the key a later file would replace
  conf_never 'enp1s0'
  conf_never 'unmanaged-devices'
  grep -q "^+ nmcli general reload conf" "$CALLS"
}

@test "a second run (bundle-refresh) rewrites nothing and does not reload NetworkManager again" {
  run others
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run others
  [ "$status" -eq 0 ]
  never "reload" "$CALLS"
}

@test "a port of a bridge (a layout NIC net-bridge-ensure enslaved) stays unmanaged and is not taken down" {
  run others
  [ "$status" -eq 0 ]
  conf | grep -q 'interface-name:enp4s0'
  grep -q "^nmcli device set enp4s0 managed no" "$CALLS"
  grep -q "log: other NICs: enp4s0 is a port of a bridge or bond: not taken down" "$CALLS"
  never "^ip link set dev enp4s0 down" "$CALLS"
  never "^ip addr flush dev enp4s0" "$CALLS"
}

@test "bridges, VLAN devices and guest taps are not physical devices: never listed, never acted on" {
  dev br-mgmt aa:bb:cc:99:99:99
  run others
  [ "$status" -eq 0 ]
  never -E "(disconnect|managed no|flush dev|set dev) (br-mgmt|vnet0|enp1s0.100)" "$CALLS"
  conf_never 'br-mgmt'
}

@test "another physical device that reports the boot MAC (a clone) is left alone, as is the boot NIC itself" {
  dev enp5s0 AA:BB:CC:DD:EE:FF physical
  run others
  [ "$status" -eq 0 ]
  never "enp5s0" "$CALLS"
}

@test "the boot NIC cannot be found: nothing is touched, the step fails and says why" {
  run bash "$TEST_DIR/h.sh" net_others_off 00:11:22:33:44:55 ""
  [ "$status" -eq 1 ]
  grep -q "no interface carries the boot MAC 00:11:22:33:44:55" "$CALLS"
  never -E "^(\+ )?(nmcli|ip) .*(disconnect|managed|flush|down|del)" "$CALLS"
  [ ! -e "$HPS_ROOT/run/NetworkManager" ]
}

@test "no usable hps.mac: nothing is touched, the step fails and says so" {
  run bash "$TEST_DIR/h.sh" net_others_off "" ""
  [ "$status" -eq 1 ]
  grep -q "hps.mac is absent or malformed" "$CALLS"
  never -E "^(\+ )?(nmcli|ip) " "$CALLS"
}

@test "NetworkManager not answering: the addresses and routes are still taken away, no conf file is written, it is said" {
  export FAKE_NO_NM=1
  run others
  [ "$status" -eq 0 ]
  grep -q "NetworkManager does not answer" "$CALLS"
  grep -q "^ip addr flush dev enp2s0" "$CALLS"
  never "^+ nmcli" "$CALLS"
  [ ! -e "$HPS_ROOT/run/NetworkManager" ]
}

@test "a host with a single NIC: nothing to set aside, said, the guests' taps are still named" {
  : > "$NET/links"; rm -rf "$TEST_DIR/sysnet"; mkdir -p "$TEST_DIR/sysnet"
  dev enp1s0 aa:bb:cc:dd:ee:ff physical
  printf 'default via 10.100.1.1 dev enp1s0\n' > "$NET/routes4"
  run others
  [ "$status" -eq 0 ]
  grep -q "set aside: none" "$CALLS"
  conf_never 'device-hps-other-nics'
  conf | grep -q 'vnet'
}

# --- the role step and its place in init -----------------------------------------------------

@test "role_other_nics: passes hps.mac and, when it is well formed, hps.bridge; a host with no bridge is not exempt" {
  cat > "$TEST_DIR/r.sh" <<'R'
log() { echo "log: $*" >> "$CALLS"; }
source "$ROOT/node-manager/bundle/role"
cmdline_value() { local w; for w in $(cat "$HPS_CMDLINE"); do [[ "$w" == "$1="* ]] && { printf '%s\n' "${w#"$1"=}"; return 0; }; done; return 1; }
net_others_off() { echo "adapter [$1] [$2]" >> "$CALLS"; }
role_other_nics
R
  run bash "$TEST_DIR/r.sh"
  [ "$status" -eq 0 ]
  grep -qx "adapter \[aa:bb:cc:dd:ee:ff\] \[\]" "$CALLS"
  echo "hps.ips=10.9.9.9 hps.mac=AA:BB:CC:DD:EE:FF hps.bridge=br-prov" > "$HPS_CMDLINE"
  run bash "$TEST_DIR/r.sh"
  grep -qx "adapter \[AA:BB:CC:DD:EE:FF\] \[br-prov\]" "$CALLS"
  echo "hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.bridge=br_x" > "$HPS_CMDLINE"
  run bash "$TEST_DIR/r.sh"
  grep -qx "adapter \[aa:bb:cc:dd:ee:ff\] \[\]" "$CALLS"
}

@test "init runs it first of all: before the boot bridge, the sysadmin, the packages and the pairing; a failure is a failed role step" {
  local init="$ROOT/node-manager/bundle/init"
  local on bb sy pk pa
  on="$(grep -n 'role_try "other NICs" role_other_nics' "$init" | head -1 | cut -d: -f1)"
  bb="$(grep -n 'role_try "boot bridge" role_boot_bridge' "$init" | head -1 | cut -d: -f1)"
  sy="$(grep -n '^init_run "sysadmin" step_sysadmin$' "$init" | cut -d: -f1)"
  pk="$(grep -n '^init_run "packages" step_packages$' "$init" | cut -d: -f1)"
  pa="$(grep -n '^init_run "pairing" step_pair$' "$init" | cut -d: -f1)"
  [ -n "$on" ] && [ "$on" -lt "$bb" ] && [ "$on" -lt "$sy" ] && [ "$on" -lt "$pk" ] && [ "$on" -lt "$pa" ]
}

@test "the boot bridge step no longer sets the other NICs unmanaged by itself (it is done before, for every host)" {
  run bash "$TEST_DIR/h.sh" boot_bridge_up br-prov aa:bb:cc:dd:ee:ff
  never "^nmcli device set" "$CALLS"
  [ "$(sed -n '/^boot_bridge_up() {/,/^}/p' "$ROOT/node-manager/bundle/adapter/nixos.sh" | grep -c 'managed no')" -eq 0 ]
}

@test "Alpine: the adapter has the function and it does nothing (the bundle only ever runs udhcpc on the interface that reaches the IPS)" {
  run bash -c "source '$ROOT/node-manager/bundle/adapter/alpine.sh'; net_others_off aa:bb:cc:dd:ee:ff br-prov; echo rc=\$?"
  [ "$status" -eq 0 ]
  [ "$output" = "rc=0" ]
}

# --- the boot NIC holds an address before anything is set aside (two NICs on one segment) --------

@test "the boot NIC that holds an address is not waited for, and the facts are reported" {
  run others
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/slept" ]
  grep -q "log: other NICs: boot NIC enp1s0 holds 10.100.1.10/24; setting aside enp2s0 enp3s0 enp4s0" "$CALLS"
  grep -q "log: other NICs: set aside: enp2s0 enp3s0 enp4s0; now: enp1s0=10.100.1.10/24 enp2s0=none" "$CALLS"
}

@test "a boot NIC with no address yet is waited for, bounded, and then the other NICs are set aside" {
  : > "$NET/enp1s0.addr"
  export FAKE_ADDR_AFTER=11
  run others
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/slept")" = "11" ]
  grep -q "waited 11s for the boot NIC enp1s0 to hold an address: 10.11.0.15/24" "$CALLS"
  # only after the wait: the disconnect of the NIC that held the only address came later than the lease
  grep -q "nmcli .*device disconnect enp2s0" "$CALLS"
  [ "$(grep -n "waited 11s" "$CALLS" | cut -d: -f1)" -lt "$(grep -n "device disconnect enp2s0" "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "a boot NIC that never gets an address: a foreign NIC that holds an address is not set aside, the step fails, loudly, and says what each NIC holds" {
  : > "$NET/enp1s0.addr"
  run others
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_DIR/slept")" = "45" ]
  grep -q "boot NIC enp1s0 had no IPv4 address after 45s; the other NICs are left as they are (now: enp1s0=none enp2s0=192.168.1.55/24" "$CALLS"
  # enp2s0 holds the only address on the node: untouched, and not named in the conf file
  never "device disconnect enp2s0" "$CALLS"
  never "addr flush dev enp2s0" "$CALLS"
  never "link set dev enp2s0" "$CALLS"
  conf_never 'enp2s0'
  [ "$(cat "$NET/enp2s0.addr")" = "192.168.1.55/24" ]
}

# --- a spare port with no address yet never gets one (before the wait for the boot NIC) --------

@test "a foreign NIC with no address yet is set aside before the wait for the boot NIC, and named in the conf file at once" {
  : > "$NET/enp1s0.addr"
  export FAKE_ADDR_AFTER=11
  run others
  [ "$status" -eq 0 ]
  grep -q "log: other NICs: no address yet on enp3s0 enp4s0: set aside before the wait for the boot NIC" "$CALLS"
  # in order: the early set-aside of enp3s0 comes before the first second of waiting is reported
  [ "$(grep -n "device disconnect enp3s0" "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n "waited 11s" "$CALLS" | cut -d: -f1)" ]
  # enp2s0 held the only address: set aside only after the boot NIC got its lease
  [ "$(grep -n "waited 11s" "$CALLS" | cut -d: -f1)" -lt "$(grep -n "device disconnect enp2s0" "$CALLS" | head -1 | cut -d: -f1)" ]
  # one run through the early path, then the full list: both files reloaded, the end state is the full one
  conf | grep -qx 'match-device=interface-name:enp2s0;interface-name:enp3s0;interface-name:enp4s0'
  [ "$(grep -c '^+ nmcli general reload conf' "$CALLS")" = "2" ]
}

@test "when the boot NIC holds an address, a foreign NIC is set aside once (the early path does not repeat it)" {
  run others
  [ "$status" -eq 0 ]
  [ "$(grep -c '^nmcli -w 10 device disconnect enp3s0$' "$CALLS")" = "1" ]
  [ "$(grep -c '^ip link set dev enp3s0 down$' "$CALLS")" = "1" ]
  [ "$(grep -c '^nmcli -w 10 device disconnect enp2s0$' "$CALLS")" = "1" ]
}

@test "the early set-aside keeps the port of a bridge up and says so once" {
  : > "$NET/enp1s0.addr"
  export FAKE_ADDR_AFTER=3
  run others
  [ "$status" -eq 0 ]
  [ "$(grep -c 'enp4s0 is a port of a bridge or bond: not taken down' "$CALLS")" = "1" ]
  never "^ip link set dev enp4s0 down" "$CALLS"
}

@test "the wait is the named constant, HPS_BOOT_NIC_ADDR_WAIT, 45 s by default" {
  grep -q '^BOOT_NIC_ADDR_WAIT="${HPS_BOOT_NIC_ADDR_WAIT:-45}"' "$ROOT/node-manager/bundle/adapter/nixos.sh"
  : > "$NET/enp1s0.addr"
  HPS_BOOT_NIC_ADDR_WAIT=5 run others
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_DIR/slept")" = "5" ]
}

@test "a boot NIC that is a port of its bridge counts as holding the bridge's address" {
  : > "$NET/enp1s0.addr"
  echo "br-prov" > "$NET/enp1s0.master"
  echo "10.100.1.10/24" > "$NET/br-prov.addr"
  run others br-prov
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/slept" ]
}
