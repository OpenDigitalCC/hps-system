#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 2: ipxe_boot_debian serves a published bootstrap image to the host named, for its
# deployment, and the IPS web server serves <resources>/bootstrap/ without the held package set.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl2-04.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  source "$ROOT/lib/functions.d/os-function-helpers.sh"
  source "$ROOT/lib/functions.d/debian-boot-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  ce_pairing_window_open() { echo "window opened" >> "$TEST_DIR/calls.log"; }
  get_host_os_id() { host_registry "$1" get os_id; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:91
  for v in aaaaaaaaaaaa bbbbbbbbbbbb; do
    mkdir -p "$TEST_DIR/res/bootstrap/$v"
    for f in vmlinuz initrd rootfs.squashfs manifest.json; do printf x > "$TEST_DIR/res/bootstrap/$v/$f"; done
  done
  touch -d '2026-12-01' "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa/manifest.json"
  touch -d '2026-12-02' "$TEST_DIR/res/bootstrap/bbbbbbbbbbbb/manifest.json"
  p1_50_host "$MAC" os_id x86_64:debian:13
}

teardown() { rm -rf "$TEST_DIR"; }

@test "a Debian host is served the newest published image: kernel, initrd, live-boot fetch, the node scripts' parameters" {
  run ipxe_network_boot "$MAC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel http://10.0.0.1/bootstrap/bbbbbbbbbbbb/vmlinuz boot=live fetch=http://10.0.0.1/bootstrap/bbbbbbbbbbbb/rootfs.squashfs ip=dhcp"* ]]
  [[ "$output" == *"hps.ips=10.0.0.1 hps.mac=$MAC"* ]]
  [[ "$output" == *"initrd http://10.0.0.1/bootstrap/bbbbbbbbbbbb/initrd"* ]]
  # the window starts when the hook asks for node_bootstrap (the squashfs is fetched after iPXE), not here
  [ -f "$TEST_DIR/hosts/525400aabb91/pair_fetch_at" ]
  [[ "$output" != *"boot_fetched"* ]]
  ! grep -q "window opened" "$TEST_DIR/calls.log"
}

@test "the host key bootstrap_version names the image" {
  p1_50_host "$MAC" bootstrap_version aaaaaaaaaaaa
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *"/bootstrap/aaaaaaaaaaaa/vmlinuz"* ]]
}

@test "a bootstrap_version that is not 12 hex digits, or is not published, boots nothing" {
  mkdir -p "$TEST_DIR/res/x"
  for f in vmlinuz initrd rootfs.squashfs manifest.json; do printf x > "$TEST_DIR/res/x/$f"; done
  p1_50_host "$MAC" bootstrap_version ../x
  run ipxe_boot_debian "$MAC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
  [[ "$output" != *"kernel "* ]]
  p1_50_host "$MAC" bootstrap_version cccccccccccc
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *"FAIL"* ]]
}

@test "with no published image the host gets a failure that says what to run" {
  rm -rf "$TEST_DIR/res/bootstrap"
  run ipxe_boot_debian "$MAC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"hps-bootstrap build"* ]]
}

@test "an incomplete image (a file missing) is not served" {
  rm "$TEST_DIR/res/bootstrap/bbbbbbbbbbbb/initrd"
  p1_50_host "$MAC" bootstrap_version bbbbbbbbbbbb
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *"FAIL"* ]]
  [[ "$output" != *"kernel "* ]]
}

@test "another OS is not routed to it" {
  p1_50_host "$MAC" os_id x86_64:nixos:26.05
  run ipxe_network_boot "$MAC"
  [[ "$output" != *"/bootstrap/"* ]]
}

@test "the web server config serves /bootstrap/ and denies the held set, its sets and dot files" {
  grep -q '"/bootstrap/"  => "${bootstrap_dir}/"' "$ROOT/lib/functions.d/create-config-lighttpd.sh"
  grep -q 'bootstrap_dir="${resources}/bootstrap"' "$ROOT/lib/functions.d/create-config-lighttpd.sh"
  grep -q '"^/bootstrap/(debs|sets|\[.\])" {' "$ROOT/lib/functions.d/create-config-lighttpd.sh"
  grep -q 'url.access-deny' "$ROOT/lib/functions.d/create-config-lighttpd.sh"
  grep -q '"mod_access"' "$ROOT/lib/functions.d/create-config-lighttpd.sh"
}

@test "the RAM boot's kernel line has the screen and one serial console: ttyS0 unless the host key boot_console says another" {
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *" ip=dhcp console=tty0 console=ttyS0,115200n8 hps.ips=10.0.0.1"* ]]
  p1_50_host "$MAC" boot_console ttyS2
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *" console=tty0 console=ttyS2,115200n8 "* ]]
  p1_50_host "$MAC" boot_console 'ttyS9;x'
  run ipxe_boot_debian "$MAC"
  [[ "$output" == *" console=tty0 console=ttyS0,115200n8 "* ]]
}

@test "the disk boot's kernel line carries the same console words as the RAM boot (bootstrap-slot-write, lab job 41)" {
  grep -q 'console=tty0 console=\$CONSOLE,115200n8' "$ROOT/bootstrap/scripts/bootstrap-slot-write"
  grep -q 'CONSOLE=ttyS0' "$ROOT/bootstrap/scripts/bootstrap-slot-write"
}
