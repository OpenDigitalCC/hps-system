#!/usr/bin/env bats
#
# The boot server container is host-networked, so its programs must not listen on a wildcard address. The ctrl-exec
# dispatcher's pairing listener (7444) is bound by the configuration key pairing_bind (ctrl-exec 0.14.12) to the
# cluster's network_dhcp_ip, with loopback and an error when there is no usable address; the IPS's own agent pairs on a
# loopback window (--bind 127.0.0.1). The dispatcher (ced) is a shim; nothing listens.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p1-111.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export CALLS="$TEST_DIR/calls"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/etc"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  hps_get_config() {
    case "$1" in
      active_cluster) echo "lab" ;;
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

  # ced: its version, and every call with its arguments (the pairing_bind in force when a window starts)
  cat > "$CTRL_EXEC_DISPATCHER" <<'EOT'
#!/bin/bash
case "$1" in
  --version) echo "ctrl-exec-dispatcher ${FAKE_VERSION:-0.14.30}" ;;
  pairing-mode)
    echo "ced $*" >> "$CALLS"
    echo "bind-in-conf: $(grep '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF" 2> /dev/null)" >> "$CALLS"
    ;;
esac
EOT
  chmod +x "$CTRL_EXEC_DISPATCHER"

  source "$ROOT/lib/functions.d/ctrl-exec-functions.sh"
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "ce_api_bring_up binds the pairing listener to network_dhcp_ip" {
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 192.0.2.1' "$CTRL_EXEC_DISPATCHER_CONF"
  run grep -cE '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$output" = 1 ]
  run grep -E '^pairing_bind *= *(0\.0\.0\.0|::|\*)?$' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$status" -eq 1 ]
}

@test "pairing_bind follows a change of the address and stays one line" {
  ce_api_bring_up
  FAKE_DHCP_IP=192.0.2.9 ce_api_bring_up
  grep -qx 'pairing_bind = 192.0.2.9' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -cE '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF")" -eq 1 ]
  ce_api_bring_up
  [ "$(grep -cE '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF")" -eq 1 ]
}

@test "with no network_dhcp_ip the pairing listener is on loopback and an error is logged" {
  FAKE_DHCP_IP="" run ce_api_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -q 'error ce_pairing_bind: network_dhcp_ip' "$TEST_DIR/hps.log"
}

@test "a registry read that fails gives loopback and an error" {
  cluster_registry() { return 1; }
  export -f cluster_registry
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -q 'error ce_pairing_bind: network_dhcp_ip' "$TEST_DIR/hps.log"
}

@test "a quoted registry value is taken; a value that is not an IPv4 address, or is 0.0.0.0, gives loopback" {
  FAKE_DHCP_IP='"192.0.2.77"' ce_api_bring_up
  grep -qx 'pairing_bind = 192.0.2.77' "$CTRL_EXEC_DISPATCHER_CONF"
  FAKE_DHCP_IP='not-an-ip' ce_api_bring_up
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  FAKE_DHCP_IP='192.0.2.300' ce_api_bring_up
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  FAKE_DHCP_IP='192.0.2.5' ce_api_bring_up
  FAKE_DHCP_IP='0.0.0.0' ce_api_bring_up
  grep -qx 'pairing_bind = 127.0.0.1' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -cE '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF")" -eq 1 ]
}

@test "a dispatcher older than 0.14.12 gets no pairing_bind and an error says the listener is on every address" {
  FAKE_VERSION=0.14.11 run ce_api_bring_up
  [ "$status" -eq 0 ]
  run grep -q '^pairing_bind' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$status" -eq 1 ]
  grep -q 'error ce_pairing_bind: ctrl-exec >= 0.14.12 is required.*every address' "$TEST_DIR/hps.log"
}

@test "an absent ctrl-exec.conf is left absent by the pairing bind" {
  rm -f "$CTRL_EXEC_DISPATCHER_CONF"
  run ce_pairing_bind_apply
  [ "$status" -eq 0 ]
  [ ! -e "$CTRL_EXEC_DISPATCHER_CONF" ]
}

@test "ce_pairing_window_open sets pairing_bind before it starts the listener" {
  _ce_dispatcher_direct() { return 0; }
  run ce_pairing_window_open 120
  [ "$status" -eq 0 ]
  grep -qx 'ced pairing-mode start --timeout 120' "$CALLS"
  grep -qx 'bind-in-conf: pairing_bind = 192.0.2.1' "$CALLS"
}

