#!/usr/bin/env bats
#
# A failed boot of a downloaded image restarts the machine instead of leaving it in the firmware shell
# (16 and 17 December 2026): every network boot script of an image sends a failed kernel, initrd or boot to the label
# :bootfailed, which prints one line, tells the boot manager (cmd=boot_failed), sleeps 30 s and runs reboot, with a
# fallback that asks the boot manager again when reboot returns. The boot manager counts the failures in a row, logs each,
# raises an event on the 5th, and a later successful step clears the count.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bfr-01.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  load p1_50_helpers
  source "$ROOT/lib/functions.d/nixos-boot-functions.sh"
  source "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  source "$ROOT/lib/functions.d/os-function-helpers.sh"
  source "$ROOT/lib/functions.d/debian-boot-functions.sh"
  p1_50_stubs
  ipxe_header() { printf '#!ipxe\n'; }
  get_host_os_id() { host_registry "$1" get os_id; }
  # a registry with delete (the shared stub has none)
  host_registry() {
    local mac=$1 op=$2 key=${3:-} val=${4:-}
    local d="$TEST_DIR/hosts/${mac//:/}"
    case "$op" in
      exists) if [[ -z "$key" ]]; then [[ -d "$d" ]]; else [[ -f "$d/$key" ]]; fi; return $? ;;
      get)    [[ -f "$d/$key" ]] || return 1; cat "$d/$key" ;;
      set)    mkdir -p "$d"; printf '%s' "$val" > "$d/$key" ;;
      delete) rm -f "$d/$key" ;;
    esac
    return 0
  }
  hps_event() { echo "EVENT $*" >> "$TEST_DIR/events.log"; }
  CGI_URL="http://ips/cgi-bin/boot_manager.sh"
  printf '10.0.0.1' > "$TEST_DIR/cluster/network_dhcp_ip"
  MAC=52:54:00:aa:bb:01
  p1_50_manifest pin1 audit
  p1_50_manifest pin1 node-base
  printf 'pin1' > "$TEST_DIR/cluster/nixos_default_pin"
  mkdir -p "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa"
  for f in vmlinuz initrd rootfs.squashfs manifest.json; do printf x > "$TEST_DIR/res/bootstrap/aaaaaaaaaaaa/$f"; done
  p1_50_host "$MAC" os_id x86_64:debian:13
}

teardown() { rm -rf "$TEST_DIR"; }

# the failure label and what follows it, as ipxe_boot_guard writes it
LABEL_TAIL=$':bootfailed\necho HPS: the boot failed; restarting in 30 s to try again\nimgfetch --name hpsbootfailed http://ips/cgi-bin/boot_manager.sh?cmd=boot_failed || echo HPS: the boot server was not told\nimgfree hpsbootfailed || echo\nsleep 30\nreboot\necho HPS: the restart failed; asking the boot manager again\nchain --replace --autofree http://ips/cgi-bin/boot_manager.sh?cmd=init'

# guarded <output>: every kernel, initrd and boot line goes to the label; the script ends with the label and its tail
guarded() {
  local out="$1" line n=0
  while IFS= read -r line; do
    case "$line" in
      "kernel "* | "initrd "* | boot*)
        [[ "$line" == *" || goto bootfailed" ]] || { echo "not guarded: $line"; return 1; }
        n=$((n + 1)) ;;
    esac
  done <<< "$out"
  (( n >= 3 )) || { echo "fewer than three guarded lines"; return 1; }
  [[ "$out" == *$'\n'"$LABEL_TAIL" ]] || { echo "tail differs: ${out##*$'\n:bootfailed'}"; return 1; }
  [[ "$out" == *$'\nboot || goto bootfailed\n:bootfailed\n'* ]] || { echo "label does not follow boot"; return 1; }
}

@test "the audit boot: kernel, initrd and boot go to :bootfailed, which restarts, with a fallback" {
  run nixos_emit_boot "$MAC" audit
  [ "$status" -eq 0 ]
  guarded "$output"
  [[ "$output" == *$'\nkernel http://10.0.0.1/nixos/pin1/audit/bzImage '*" || goto bootfailed"* ]]
  [[ "$output" == *$'\ninitrd http://10.0.0.1/nixos/pin1/audit/initrd || goto bootfailed\n'* ]]
}

@test "the role boot (nixos_emit_boot of an image) is guarded the same way" {
  run nixos_emit_boot "$MAC" node-base
  [ "$status" -eq 0 ]
  guarded "$output"
}

@test "the end-of-fetch lines are not guarded (they have their own || echo)" {
  run nixos_emit_boot "$MAC" audit
  [[ "$output" == *$'\nimgfetch --name hpsfetched http://ips/cgi-bin/boot_manager.sh?cmd=boot_fetched || echo HPS: the boot server was not told the fetch ended\nimgfree hpsfetched || echo\nboot || goto bootfailed\n'* ]]
}

