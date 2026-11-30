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
  # Shims for the group calls of ce_ips_agent_root_groups: the groups in $TEST_DIR/groups exist,
  # root is in those of $TEST_DIR/root-groups, usermod records its call and adds the group
  # (or exits 1 when $TEST_DIR/usermod-fails exists).
  printf 'ctrl-exec\nhps\n' > "$TEST_DIR/groups"
  : > "$TEST_DIR/root-groups"
  : > "$TEST_DIR/usermod.calls"
  cat > "$TEST_DIR/bin/getent" <<'SH'
#!/bin/sh
[ "$1" = group ] && grep -qx "$2" "$TEST_DIR/groups" && exit 0
exit 2
SH
  cat > "$TEST_DIR/bin/id" <<'SH'
#!/bin/sh
if [ "$1" = -nG ] && [ "$2" = root ]; then
  echo "root $(tr '\n' ' ' < "$TEST_DIR/root-groups")"
  exit 0
fi
exec /usr/bin/id "$@"
SH
  cat > "$TEST_DIR/bin/usermod" <<'SH'
#!/bin/sh
echo "$*" >> "$TEST_DIR/usermod.calls"
[ -e "$TEST_DIR/usermod-fails" ] && exit 1
echo "$2" >> "$TEST_DIR/root-groups"
exit 0
SH
  chmod +x "$TEST_DIR/bin/getent" "$TEST_DIR/bin/id" "$TEST_DIR/bin/usermod"
  export PATH="$TEST_DIR/bin:$PATH"
  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
}

@test "the ips-admin profile lists its capabilities, with or without the executor" {
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  c="$CTRL_EXEC_IPS_AGENT_ETC/agent.conf"
  grep -qx 'caps = CAP_CHOWN, CAP_FOWNER, CAP_FSETID' "$c"
  # no executor: root's groups are left alone
  [ ! -s "$TEST_DIR/usermod.calls" ]
}

@test "the executor installed: root is put in ctrl-exec and hps, once" {
  with_executor
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  grep -qx -- '-aG ctrl-exec root' "$TEST_DIR/usermod.calls"
  grep -qx -- '-aG hps root' "$TEST_DIR/usermod.calls"
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$TEST_DIR/usermod.calls")" -eq 2 ]
}

@test "a group that does not exist is named and skipped; a group that cannot be given is logged and the bring-up goes on" {
  with_executor
  printf 'ctrl-exec\n' > "$TEST_DIR/groups"
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  grep -q 'group hps does not exist' "$TEST_DIR/hps.log"
  run ! grep -q -- '-aG hps root' "$TEST_DIR/usermod.calls"
  : > "$TEST_DIR/root-groups"
  touch "$TEST_DIR/usermod-fails"
  run ce_ips_agent_write_config ips.lab.hps
  [ "$status" -eq 0 ]
  grep -q 'could not add root to group ctrl-exec' "$TEST_DIR/hps.log"
  run ce_ips_agent_root_groups
  [ "$status" -eq 1 ]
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
