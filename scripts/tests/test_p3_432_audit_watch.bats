#!/usr/bin/env bats
#
# hps-audit-watch (the audit image's hold-leaving poll): it reads STATE from the
# boot server every hold_retry_seconds and reboots the node once the host is no
# longer HELD; a host that stays HELD is only read from.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/node-manager/nixos-26/audit/hps-audit-watch.sh"
  T="$(mktemp -d)"
  export HPS_CMDLINE="$T/cmdline"
  echo "console=ttyS0 hps.ips=10.99.1.1 hps.profile=audit" > "$HPS_CMDLINE"
  export SHIM_LOG="$T/curl.log"
  export STATE_FILE="$T/state"
  export HPS_CURL="$T/curl"
  cat > "$HPS_CURL" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$SHIM_LOG"
url="${*: -1}"
case "$url" in
  *cmd=cluster_variable*hold_retry_seconds) cat "$RETRY_FILE" 2> /dev/null || exit 22 ;;
  *cmd=host_variable*name=STATE)
    n=$(wc -l < "$SHIM_LOG")
    # the state file holds one answer per line, consumed in order, the last one repeating
    cnt=$(grep -c 'name=STATE' "$SHIM_LOG")
    ans=$(sed -n "${cnt}p" "$STATE_FILE")
    [ -n "$ans" ] || ans=$(tail -n 1 "$STATE_FILE")
    [ "$ans" = "FAIL" ] && exit 22
    printf '%s' "$ans" ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$HPS_CURL"
  export RETRY_FILE="$T/retry"
  export HPS_WATCH_SLEEP="$T/sleep"
  printf '#!/usr/bin/env bash\necho "sleep $*" >> "%s/sleeps"\n' "$T" > "$HPS_WATCH_SLEEP"
  chmod +x "$HPS_WATCH_SLEEP"
  export HPS_REBOOT_CMD="$T/reboot"
  printf '#!/usr/bin/env bash\necho reboot >> "%s/reboots"\n' "$T" > "$HPS_REBOOT_CMD"
  chmod +x "$HPS_REBOOT_CMD"
  export HPS_WATCH_MAX_ROUNDS=5
}

teardown() {
  rm -rf "$T"
}

@test "a host that stays HELD is never rebooted and only read from" {
  printf 'HELD\n' > "$STATE_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/reboots" ]
  run grep -c 'name=STATE' "$SHIM_LOG"
  [ "$output" = 5 ]
  run grep -E 'POST|-X |value=' "$SHIM_LOG"
  [ "$status" -eq 1 ]
}

@test "the poll interval is hold_retry_seconds from the cluster" {
  printf 'HELD\n' > "$STATE_FILE"
  printf '45' > "$RETRY_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run sort -u "$T/sleeps"
  [ "$output" = "sleep 45" ]
}

@test "an absent or out of range hold_retry_seconds gives 30" {
  printf 'HELD\n' > "$STATE_FILE"
  run bash "$SCRIPT"
  run sort -u "$T/sleeps"
  [ "$output" = "sleep 30" ]
  rm -f "$T/sleeps"
  printf '2' > "$RETRY_FILE"
  run bash "$SCRIPT"
  run sort -u "$T/sleeps"
  [ "$output" = "sleep 30" ]
  rm -f "$T/sleeps"
  printf '99999' > "$RETRY_FILE"
  run bash "$SCRIPT"
  run sort -u "$T/sleeps"
  [ "$output" = "sleep 30" ]
}

@test "reboots once the state is no longer HELD" {
  printf 'HELD\nHELD\nNETWORK_BOOT\n' > "$STATE_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run wc -l < "$T/reboots"
  [ "$output" = 1 ]
  run grep -c 'name=STATE' "$SHIM_LOG"
  [ "$output" = 3 ]
}

@test "an unreachable boot server is not a change" {
  printf 'FAIL\nFAIL\nHELD\n' > "$STATE_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/reboots" ]
}

@test "an answer that is not a state word is not a change" {
  printf '<html>\n' > "$STATE_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/reboots" ]
}

@test "asks the boot server named by hps.ips" {
  printf 'HELD\n' > "$STATE_FILE"
  export HPS_WATCH_MAX_ROUNDS=1
  run bash "$SCRIPT"
  grep -q 'http://10.99.1.1/cgi-bin/boot_manager.sh?cmd=host_variable&name=STATE' "$SHIM_LOG"
}

@test "the audit image installs and starts the watch service" {
  grep -q 'hps-audit-watch.sh' "$ROOT/nix/modules/hps-audit.nix"
  grep -q 'systemd.services.hps-audit-watch' "$ROOT/nix/modules/hps-audit.nix"
  [ -x "$SCRIPT" ]
}