@test "ce_pairing_window_ensure sets pairing_bind before it starts the listener" {
  _ce_dispatcher_direct() { return 0; }
  _ce_pairing_pid() { :; }
  _ce_hosts_awaiting_pairing() { :; }
  run ce_pairing_window_ensure 60
  [ "$status" -eq 0 ]
  grep -qx 'ced pairing-mode start --timeout 60' "$CALLS"
  grep -qx 'bind-in-conf: pairing_bind = 192.0.2.1' "$CALLS"
}

# the IPS's own agent pairs from 127.0.0.1 and the approval requires that source: its window is on loopback
ips_agent_setup() {
  mkdir -p "$TEST_DIR/etc/ctrl-exec-dispatcher" "$TEST_DIR/sys/bin" "$TEST_DIR/sys/ips-admin"
  export CTRL_EXEC_DISPATCHER_CONF_DIR="$TEST_DIR/etc/ctrl-exec-dispatcher"
  export CTRL_EXEC_IPS_AGENT_ETC="$TEST_DIR/etc/ctrl-exec-agent"
  export CTRL_EXEC_IPS_AGENT_STATE="$TEST_DIR/var/lib/ctrl-exec-agent"
  export CTRL_EXEC_PERSIST_AGENT_CONF="$TEST_DIR/srv/ctrl-exec/agent-conf"
  export CTRL_EXEC_PERSIST_AGENT_STATE="$TEST_DIR/srv/ctrl-exec/agent-state"
  export CTRL_EXEC_AGENT="$TEST_DIR/bin/ctrl-exec-agent"
  export CTRL_EXEC_EXECUTOR="$TEST_DIR/bin/ctrl-exec-executor"
  export HPS_SYSTEM_BASE="$TEST_DIR/sys"
  export CE_IPS_AGENT_PAIR_WAIT=2
  export FAKE_REQID=ab12cd34
  local fpr="SHA256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  cat > "$CTRL_EXEC_DISPATCHER" <<EOT
#!/bin/bash
case "\$1" in
  --version) echo "ctrl-exec-dispatcher \${FAKE_VERSION:-0.14.30}" ;;
  ca-fingerprint) echo "$fpr" ;;
  pairing-mode) echo "ced \$*" >> "\$CALLS" ;;
  list-requests)
    echo "ID        HOSTNAME   SOURCE IP"
    echo "\$FAKE_REQID ips.lab.hps 127.0.0.1 - 123456 (v2)" ;;
  approve) echo cert > "\$CTRL_EXEC_IPS_AGENT_ETC/agent.crt" ;;
esac
EOT
  cat > "$CTRL_EXEC_AGENT" <<'EOT'
#!/bin/bash
if [[ "$1" == --version ]]; then echo "ctrl-exec-agent 0.14.30"; exit 0; fi
echo "agent $*" >> "$CALLS"
[[ "$1" == request-pairing ]] && echo "$FAKE_REQID"
exit 0
EOT
  printf '#!/bin/bash\n' > "$TEST_DIR/sys/bin/hps-operator"
  chmod +x "$CTRL_EXEC_DISPATCHER" "$CTRL_EXEC_AGENT" "$TEST_DIR/sys/bin/hps-operator"
  _ce_is_root() { return 0; }
  cluster_dns_domain() { echo "lab.hps"; }
  fqdn_join() { printf '%s.%s\n' "$1" "$2"; }
  ce_agent_names() { :; }
  _ce_tarball_install() { :; }
}

@test "the IPS agent's own pairing window is bound to 127.0.0.1, and its request goes to 127.0.0.1" {
  ips_agent_setup
  run ce_ips_agent_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'ced pairing-mode start --timeout 120 --bind 127.0.0.1' "$CALLS"
  grep -q '^agent request-pairing --dispatcher 127.0.0.1 ' "$CALLS"
  grep -qx 'ced pairing-mode stop' "$CALLS"
}

@test "with a dispatcher older than 0.14.12 the agent's window is started without --bind" {
  ips_agent_setup
  FAKE_VERSION=0.14.11 run ce_ips_agent_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'ced pairing-mode start --timeout 120' "$CALLS"
}

@test "the IPS agent itself listens on 127.0.0.1 only" {
  ips_agent_setup
  run ce_ips_agent_bring_up
  [ "$status" -eq 0 ]
  grep -qx 'bind = 127.0.0.1' "$CTRL_EXEC_IPS_AGENT_ETC/agent.conf"
}

@test "no generator of the container's services writes a wildcard listen address" {
  run grep -nE '^(listen-address|bindaddress|server\.bind|pairing_bind|api_bind)[ =]+(0\.0\.0\.0|::|"0\.0\.0\.0"|"::")' \
    "$ROOT"/lib/functions.d/create-config-*.sh "$ROOT/lib/functions.d/ctrl-exec-functions.sh" "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [ "$status" -eq 1 ]
}
