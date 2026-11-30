#!/usr/bin/env bats
#
# The ctrl-exec executor on the boot server (docs/OPERATOR.md "The local agent"): when the image
# carries ctrl-exec-executor (the 0.14.9 tarball builds it with gcc and libcap-dev), the agent's
# agent.conf sets executor_socket so the ips-admin profile is applied, and supervisord runs
# program:ctrl-exec-executor before the agent. An image without it is written as before: no
# executor_socket, no program. The executor and the agent are shims.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-352.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  export -f hps_log
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/sys/ips-admin" "$TEST_DIR/etc"
  export CTRL_EXEC_IPS_AGENT_ETC="$TEST_DIR/etc/ctrl-exec-agent"
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/etc/ctrl-exec-dispatcher"
  export HPS_SYSTEM_BASE="$TEST_DIR/sys"
  export CTRL_EXEC_EXECUTOR="$TEST_DIR/bin/ctrl-exec-executor"
  export CTRL_EXEC_EXECUTOR_SOCKET="$TEST_DIR/run/ctrl-exec-agent/exec.sock"
  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

with_executor() {
  printf '#!/bin/sh\nexit 0\n' > "$CTRL_EXEC_EXECUTOR"
  chmod +x "$CTRL_EXEC_EXECUTOR"
}

supervisor() {
  mkdir -p "$TEST_DIR/services" "$TEST_DIR/log"
  : > "$TEST_DIR/supervisord.conf"
  hps_get_config() {
    case "$1" in
      cluster_services) echo "$TEST_DIR/services" ;;
      active_cluster) echo lab ;;
      supervisord_conf) echo "$TEST_DIR/supervisord.conf" ;;
      *) return 1 ;;
    esac
  }
  install_opensvc_foreground_wrapper() { :; }
  _get_hps_environment() { echo "HPS_X=1"; }
  export HPS_LOG="$TEST_DIR/log"
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  supervisor_configure_core_services
  supervisor_configure_core_services
}

@test "no executor in the image: agent.conf has no executor_socket, and says the profile is not applied" {
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  c="$CTRL_EXEC_IPS_AGENT_ETC/agent.conf"
  run ! grep -q '^executor_socket' "$c"
  grep -q 'No executor in the IPS image' "$c"
  grep -qx '\[profile ips-admin\]' "$c"
}

@test "the executor installed: agent.conf sets executor_socket once, the profiles stay" {
  with_executor
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  c="$CTRL_EXEC_IPS_AGENT_ETC/agent.conf"
  [ "$(grep -c '^executor_socket' "$c")" -eq 1 ]
  grep -qx "executor_socket = $CTRL_EXEC_EXECUTOR_SOCKET" "$c"
  run ! grep -q 'No executor in the IPS image' "$c"
  grep -qx '\[profile ips-admin\]' "$c"
  grep -qx 'run_as = root' "$c"
  grep -qx 'bind = 127.0.0.1' "$c"
  # rewritten at every start: the executor going away takes the line with it
  rm -f "$CTRL_EXEC_EXECUTOR"
  run ce_ips_agent_write_config ips.lab.hps
  run ! grep -q '^executor_socket' "$c"
}

@test "supervisord: program:ctrl-exec-executor, started first, only with the executor, once" {
  with_executor
  supervisor
  [ "$(grep -c '^\[program:ctrl-exec-executor\]' "$TEST_DIR/supervisord.conf")" -eq 1 ]
  b=$(awk '$0 == "[program:ctrl-exec-executor]" {f=1; next} /^\[/ {f=0} f' "$TEST_DIR/supervisord.conf")
  [[ "$b" == *"serve $CTRL_EXEC_EXECUTOR_SOCKET $CTRL_EXEC_IPS_AGENT_ETC/agent.conf $CTRL_EXEC_IPS_AGENT_ETC/scripts.conf root'"* ]]
  [[ "$b" == *"exec $CTRL_EXEC_EXECUTOR serve"* ]]
  [[ "$b" == *"priority=50"* ]]
  [[ "$b" == *"user=root"* ]]
  [[ "$b" == *"stdout_logfile=syslog"* ]]
  # the agent is still there, with the default priority
  [ "$(grep -c '^\[program:ctrl-exec-agent\]' "$TEST_DIR/supervisord.conf")" -eq 1 ]
  a=$(awk '$0 == "[program:ctrl-exec-agent]" {f=1; next} /^\[/ {f=0} f' "$TEST_DIR/supervisord.conf")
  [[ "$a" != *"priority="* ]]
}

@test "supervisord: no executor, no program (an older image keeps working)" {
  supervisor
  run ! grep -q 'ctrl-exec-executor' "$TEST_DIR/supervisord.conf"
  grep -q '^\[program:ctrl-exec-agent\]' "$TEST_DIR/supervisord.conf"
}

@test "bring-up says which it is: the executor applies the profile, or the profile is declared only" {
  : > "$TEST_DIR/hps.log"
  with_executor
  _ce_tarball_version() { return 1; }
  cluster_dns_domain() { echo lab.hps; }
  fqdn_join() { printf '%s.%s\n' "$1" "$2"; }
  ce_agent_names() { echo ips.lab.hps; }
  _ce_is_root() { return 0; }
  export CTRL_EXEC_PERSIST_AGENT_CONF="$TEST_DIR/srv/agent-conf" CTRL_EXEC_PERSIST_AGENT_STATE="$TEST_DIR/srv/agent-state"
  export CTRL_EXEC_IPS_AGENT_STATE="$TEST_DIR/var/agent"
  printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/bin/agent"
  chmod +x "$TEST_DIR/bin/agent"
  export CTRL_EXEC_AGENT="$TEST_DIR/bin/agent"
  mkdir -p "$TEST_DIR/srv/agent-conf"
  echo cert > "$TEST_DIR/srv/agent-conf/agent.crt"
  _ce_dispatcher_at_least() { return 1; }
  run ce_ips_agent_bring_up
  [ "$status" -eq 0 ]
  grep -q 'the executor is installed: the ips-admin profile is applied' "$TEST_DIR/hps.log"
  rm -f "$CTRL_EXEC_EXECUTOR"
  : > "$TEST_DIR/hps.log"
  run ce_ips_agent_bring_up
  [ "$status" -eq 0 ]
  grep -q 'no executor in this image: the ips-admin profile is declared, not applied' "$TEST_DIR/hps.log"
}

@test "the executor's lines are audit lines, filed with the agent's" {
  [[ " ${RSYSLOG_AUDIT_PROGRAMS[*]:-} " == *" ctrl-exec-executor "* ]] \
    || { source "$ROOT/lib/functions.d/create-config-rsyslog.sh"; [[ " ${RSYSLOG_AUDIT_PROGRAMS[*]} " == *" ctrl-exec-executor "* ]]; }
}
