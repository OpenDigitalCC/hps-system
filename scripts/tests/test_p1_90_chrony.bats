#!/usr/bin/env bats
#
# CS-1.9: the IPS time server. create_config_chrony output, the chronyd
# supervisor program block, and that service preparation generates the config.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p1-90.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/services"

  hps_log() { :; }
  hps_get_config() {
    case "$1" in
      cluster_services) echo "$TEST_DIR/services" ;;
      active_cluster)   echo "lab" ;;
      *) return 1 ;;
    esac
  }
  cluster_registry() {
    # cluster_registry <cluster> get <key>
    case "$3" in
      network_dhcp_ip)       echo "${FAKE_IP-192.0.2.1}" ;;
      network_cidr)          echo "192.0.2.0/24" ;;
      network_time_upstream) echo "${FAKE_UPSTREAM-}" ;;
    esac
  }
  export -f hps_log hps_get_config cluster_registry
  source "$ROOT/lib/functions.d/create-config-chrony.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "chrony.conf serves the cluster network from the IPS address" {
  run create_config_chrony
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/chrony.conf"
  grep -qx 'allow 192.0.2.0/24' "$conf"
  grep -qx 'bindaddress 192.0.2.1' "$conf"
  grep -qx 'local stratum 10' "$conf"
  grep -qx "driftfile $TEST_DIR/services/chrony.drift" "$conf"
}

@test "chrony.conf has no upstream by default" {
  run create_config_chrony
  [ "$status" -eq 0 ]
  if grep -qE '^(pool|server) ' "$TEST_DIR/services/chrony.conf"; then return 1; fi
}

@test "network_time_upstream adds one server line per name" {
  export FAKE_UPSTREAM="2.debian.pool.ntp.org time.example.net"
  run create_config_chrony
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/services/chrony.conf"
  grep -qx 'server 2.debian.pool.ntp.org iburst' "$conf"
  grep -qx 'server time.example.net iburst' "$conf"
}

@test "a malformed upstream name is refused and nothing is written" {
  export FAKE_UPSTREAM='bad;name'
  run create_config_chrony
  [ "$status" -eq 1 ]
  [ ! -f "$TEST_DIR/services/chrony.conf" ]
}

@test "no network_dhcp_ip is refused" {
  export FAKE_IP=""
  run create_config_chrony
  [ "$status" -eq 1 ]
  [ ! -f "$TEST_DIR/services/chrony.conf" ]
}

@test "supervisord gets one chronyd program in the foreground on the generated config" {
  export HPS_LOG="$TEST_DIR/log" HPS_SYSTEM_BASE=/opt/hps
  mkdir -p "$HPS_LOG"
  : > "$TEST_DIR/supervisord.conf"
  hps_get_config() {
    case "$1" in
      supervisord_conf) echo "$TEST_DIR/supervisord.conf" ;;
      cluster_services) echo "$TEST_DIR/services" ;;
      active_cluster)   echo "lab" ;;
    esac
  }
  _get_hps_environment() { echo "HPS_X=1"; }
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  conf="$TEST_DIR/supervisord.conf"
  run grep -c '^\[program:chronyd\]' "$conf"
  [ "$output" -eq 1 ]
  grep -qx "command=/opt/hps/bin/hps-chronyd-start $TEST_DIR/services/chrony.conf $HPS_LOG/supervisor/chronyd.stderr.log" "$conf"
  sed -n '/^\[program:chronyd\]/,/^$/p' "$conf" | grep -qx 'stderr_logfile=syslog'
}

# --- bin/hps-chronyd-start: a stale pid file of the previous run never keeps chronyd down ---

start_fixture() {
  RUN="$TEST_DIR/run-chrony"
  PROCD="$TEST_DIR/proc"
  mkdir -p "$RUN" "$PROCD/3588" "$PROCD/10"
  echo ctrl-exec-agent > "$PROCD/3588/comm"
  echo bash > "$PROCD/10/comm"
  : > "$TEST_DIR/services/chrony.conf"
  # a stand-in chronyd: records that it was started and what the run directory held
  cat > "$TEST_DIR/chronyd" <<'EOF'
#!/bin/bash
{ echo "args: $*"; ls "$HPS_CHRONY_RUN_DIR" 2> /dev/null || true; } > "$TEST_DIR/started"
EOF
  chmod +x "$TEST_DIR/chronyd"
  export HPS_CHRONY_RUN_DIR="$RUN" HPS_PROC_DIR="$PROCD" HPS_CHRONYD="$TEST_DIR/chronyd"
}

