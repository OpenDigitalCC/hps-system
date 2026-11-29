#!/usr/bin/env bats
#
# Wiring of hps-ctrl-exec-maintain (docs/LOGGING.md "ctrl-exec maintenance"): the
# supervisor program, the rsyslog program name, the tool's mode and the document.
# The loop and once behaviour is t/325-ctrl-exec-maintain.t.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-325.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/services" "$TEST_DIR/sys" "$TEST_DIR/log"
  hps_log() { :; }
  hps_get_config() {
    case "$1" in
      cluster_services) echo "$TEST_DIR/services" ;;
      system_base)      echo "$TEST_DIR/sys" ;;
      log)              echo "$TEST_DIR/log" ;;
      supervisord_conf) echo "$TEST_DIR/supervisord.conf" ;;
      active_cluster)   echo "lab" ;;
      *) return 1 ;;
    esac
  }
  get_path_cluster_services_dir() { echo "$TEST_DIR/services"; }
  install_opensvc_foreground_wrapper() { :; }
  _get_hps_environment() { echo "HPS_X=1"; }
  export -f hps_log hps_get_config get_path_cluster_services_dir
  export HPS_LOG="$TEST_DIR/log"
  export HPS_SYSTEM_BASE="$TEST_DIR/sys"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "supervisor runs hps-ctrl-exec-maintain loop as root, logging to syslog, once" {
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  : > "$TEST_DIR/supervisord.conf"
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  f="$TEST_DIR/supervisord.conf"
  run grep -c '^\[program:hps-ctrl-exec-maintain\]' "$f"
  [ "$output" -eq 1 ]
  run awk '/^\[program:hps-ctrl-exec-maintain\]/ {f=1} f {print} f && /^environment=/ {exit}' "$f"
  [[ "$output" == *"command=$TEST_DIR/sys/bin/hps-ctrl-exec-maintain loop"* ]]
  [[ "$output" == *"user=root"* ]]
  [[ "$output" == *"autorestart=true"* ]]
  [[ "$output" == *"stdout_logfile=syslog"* ]]
  [[ "$output" == *"stderr_logfile=syslog"* ]]
}

@test "rsyslog files the hps-ctrl-exec-maintain program like the other IPS services" {
  grep -q '"hps-log-rotate", "hps-ctrl-exec-maintain"' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
}

@test "hps-ctrl-exec-maintain: an executable tool; usage is exit 2; documented in LOGGING.md" {
  [ -x "$ROOT/bin/hps-ctrl-exec-maintain" ]
  run perl "$ROOT/bin/hps-ctrl-exec-maintain"
  [ "$status" -eq 2 ]
  [[ "$output" == *"hps-ctrl-exec-maintain once"* ]]
  run perl "$ROOT/bin/hps-ctrl-exec-maintain" purge
  [ "$status" -eq 2 ]
  grep -q 'hps-ctrl-exec-maintain loop' "$ROOT/docs/LOGGING.md"
  grep -q '14400' "$ROOT/docs/LOGGING.md"
}

@test "the loop defaults are 300 s first delay and 14400 s interval" {
  grep -q 'FIRST_DELAY => 300, INTERVAL => 14400' "$ROOT/bin/hps-ctrl-exec-maintain"
}

@test "the boot server's agent is the supervised program the tool restarts, and runs promote-cert first" {
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  : > "$TEST_DIR/supervisord.conf"
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  run awk '/^\[program:ctrl-exec-agent\]/ {f=1} f {print} f && /^environment=/ {exit}' "$TEST_DIR/supervisord.conf"
  [[ "$output" == *"promote-cert"*"exec ctrl-exec-agent serve"* ]]
  grep -q "restart.*ctrl-exec-agent" "$ROOT/bin/hps-ctrl-exec-maintain"
}

@test "hps-ctrl-exec-maintain: the usage names the staged-certificate check and its overrides" {
  run perl "$ROOT/bin/hps-ctrl-exec-maintain"
  [ "$status" -eq 2 ]
  [[ "$output" == *"cert-staged"* ]]
  [[ "$output" == *"CTRL_EXEC_AGENT"* ]]
  [[ "$output" == *"HPS_CTRL_EXEC_MAINTAIN_SUPERVISORCTL"* ]]
}

@test "LOGGING.md and ADR 0003 state that a staged certificate is adopted by a restart" {
  grep -q 'cert-staged' "$ROOT/docs/LOGGING.md"
  grep -q 'cert-staged' "$ROOT/docs/adr/0003-ctrl-exec-agent-packaging.md"
}

@test "LOGGING.md, ADR 0003 and BUNDLE.md name the node action the boot server runs on nodes with a staged certificate" {
  grep -q 'agent-cert-adopt' "$ROOT/docs/LOGGING.md"
  grep -q 'agent-cert-adopt' "$ROOT/docs/adr/0003-ctrl-exec-agent-packaging.md"
  grep -q 'agent-cert-adopt' "$ROOT/docs/BUNDLE.md"
  grep -q 'agent-cert-adopt' "$ROOT/bin/hps-ctrl-exec-maintain"
}
