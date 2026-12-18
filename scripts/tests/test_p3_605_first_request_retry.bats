#!/usr/bin/env bats
#
# P3-605: the first boot request is retried. iPXE runs tftp/autoexec.ipxe (served from the TFTP root beside the
# loaders) before its own autoboot: DHCP, chain ${filename}, and on failure try again 180 times at 10 s, then exit.

setup() {
  ROOT="${BATS_TEST_DIRNAME}/../.."
  SCRIPT="$ROOT/tftp/autoexec.ipxe"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-605.XXXXXX")"
  export TEST_DIR
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "autoexec.ipxe exists in the tree the TFTP root is populated from" {
  [ -f "$SCRIPT" ]
}

@test "autoexec.ipxe starts with the iPXE magic line" {
  run head -n 1 "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "#!ipxe" ]
}

@test "autoexec.ipxe chains the DHCP filename and writes no URL" {
  grep -q '^chain --replace --autofree \${filename}' "$SCRIPT"
  run grep -E 'https?://|cgi-bin|boot_manager' "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "autoexec.ipxe configures the network by DHCP" {
  grep -q '^dhcp ' "$SCRIPT"
}

@test "autoexec.ipxe counts failed attempts, sleeps 10 s and gives up after 180 with exit" {
  grep -q '^set attempt:int32 0' "$SCRIPT"
  grep -q '^inc attempt' "$SCRIPT"
  # the trailing || matters: without it a false iseq ends the script at the first failed attempt
  grep -q '^iseq \${attempt} 180 && goto giveup ||$' "$SCRIPT"
  grep -q 'trying again in 10 s (attempt \${attempt} of 180)' "$SCRIPT"
  grep -q '^sleep 10' "$SCRIPT"
  run tail -n 1 "$SCRIPT"
  [ "$output" = "exit" ]
}

@test "autoexec.ipxe counts a DHCP answer with no filename as a failed attempt" {
  grep -q '^isset \${filename} || goto nofile' "$SCRIPT"
  run sed -n '/^:nofile/,/^:giveup/p' "$SCRIPT"
  [[ "$output" == *"no boot file"* ]]
  [[ "$output" == *":failed"* ]]
  [[ "$output" == *"iseq \${attempt} 180"* ]]
}

@test "the populate step puts autoexec.ipxe in the TFTP root, idempotently" {
  mkdir -p "$TEST_DIR/sys/tftp"
  cp "$ROOT/tftp/"* "$TEST_DIR/sys/tftp/"
  hps_log() { :; }
  hps_get_config() {
    case "$1" in
      system_base) echo "$TEST_DIR/sys" ;;
      tftp)        echo "$TEST_DIR/config/tftp" ;;
    esac
  }
  source "$ROOT/lib/functions.d/supervisor-functions.sh"
  run supervisor_populate_tftp
  [ "$status" -eq 0 ]
  cmp "$ROOT/tftp/autoexec.ipxe" "$TEST_DIR/config/tftp/autoexec.ipxe"
  echo stale > "$TEST_DIR/config/tftp/autoexec.ipxe"
  run supervisor_populate_tftp
  [ "$status" -eq 0 ]
  cmp "$ROOT/tftp/autoexec.ipxe" "$TEST_DIR/config/tftp/autoexec.ipxe"
  run supervisor_populate_tftp
  [ "$status" -eq 0 ]
  cmp "$ROOT/tftp/autoexec.ipxe" "$TEST_DIR/config/tftp/autoexec.ipxe"
}

@test "the hold loop and boot guard scripts do not refer to autoexec.ipxe" {
  run grep -rl 'autoexec' "$ROOT/lib/functions.d"
  [ "$status" -ne 0 ]
}
