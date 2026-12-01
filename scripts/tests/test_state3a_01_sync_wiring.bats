#!/usr/bin/env bats
#
# Wiring of hps-state-sync (docs/STATE.md, "The timer"): the supervisor program, the two cluster keys in every
# catalogue with their defaults, the rsyslog program list, the usage of the tools and the files of the
# bootstrap layer. The behaviour of the pass is t/397-state-sync.t.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/state3a-01.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  mkdir -p "$TEST_DIR/services" "$TEST_DIR/sys" "$TEST_DIR/res" "$TEST_DIR/log"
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

@test "supervisor runs hps-state-sync loop as root, logging to syslog, once" {
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  : > "$TEST_DIR/supervisord.conf"
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  run supervisor_configure_core_services
  [ "$status" -eq 0 ]
  f="$TEST_DIR/supervisord.conf"
  run grep -c '^\[program:hps-state-sync\]' "$f"
  [ "$output" -eq 1 ]
  run awk '/^\[program:hps-state-sync\]/ {f=1} f {print} f && /^environment=/ {exit}' "$f"
  [[ "$output" == *"command=$TEST_DIR/sys/bin/hps-state-sync loop"* ]]
  [[ "$output" == *"user=root"* ]]
  [[ "$output" == *"autorestart=true"* ]]
  [[ "$output" == *"stopsignal=TERM"* ]]
  [[ "$output" == *"stdout_logfile=syslog"* ]]
  [[ "$output" == *"stderr_logfile=syslog"* ]]
}

@test "the two cluster keys are in the catalogue, the registry keys and CLUSTER-CONFIG.md, with their defaults and ranges" {
  for trip in ips_state_sync_seconds:15:5..3600 ips_state_keep_archives:3:1..20; do
    k="${trip%%:*}"
    rest="${trip#*:}"
    d="${rest%%:*}"
    r="${rest#*:}"
    grep -q "^| \`$k\` | operator | .* | \`int:$r\` | \`$d\` | no |$" "$ROOT/docs/CLUSTER-CONFIG.md"
    grep -q "^| \`$k\` | \`int\` | hps-cluster-config; " "$ROOT/docs/REGISTRY-KEYS.md"
    grep -q "key => '$k'.*" "$ROOT/lib/perl/HPS/ClusterConfig.pm"
    run perl -I"$ROOT/lib/perl" -MHPS::ClusterConfig -e 'my $q = HPS::ClusterConfig::question($ARGV[0]); print $q->{default}, " ", $q->{rule}' "$k"
    [ "$output" = "$d int:$r" ]
  done
}

@test "the host key state_generation is in the catalogue and the registry key document" {
  grep -q '^| `state_generation` | `json` | ' "$ROOT/docs/REGISTRY-KEYS.md"
}

@test "rsyslog keeps the log of hps-state-sync with the other IPS programs" {
  grep -q '"hps-dhcp-guard", "hps-state-sync"\]' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
}

@test "hps-state-sync: an executable tool; usage is exit 2" {
  [ -x "$ROOT/bin/hps-state-sync" ]
  run perl "$ROOT/bin/hps-state-sync"
  [ "$status" -eq 2 ]
  [[ "$output" == *"hps-state-sync loop"* ]]
  run perl "$ROOT/bin/hps-state-sync" purge
  [ "$status" -eq 2 ]
}

@test "hps-jobs names state-push in its usage and the document lists it" {
  run perl "$ROOT/bin/hps-jobs" --help
  [[ "$output" == *"state-push"* ]]
  grep -q 'state-push' "$ROOT/docs/SECURITY.md"
  grep -q 'state-push' "$ROOT/docs/adr/0006-ips-privilege-split.md"
}

@test "the bootstrap allowlist lists the two scripts, and each is there and executable" {
  grep -qx 'ips-state-receive profile=bootstrap input=raw' "$ROOT/bootstrap/allowlist"
  grep -qx 'ips-state-status profile=bootstrap' "$ROOT/bootstrap/allowlist"
  for s in ips-state-receive ips-state-status; do
    [ -x "$ROOT/bootstrap/scripts/$s" ]
    [ "$(head -1 "$ROOT/bootstrap/scripts/$s")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$ROOT/bootstrap/scripts/$s"
    shellcheck -S warning "$ROOT/bootstrap/scripts/$s"
  done
}
