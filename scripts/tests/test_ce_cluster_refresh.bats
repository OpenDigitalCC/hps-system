#!/usr/bin/env bats
#
# A boot server container that starts with no cluster brings the dispatcher up with pairing_bind = 127.0.0.1
# (no network_dhcp_ip yet). A cluster created afterwards and its services started must not leave it there: the
# pairing window the boot server opens would listen on loopback and no node's request would reach it.
# ce_dispatcher_cluster_refresh (scripts/cluster-start-services.sh, cli/cluster-configure.sh) writes the
# dispatcher configuration again and restarts ctrl-exec-api when the file changed and the program runs.
# The dispatcher and supervisorctl are shims; nothing listens.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/ce-refresh.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/etc"
  : > "$TEST_DIR/sv.log"
  : > "$TEST_DIR/supervisord.conf"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  hps_get_config() {
    case "$1" in
      active_cluster) echo "lab" ;;
      supervisord_conf) echo "$TEST_DIR/supervisord.conf" ;;
      *) return 1 ;;
    esac
  }
  cluster_registry() {
    case "$3" in
      network_dhcp_ip) echo "${FAKE_DHCP_IP-192.0.2.1}" ;;
      *) return 1 ;;
    esac
  }
  export -f hps_log hps_get_config cluster_registry

  export CTRL_EXEC_DISPATCHER_CONF="$TEST_DIR/etc/ctrl-exec.conf"
  export CTRL_EXEC_DISPATCHER="$TEST_DIR/bin/ced"
  export CTRL_EXEC_API_SOCKET="$TEST_DIR/run/api.sock"
  export CTRL_EXEC_CLI_INSTALLED="$TEST_DIR/usr/share/ce/ctrl-exec-cli"
  export CTRL_EXEC_CLI_LINK="$TEST_DIR/bin/ctrl-exec-cli"
  export CTRL_EXEC_API_PLUGINS_DEB="$TEST_DIR/none.deb"
  export PATH="$TEST_DIR/bin:$PATH"
  printf 'port = 7443\n' > "$CTRL_EXEC_DISPATCHER_CONF"

  printf '#!/bin/bash\n[[ "$1" == --version ]] && echo "ctrl-exec-dispatcher 0.14.30"\nexit 0\n' > "$CTRL_EXEC_DISPATCHER"
  # supervisorctl: status of ctrl-exec-api says RUNNING when FAKE_API_RUNNING=1; every restart is logged
  cat > "$TEST_DIR/bin/supervisorctl" <<'EOT'
#!/bin/bash
shift 2
case "$1" in
  status) [[ "${FAKE_API_RUNNING:-1}" == 1 ]] && echo "ctrl-exec-api RUNNING pid 1" || echo "ctrl-exec-api STOPPED"; exit 0 ;;
  restart) echo "restart $2" >> "$TEST_DIR/sv.log"; echo "ctrl-exec-api: started" ;;
esac
EOT
  chmod +x "$CTRL_EXEC_DISPATCHER" "$TEST_DIR/bin/supervisorctl"

  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  source "$ROOT/lib/functions.d/supervisor-functions.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

restarts() { grep -c '^restart ctrl-exec-api$' "$TEST_DIR/sv.log" || true; }

@test "a container that started with no cluster: the cluster's address is written and the API restarted" {
  FAKE_DHCP_IP="" ce_api_bring_up
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 192.0.2.1' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -cE '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF")" -eq 1 ]
  [ "$(restarts)" -eq 1 ]
  grep -q 'ce_dispatcher_cluster_refresh: the dispatcher configuration changed' "$TEST_DIR/hps.log"
}

@test "the service address is the cluster's network_dhcp_ip, so it is the one written" {
  FAKE_DHCP_IP="" ce_api_bring_up
  FAKE_DHCP_IP=192.0.2.200 run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 192.0.2.200' "$CTRL_EXEC_DISPATCHER_CONF"
}

@test "a container that started with a cluster: nothing changes and nothing restarts" {
  ce_api_bring_up
  cp "$CTRL_EXEC_DISPATCHER_CONF" "$TEST_DIR/conf.before"
  run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  cmp "$TEST_DIR/conf.before" "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(restarts)" -eq 0 ]
}

@test "running it twice changes nothing the second time" {
  FAKE_DHCP_IP="" ce_api_bring_up
  ce_dispatcher_cluster_refresh
  cp "$CTRL_EXEC_DISPATCHER_CONF" "$TEST_DIR/conf.after1"
  run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  cmp "$TEST_DIR/conf.after1" "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(restarts)" -eq 1 ]
}

@test "ctrl-exec-api not running: the file is written and no restart is asked" {
  FAKE_DHCP_IP="" ce_api_bring_up
  FAKE_API_RUNNING=0 run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 192.0.2.1' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(restarts)" -eq 0 ]
}

@test "no dispatcher configuration file: nothing is done" {
  rm -f "$CTRL_EXEC_DISPATCHER_CONF"
  run ce_dispatcher_cluster_refresh
  [ "$status" -eq 0 ]
  [ ! -e "$CTRL_EXEC_DISPATCHER_CONF" ]
  [ "$(restarts)" -eq 0 ]
}

@test "the start-services script and the CLI call the refresh, the script before the IPS agent" {
  grep -q 'ce_dispatcher_cluster_refresh' "$ROOT/cli/cluster-configure.sh"
  run grep -n 'ce_dispatcher_cluster_refresh ||\|ce_ips_agent_bring_up ||' "$ROOT/scripts/cluster-start-services.sh"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == *ce_dispatcher_cluster_refresh* ]]
  [[ "${lines[1]}" == *ce_ips_agent_bring_up* ]]
}
