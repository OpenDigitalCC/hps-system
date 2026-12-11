#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The address of the boot server container leaves the bridge when hps-ips.service stops: hps-ips-launch start notes what it puts on the
# interface (<state>/live.address) and stop-post (ExecStopPost: after a stop, a failed start and a container that exits) takes it off,
# unless it is the host's own address (HOST_ADDRESS of bootstrap.conf) or the host's own address cannot be told. ip, podman, iptables
# and arping are shims; the ip shim keeps no state, ip.show is what "ip -o -4 addr show" prints and ip.del.rc the exit of "addr del".

load bsl2_helpers

setup() {
  bsl2_setup
  LAUNCH="$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  STATE="$TEST_DIR/state"
  mkdir -p "$TEST_DIR/root/var/lib" "$STATE/srv/hps-config" "$STATE/hps-system"
  ln -s "$STATE" "$TEST_DIR/root/var/lib/hps-ips"
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\nHOST=bsl1\n' > "$STATE/ips.env"
  printf 'HOST_ADDRESS=10.9.0.2/24\nIPS_IMAGE=hps-ips:1\n' > "$TEST_DIR/bootstrap.conf"
  cat > "$TEST_DIR/bin/ip" << 'SHIM'
#!/bin/bash
echo "ip $*" >> "$TEST_DIR/calls"
case "$*" in
  "addr del "*) exit "$(cat "$TEST_DIR/ip.del.rc" 2> /dev/null || echo 0)" ;;
  "-o -4 addr show "*) cat "$TEST_DIR/ip.show" 2> /dev/null || true ;;
esac
exit 0
SHIM
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/iptables"
  printf '#!/bin/bash\necho "podman $*" >> "$TEST_DIR/calls"\n[[ $1 == run && -e "$TEST_DIR/podman.fail" ]] && exit 1\nexit 0\n' > "$TEST_DIR/bin/podman"
  printf '#!/bin/bash\necho "arping $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/arping"
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/iptables" "$TEST_DIR/bin/podman" "$TEST_DIR/bin/arping"
  export STATE HPS_CNH_ROOT="$TEST_DIR/root" HPS_BOOT_ID_FILE="$TEST_DIR/boot_id" HPS_BOOTSTRAP_CONF="$TEST_DIR/bootstrap.conf"
  printf '0123abcd-4567-89ef-0123-456789abcdef\n' > "$TEST_DIR/boot_id"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

@test "stop-post takes the address off the bridge when it differs from the host's own, and the address file goes" {
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$STATE/live.address")" == "$(printf 'IFACE=br-ips\nADDRESS=10.9.0.5/24')" ]
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ip addr del 10.9.0.5/24 dev br-ips' "$TEST_DIR/calls"
  [[ "$output" == *"the address 10.9.0.5/24 is removed from br-ips"* ]]
  [ ! -e "$STATE/live.address" ]
  [ ! -e "$STATE/live.holder" ]
}

@test "stop-post keeps the address when it is the host's own address" {
  printf 'HOST_ADDRESS=10.9.0.5/24\n' > "$TEST_DIR/bootstrap.conf"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [[ "$output" == *"the address 10.9.0.5 is the host's own address: kept on br-ips"* ]]
  run ! grep -q '^ip addr del' "$TEST_DIR/calls"
}

@test "stop-post keeps the address when the host's own address cannot be told (no bootstrap.conf: a container host)" {
  rm -f "$TEST_DIR/bootstrap.conf"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [[ "$output" == *"is kept on br-ips"* ]]
  run ! grep -q '^ip addr del' "$TEST_DIR/calls"
}

@test "an IPS_BRIDGE of its own: the container's address on that bridge is removed, the host's own address (on the boot bridge) is never named" {
  printf 'IMAGE=hps-ips:1\nIFACE=br-test\nADDRESS=10.9.7.5/24\nHOST=bsl1\n' > "$STATE/ips.env"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  grep -qx 'ip addr del 10.9.7.5/24 dev br-test' "$TEST_DIR/calls"
  [ "$(grep -c '^ip addr del' "$TEST_DIR/calls")" -eq 1 ]
}

@test "a failed start that had added the address: stop-post takes it off" {
  : > "$TEST_DIR/podman.fail"
  run bash "$LAUNCH" start
  [ "$status" -ne 0 ]
  [ -f "$STATE/live.address" ]
  grep -qx 'ip addr replace 10.9.0.5/24 dev br-ips' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  grep -qx 'ip addr del 10.9.0.5/24 dev br-ips' "$TEST_DIR/calls"
}

@test "stop-post removes the address although ips.env cannot be read" {
  run bash "$LAUNCH" start
  rm -f "$STATE/ips.env"
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  grep -qx 'ip addr del 10.9.0.5/24 dev br-ips' "$TEST_DIR/calls"
}

@test "a second stop-post is quiet: nothing is removed and nothing fails; an address already gone is no error" {
  run bash "$LAUNCH" start
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ! grep -q '^ip addr del' "$TEST_DIR/calls"
  # the file is there but the address is not (removed by the float daemon): the delete fails, the address is not listed
  run bash "$LAUNCH" start
  printf '1\n' > "$TEST_DIR/ip.del.rc"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [[ "$output" == *"the address 10.9.0.5/24 is already off br-ips"* ]]
  [ ! -e "$STATE/live.address" ]
  # the delete fails and the address is listed: said, and the file stays for the next stop-post
  run bash "$LAUNCH" start
  printf '2: br-ips    inet 10.9.0.5/24 brd 10.9.0.255 scope global br-ips\\       valid_lft forever\n' > "$TEST_DIR/ip.show"
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not be removed from br-ips"* ]]
  [ -f "$STATE/live.address" ]
}

@test "a restart ends with the address present and the gratuitous ARP sent: stop-post removes it, start adds it again" {
  run bash "$LAUNCH" start
  run bash "$LAUNCH" stop
  run bash "$LAUNCH" stop-post
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  grep -qx 'ip addr replace 10.9.0.5/24 dev br-ips' "$TEST_DIR/calls"
  grep -qx 'arping -U -c 3 -I br-ips 10.9.0.5' "$TEST_DIR/calls"
  [ -f "$STATE/live.address" ]
}

@test "the unit runs stop-post as ExecStopPost, so every way it ends takes the address off" {
  U="$ROOT/bootstrap/units/hps-ips.service"
  grep -qx 'ExecStopPost=/usr/local/sbin/hps-ips-launch stop-post' "$U"
  grep -qx 'ExecStop=/usr/local/sbin/hps-ips-launch stop' "$U"
}

@test "ips-status says so when the boot server address is on the bridge while the unit is not active" {
  S="$ROOT/bootstrap/scripts/ips-status"
  printf '#!/bin/bash\nif [[ $1 == is-active ]]; then echo inactive; fi\nexit 0\n' > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR/bin/systemctl"
  printf '2: br-ips    inet 10.9.0.5/24 brd 10.9.0.255 scope global br-ips\\       valid_lft forever\n' > "$TEST_DIR/ip.show"
  export HPS_PERSIST="$TEST_DIR/persist" HPS_IPS_DIR="$STATE" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPSSTATUS_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_IPSSTATUS_IP="$TEST_DIR/bin/ip"
  export HPS_IPSSTATUS_NET="$TEST_DIR/net" HPS_IPSSTATUS_SS=true HPS_IPSSTATUS_PODMAN=true
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"address: the boot server address 10.9.0.5 is on br-ips while hps-ips.service is inactive"* ]]
  : > "$TEST_DIR/ip.show"
  run bash "$S"
  run ! grep -q '^address: the boot server' <<< "$output"
}
