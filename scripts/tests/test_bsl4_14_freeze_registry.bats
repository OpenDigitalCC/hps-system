#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The freeze of the IPS state (docs/STATE.md, "The freeze"), the Bash side: every write of lib/hps-registry.sh
# (host_registry, cluster_registry, system_registry, os_registry, json_registry set, delete, destroy) and
# os_config_undefine_section refuses with one line that names the freeze, exit 4, and writes nothing: the generation
# and a checksum of the whole config tree (directories and lock files included) are the same afterwards. Reads work,
# a registry outside the config tree is no state, and a thaw lets the writes through again.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl4-14.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export HPS_CONFIG_BASE="$TEST_DIR/srv/hps-config"
  export HPS_SYSTEM_REGISTRY="$HPS_CONFIG_BASE/system.db"
  export HPS_STATE_NO_SYSLOG=1
  mkdir -p "$HPS_CONFIG_BASE/clusters/lab/cluster.db" "$HPS_CONFIG_BASE/clusters/lab/hosts" "$TEST_DIR/srv/ctrl-exec"
  hps_log() { :; }
  make_timestamp() { date -u '+%Y-%m-%d %H:%M:%S UTC'; }
  hps_get_config() {
    case "$1" in
      config_base) echo "$HPS_CONFIG_BASE" ;;
      cluster_hosts) echo "$HPS_CONFIG_BASE/clusters/lab/hosts" ;;
      *) return 1 ;;
    esac
  }
  export -f hps_log make_timestamp hps_get_config
  # shellcheck source=/dev/null
  source "$ROOT/lib/hps-state.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/hps-registry.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/os-functions.sh"
  # shellcheck source=/dev/null
  source "$ROOT/lib/functions.d/network-functions.sh"
  MAC="52:54:00:aa:bb:cc"
  system_registry set ACTIVE_CLUSTER lab
  host_registry "$MAC" set STATE UNCONFIGURED
  cluster_registry lab set network_dhcp_ip 192.0.2.1
  os_registry "x86_64:test:1" set k v
}

teardown() {
  rm -rf "$TEST_DIR"
}

# tree: one checksum of every path of the config tree, with kind and (for a file) the content
tree() {
  (cd "$HPS_CONFIG_BASE" && find . -printf '%p %y\n' | LC_ALL=C sort && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum) | sha256sum
}

gen() { hps_generation_read "$HPS_CONFIG_BASE"; }

freeze() {
  run perl -I"$ROOT/lib/perl" "$ROOT/bin/hps-state" freeze --reason cutover --root "$TEST_DIR/srv"
  [ "$status" -eq 0 ]
}

# refused <name> <command...>: the command exits 4 with the freeze line on standard error, and writes nothing
refused() {
  local before_tree before_gen
  before_tree=$(tree)
  before_gen=$(gen)
  run --separate-stderr "${@:2}"
  [ "$status" -eq 4 ] || { echo "$1: exit $status: $output $stderr"; false; }
  [[ "$stderr" =~ ^refused:\ the\ state\ is\ frozen\ since\ [0-9T:Z-]+\ by\ [^\ ]+\ \(reason\ cutover\):\ hps-state\ thaw\ ends\ the\ freeze$ ]] || { echo "$1: stderr: $stderr"; false; }
  [ "$(gen)" == "$before_gen" ] || { echo "$1: the generation moved"; false; }
  [ "$(tree)" == "$before_tree" ] || { echo "$1: the config tree changed"; false; }
}

@test "before the freeze every write works and moves the generation" {
  g=$(gen)
  host_registry "$MAC" set STATE INSTALLED
  [ "$(gen)" -gt "$g" ]
}

@test "frozen: every write of the Bash registry refuses (4), one line, and writes nothing" {
  freeze
  refused host_set host_registry "$MAC" set STATE INSTALLED
  refused host_set_new host_registry "52:54:00:aa:bb:dd" set STATE HELD
  refused host_delete host_registry "$MAC" delete STATE
  refused host_unset host_registry "$MAC" unset STATE
  refused host_destroy host_registry "$MAC" destroy
  refused cluster_set cluster_registry lab set network_dhcp_ip 192.0.2.9
  refused cluster_delete cluster_registry lab delete network_dhcp_ip
  refused system_set system_registry set ACTIVE_CLUSTER other
  refused os_set os_registry "x86_64:test:1" set k w
  refused os_set_new os_registry "x86_64:test:2" set k w
  refused os_delete os_registry "x86_64:test:1" delete k
  refused os_destroy os_registry "x86_64:test:1" destroy
  refused os_undefine os_config_undefine_section "x86_64:test:1"
  refused json_set json_registry "$HPS_CONFIG_BASE/clusters/lab/hosts/525400aabbcc.db" set NEW '"v"'
  refused json_delete json_registry "$HPS_CONFIG_BASE/clusters/lab/hosts/525400aabbcc.db" delete STATE
  refused json_destroy json_registry "$HPS_CONFIG_BASE/clusters/lab/hosts/525400aabbcc.db" destroy
}

@test "frozen: reads of the Bash registry work" {
  freeze
  before=$(tree)
  run host_registry "$MAC" get STATE
  [ "$status" -eq 0 ]
  [ "$output" == UNCONFIGURED ]
  run cluster_registry lab get network_dhcp_ip
  [ "$output" == 192.0.2.1 ]
  run host_registry "$MAC" exists STATE
  [ "$status" -eq 0 ]
  run os_registry "x86_64:test:1" get k
  [ "$output" == v ]
  [ "$(tree)" == "$before" ]
}

@test "frozen: a registry kept outside the config tree is no state and is written" {
  freeze
  g=$(gen)
  run json_registry "$TEST_DIR/elsewhere.db" set K '"v"'
  [ "$status" -eq 0 ]
  [ "$(gen)" == "$g" ]
}

@test "frozen: hps_freeze_line and the Perl line are one text" {
  freeze
  run hps_freeze_line "$HPS_CONFIG_BASE"
  [ "$status" -eq 0 ]
  perl_line=$(perl -I"$ROOT/lib/perl" -MHPS::Freeze -e 'print HPS::Freeze::refusal($ARGV[0]), "\n"' "$HPS_CONFIG_BASE")
  [ "$output" == "$perl_line" ]
}

@test "a FREEZE file that cannot be read still means frozen" {
  printf 'garbage\n' > "$HPS_CONFIG_BASE/FREEZE"
  run hps_freeze_line "$HPS_CONFIG_BASE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"frozen since 1970-01-01T00:00:00Z by unknown"* ]]
}

@test "thaw: the writes work again and move the generation" {
  freeze
  run perl -I"$ROOT/lib/perl" "$ROOT/bin/hps-state" thaw --root "$TEST_DIR/srv"
  [ "$status" -eq 0 ]
  [[ "$output" == "hps-state: thawed; generation "* ]]
  g=$(gen)
  host_registry "$MAC" set STATE INSTALLED
  [ "$(gen)" -gt "$g" ]
}
