#!/usr/bin/env bats
#
# A layer host (BSL) as hps-onboard add leaves it and hps-onboard deploy-boot marks it (os_id x86_64:debian:13,
# RESCUE true) reaches the bootstrap image through ipxe_network_boot although the OS registry has no record of
# x86_64:debian:13 (the image is published under bootstrap/<version>/, it is not an OS of the registry). A host whose
# OS cannot be named is refused with a message that names the host. test_bsl2_04 calls ipxe_boot_debian directly and so
# never saw the router.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl2-05.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  source "$ROOT/lib/functions.d/os-function-helpers.sh"
  source "$ROOT/lib/functions.d/host-functions.sh"
  source "$ROOT/lib/functions.d/debian-boot-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  ce_pairing_window_open() { :; }
  # the lab's OS registry: no record of the bootstrap image, and no cluster default for BSL
  os_registry() { return 1; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:92
  mkdir -p "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa"
  for f in vmlinuz initrd rootfs.squashfs manifest.json; do printf x > "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa/$f"; done
  # as hps-onboard add --type BSL leaves it, then deploy-boot
  p1_50_host "$MAC" TYPE BSL
  p1_50_host "$MAC" STATE UNMANAGED
  p1_50_host "$MAC" os_id x86_64:debian:13
  p1_50_host "$MAC" RESCUE true
}

teardown() { rm -rf "$TEST_DIR"; }

@test "deploy-boot host: ipxe_network_boot serves the bootstrap image with no OS record" {
  run ipxe_network_boot "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel http://10.0.0.1/bootstrap/aaaaaaaaaaaa/vmlinuz boot=live"* ]]
  [[ "$output" != *"FAIL"* ]]
}

@test "the same os_id without RESCUE is not the deployment boot: refused, naming the host and the missing record" {
  rm "$TEST_DIR/hosts/${MAC//:/}/RESCUE"
  run ipxe_network_boot "$MAC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: Host $MAC has no OS to network boot"* ]]
  [[ "$output" == *"os_id 'x86_64:debian:13' is not in the OS registry"* ]]
  [[ "$output" != *"ipxe_boot_ invalid"* && "$output" != *"kernel "* ]]
}

@test "a host with no os_id at all is refused the same way, and the hps log says so" {
  rm "$TEST_DIR/hosts/${MAC//:/}/os_id"
  run ipxe_network_boot "$MAC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Host $MAC has no OS to network boot: its os_id 'unset'"* ]]
  grep -q "\[$MAC\] network boot: no OS to boot" "$TEST_DIR/hps.log"
}

@test "an os_id whose boot function does not exist is refused naming the function" {
  p1_50_host "$MAC" RESCUE false
  p1_50_host "$MAC" os_id x86_64:plan9:4
  os_registry() { return 0; }
  run ipxe_network_boot "$MAC"
  [[ "$output" == *"the OS 'x86_64:plan9:4' has no network boot function (ipxe_boot_plan9 is not defined)"* ]]
}

@test "the image served is the host's bootstrap_version when set, else the newest published" {
  mkdir -p "$TEST_DIR/res/bootstrap/bbbbbbbbbbbb"
  for f in vmlinuz initrd rootfs.squashfs manifest.json; do printf x > "$TEST_DIR/res/bootstrap/bbbbbbbbbbbb/$f"; done
  touch -d '2026-12-01' "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa/manifest.json"
  touch -d '2026-12-02' "$TEST_DIR/res/bootstrap/bbbbbbbbbbbb/manifest.json"
  run ipxe_network_boot "$MAC"
  [[ "$output" == *"/bootstrap/bbbbbbbbbbbb/vmlinuz"* ]]
  p1_50_host "$MAC" bootstrap_version aaaaaaaaaaaa
  run ipxe_network_boot "$MAC"
  [[ "$output" == *"/bootstrap/aaaaaaaaaaaa/vmlinuz"* ]]
}