@test "the Debian bootstrap image boot is guarded" {
  run ipxe_boot_debian "$MAC"
  [ "$status" -eq 0 ]
  guarded "$output"
  [[ "$output" == *$'\nsleep 1\nboot || goto bootfailed\n:bootfailed\n'* ]]
}

@test "the legacy TCH install boot (_do_pxe_boot) is guarded" {
  run _do_pxe_boot "http://10.0.0.1/boot/vmlinuz-lts a=b" "http://10.0.0.1/boot/initramfs-lts"
  [ "$status" -eq 0 ]
  guarded "$output"
}

@test "the label sleeps 30 s, then reboot, then asks again; it has no exit" {
  run nixos_emit_boot "$MAC" audit
  tail="${output##*$'\n:bootfailed\n'}"
  [[ "$tail" == *$'\nsleep 30\nreboot\necho HPS: the restart failed'* ]]
  [[ "$tail" != *exit* ]]
}

# --- the boot manager's side ---------------------------------------------------------------------------------------

@test "boot_failed counts, logs every failure, and writes no event before the 5th in a row" {
  local i
  for i in 1 2 3 4; do boot_failed_record "$MAC"; done
  [ "$(host_registry "$MAC" get boot_failed_count)" = 4 ]
  [[ "$(host_registry "$MAC" get boot_failed_at)" =~ ^[0-9]+$ ]]
  [ "$(grep -c 'the boot failed on the machine' "$TEST_DIR/hps.log")" -eq 4 ]
  grep -q '(4 in a row)' "$TEST_DIR/hps.log"
  [ ! -e "$TEST_DIR/events.log" ]
}

@test "the 5th failure in a row raises the event (HPS-ALERT kind boot, boot-stalled); the 6th does not repeat it" {
  local i
  for i in 1 2 3 4 5; do boot_failed_record "$MAC"; done
  [ "$(host_registry "$MAC" get boot_failed_count)" = 5 ]
  [ "$(grep -c '^EVENT warning boot 52:54:00:aa:bb:01 boot-stalled ' "$TEST_DIR/events.log")" -eq 1 ]
  grep -q '5 times in a row' "$TEST_DIR/events.log"
  boot_failed_record "$MAC"
  [ "$(grep -c '^EVENT' "$TEST_DIR/events.log")" -eq 1 ]
}

@test "a machine the registry does not know is logged and nothing is recorded or created" {
  boot_failed_record 52:54:00:de:ad:01
  [ ! -d "$TEST_DIR/hosts/525400dead01" ]
  grep -q 'not a known host' "$TEST_DIR/hps.log"
}

@test "a count that is not a number starts again from 1" {
  host_registry "$MAC" set boot_failed_count 'x;y'
  boot_failed_record "$MAC"
  [ "$(host_registry "$MAC" get boot_failed_count)" = 1 ]
}

@test "boot_failed_clear removes the count and, when the alert was raised, writes the clearing event" {
  local i
  for i in 1 2 3 4 5; do boot_failed_record "$MAC"; done
  boot_failed_clear "$MAC"
  [ -z "$(host_registry "$MAC" get boot_failed_count || true)" ]
  [ -z "$(host_registry "$MAC" get boot_failed_at || true)" ]
  grep -q '^EVENT notice boot 52:54:00:aa:bb:01 booted ' "$TEST_DIR/events.log"
}

@test "boot_failed_clear of a short run is quiet in the event log, and with no count it does nothing" {
  boot_failed_record "$MAC"
  boot_failed_clear "$MAC"
  [ -z "$(host_registry "$MAC" get boot_failed_count || true)" ]
  [ ! -e "$TEST_DIR/events.log" ]
  run boot_failed_clear "$MAC"
  [ "$status" -eq 0 ]
}

@test "the boot manager answers cmd=boot_failed with boot_failed_record only" {
  run grep -A6 'cmd" == "boot_failed"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'boot_failed_record "$mac" || true'* ]]
  [[ "$output" != *host_registry* ]]
  [[ "$output" != *set_status* ]]
}

@test "the successful steps clear the count: the audit stored, a built image's first request, the Debian hook" {
  run grep -A16 'cmd" == "get_remote_functions"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'boot_failed_clear "$mac" || true'* ]]
  run grep -A14 'cmd" == "node_bootstrap"' "$ROOT/http/cgi-bin/boot_manager.sh"
  [[ "$output" == *'boot_failed_clear "$mac" || true'* ]]
  run grep -B2 'boot_failed_clear' "$ROOT/lib/functions.d/host-functions.sh"
  [[ "$output" == *'delete audit_started_at'* ]]
}

@test "the plain init request does not clear the count (a restart after a failure asks it too)" {
  run grep -c 'boot_failed_clear' "$ROOT/lib/functions.d/ipxe-menu-functions.sh"
  [ "$output" = 0 ]
}