@test "chronyd start: a stale pid file naming a live foreign process is removed, with the socket, and chronyd is started" {
  start_fixture
  echo 3588 > "$RUN/chronyd.pid"
  : > "$RUN/chronyd.sock"
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"removing stale"*"chronyd.pid (names pid 3588, which is not a chronyd)"* ]]
  [ ! -e "$RUN/chronyd.pid" ]
  [ ! -e "$RUN/chronyd.sock" ]
  grep -qx "args: -d -x -u root -f $TEST_DIR/services/chrony.conf" "$TEST_DIR/started"
}

@test "chronyd start: a pid file naming a dead pid is removed too" {
  start_fixture
  echo 31999 > "$RUN/chronyd.pid"
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf"
  [ "$status" -eq 0 ]
  [ ! -e "$RUN/chronyd.pid" ]
  [ -f "$TEST_DIR/started" ]
}

@test "chronyd start: with a chronyd running the files are left alone (a second start does not break the first)" {
  start_fixture
  mkdir -p "$PROCD/4242"
  echo chronyd > "$PROCD/4242/comm"
  echo 4242 > "$RUN/chronyd.pid"
  : > "$RUN/chronyd.sock"
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"a chronyd runs already"* ]]
  [ -e "$RUN/chronyd.pid" ]
  [ -e "$RUN/chronyd.sock" ]
  [ "$(cat "$RUN/chronyd.pid")" = 4242 ]
}

@test "chronyd start: an empty run directory and a missing one start chronyd" {
  start_fixture
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf"
  [ "$status" -eq 0 ]
  rm -f "$TEST_DIR/started"
  rmdir "$RUN"
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf"
  [ "$status" -eq 0 ]
  [ -f "$TEST_DIR/started" ]
}

@test "chronyd start: stderr is also kept in the file, truncated at each start; chronyd is the exec'd process" {
  start_fixture
  cat > "$TEST_DIR/chronyd" <<'STUB'
#!/bin/bash
echo "$$" > "$TEST_DIR/pid"
echo "Another chronyd may already be running (pid=3588)" >&2
STUB
  mkdir -p "$TEST_DIR/sub"
  printf 'old start\n' > "$TEST_DIR/sub/err.log"
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf" "$TEST_DIR/sub/err.log"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Another chronyd may already be running (pid=3588)"* ]]
  sleep 0.5
  grep -q 'Another chronyd may already be running (pid=3588)' "$TEST_DIR/sub/err.log"
  run grep -c 'old start' "$TEST_DIR/sub/err.log"
  [ "$output" = 0 ]
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/services/chrony.conf" "$TEST_DIR/sub/err.log"
  sleep 0.5
  run grep -c 'Another chronyd' "$TEST_DIR/sub/err.log"
  [ "$output" = 1 ]
}

@test "chronyd start: no or a missing configuration is a usage error" {
  run "$ROOT/bin/hps-chronyd-start"
  [ "$status" -eq 2 ]
  run "$ROOT/bin/hps-chronyd-start" "$TEST_DIR/none.conf"
  [ "$status" -eq 2 ]
}

@test "service preparation generates the chrony config" {
  source "$ROOT/lib/functions.d/supervisor-functions.sh"
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  supervisor_populate_tftp() { :; }
  os_seed_nixos() { :; }
  create_config_lighttpd() { :; }
  create_config_dnsmasq() { :; }
  update_dns_dhcp_files() { :; }
  create_config_rsyslog() { :; }
  create_config_chrony() { echo chrony >> "$CALLS"; }
  run supervisor_prepare_services
  [ "$status" -eq 0 ]
  grep -qx chrony "$CALLS"
}

@test "cluster-bootstrap writes network_time_upstream: empty by default, the given servers with --time-upstream" {
  export HPS_SYSTEM_PATH="$ROOT"
  mkdir -p "$TEST_DIR/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_RESOLV_CONF="$TEST_DIR/resolv.conf"
  export HPS_BASE="$TEST_DIR/base"
  args=(--name lab --dhcp-iface ens9 --network 10.100.1.0/24 --ips-ip 10.100.1.1
        --dhcp-range 10.100.1.100-10.100.1.199)
  run "$ROOT/scripts/cluster-bootstrap.sh" "${args[@]}"
  [ "$status" -eq 0 ]
  db="$HPS_BASE/hps-config/clusters/lab/cluster.db"
  [ "$(jq -r . "$db/network_time_upstream.json")" = "" ]
  [ "$(jq -r . "$db/network_time_server.json")" = "10.100.1.1" ]
  [[ "$output" == *network_time_upstream* ]]
  run "$ROOT/scripts/cluster-bootstrap.sh" "${args[@]}" --force --time-upstream "0.pool.example.net ntp2.example.net"
  [ "$status" -eq 0 ]
  [ "$(jq -r . "$db/network_time_upstream.json")" = "0.pool.example.net ntp2.example.net" ]
  run "$ROOT/scripts/cluster-bootstrap.sh" "${args[@]}" --force --time-upstream "bad;name"
  [ "$status" -eq 1 ]
}
