#!/usr/bin/env bats
#
# The host key boot_console (docs/STARTER.md "Seeing a starter boot"): which serial port
# carries /dev/console on a netboot. With the key unset both kernel lines are what they
# were before the key existed (the literals below were taken from the code before the
# change); with it set the starter line ends its console= list with that port and the
# pinned line gets it added last; a value of any other shape never reaches a line.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-306.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:01
  mkdir -p "$TEST_DIR/res/nixos/hostpin/node-base" "$TEST_DIR/res/starter/nixos/26.05"
  printf '{"cmdline":"console=ttyS0","init":"/nix/store/abc-system/init"}\n' > "$TEST_DIR/res/nixos/hostpin/node-base/boot.json"
  p1_50_host "$MAC" system_pin hostpin
  p1_50_host "$MAC" os_id x86_64:nixos:26.05
  printf 'k' > "$TEST_DIR/res/starter/nixos/26.05/bzImage"
  printf 'i' > "$TEST_DIR/res/starter/nixos/26.05/initrd"
  printf '{"cmdline":"init=/x/init initrd=initrd loglevel=4 lsm=landlock,yama,bpf"}\n' > "$TEST_DIR/res/starter/nixos/26.05/manifest.json"
  PINNED_OLD="kernel http://10.0.0.1/nixos/hostpin/node-base/bzImage console=ttyS0 init=/nix/store/abc-system/init hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:01 hps.profile=node-base hps.pin=hostpin"
  STARTER_HEAD="kernel http://10.0.0.1/starter/nixos/26.05/bzImage init=/x/init initrd=initrd loglevel=4 lsm=landlock,yama,apparmor,bpf apparmor=1"
  STARTER_TAIL="hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:01 hps.os=x86_64:nixos:26.05 hps.profile=STARTER systemd.run=\"/bin/sh -c '/run/current-system/sw/bin/curl -fsS --retry 60 --retry-delay 2 --retry-all-errors http://10.0.0.1/cgi-bin/boot_manager.sh?cmd=node_bootstrap | /bin/sh'\" systemd.run_success_action=none systemd.run_failure_action=none systemd.wants=kernel-command-line.service"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "key unset: the starter line is byte for byte what it was (the DL360 does not change)" {
  run nixos_starter_boot_lines "$MAC" 26.05
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 $STARTER_TAIL" ]
  [ "${lines[1]}" = "initrd http://10.0.0.1/starter/nixos/26.05/initrd" ]
  [ "${lines[2]}" = "boot" ]
  [ "${#lines[@]}" -eq 3 ]
}

@test "key unset: the pinned line is byte for byte what it was" {
  run nixos_boot_lines "$MAC" node-base
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$PINNED_OLD" ]
  [ "${lines[1]}" = "initrd http://10.0.0.1/nixos/hostpin/node-base/initrd" ]
  [ "${lines[2]}" = "boot" ]
}

@test "key set to ttyS0: the starter's last console, /dev/console, is ttyS0" {
  p1_50_host "$MAC" boot_console ttyS0
  run nixos_starter_boot_lines "$MAC" 26.05
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS1,115200n8 console=ttyS0,115200n8 $STARTER_TAIL" ]
}

@test "key set to ttyS1: the starter line is the unset line (ttyS1 is already last)" {
  p1_50_host "$MAC" boot_console ttyS1
  run nixos_starter_boot_lines "$MAC" 26.05
  [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 $STARTER_TAIL" ]
}

@test "key set to ttyS2: it is added after the other two" {
  p1_50_host "$MAC" boot_console ttyS2
  run nixos_starter_boot_lines "$MAC" 26.05
  [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 console=ttyS2,115200n8 $STARTER_TAIL" ]
}

@test "key set: the pinned line gets the port added after the image's own console, nothing else changes" {
  p1_50_host "$MAC" boot_console ttyS0
  run nixos_boot_lines "$MAC" node-base
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$PINNED_OLD console=ttyS0,115200n8" ]
}

@test "the console follows hps.bridge on the pinned line and nothing follows it" {
  p1_50_host "$MAC" boot_bridge br-prov
  p1_50_host "$MAC" boot_console ttyS0
  run nixos_boot_lines "$MAC" node-base
  [[ "${lines[0]}" == *" hps.pin=hostpin hps.bridge=br-prov console=ttyS0,115200n8" ]]
}

@test "a value of any other shape never reaches a line, on either, and is logged cleaned" {
  local bad
  for bad in 'ttyS4' 'ttyS0,115200' 'ttyS0 quiet' 'ttyS0;reboot' 'tty0' 'ttyS0"x' "ttyS0'x" '/dev/ttyS0' 'ttyS0%0a' 'ttyS' 'TTYS0' $'ttyS0\nconsole=tty0'; do
    p1_50_host "$MAC" boot_console "$bad"
    : > "$TEST_DIR/hps.log"
    run nixos_starter_boot_lines "$MAC" 26.05
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 $STARTER_TAIL" ]
    run nixos_boot_lines "$MAC" node-base
    [ "${lines[0]}" = "$PINNED_OLD" ]
    grep -q "boot_console '.*' is not ttyS0 to ttyS3: ignored" "$TEST_DIR/hps.log"
    # the logged text has no character that could forge a line or carry an argument
    [ "$(grep -c 'boot_console' "$TEST_DIR/hps.log")" -eq 2 ]
    run grep -c 'console=tty0\|%\|"\|\\' "$TEST_DIR/hps.log"
    [ "$output" = 0 ]
  done
}

@test "an empty key is the same as no key and says nothing" {
  p1_50_host "$MAC" boot_console ''
  : > "$TEST_DIR/hps.log"
  run nixos_starter_boot_lines "$MAC" 26.05
  [ "${lines[0]}" = "$STARTER_HEAD console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8 $STARTER_TAIL" ]
  run grep -c boot_console "$TEST_DIR/hps.log"
  [ "$output" = 0 ]
}

@test "nixos_starter_console_args: no argument is the pinned images' set; a named port is last" {
  run nixos_starter_console_args
  [ "$output" = "console=tty0 console=ttyS0,115200n8 console=ttyS1,115200n8" ]
  run nixos_starter_console_args ttyS0
  [ "$output" = "console=tty0 console=ttyS1,115200n8 console=ttyS0,115200n8" ]
}
