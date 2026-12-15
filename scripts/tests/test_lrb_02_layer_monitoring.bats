#!/usr/bin/env bats
#
# The monitoring of a disk host (docs/BOOTSTRAP.md "Monitoring"): layer-monitor and the layer's init. The image's programs are fakes in a
# directory of the test (HPS_NAGIOS_CHECK, HPS_STD_PLUGINS), the root is a fake root, systemctl and the rest are shims. No network, no root.
#   packages present: the plugin directory, the link, checks.conf, the allowlist entry; a second run changes nothing
#   packages absent:  nothing written, one log line, exit 0, no allowlist entry (a host deployed before the image rebuild)
#   the monitor asks a layer host what it asks every node

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/lrb-02.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_ROOT="$TEST_DIR/root"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  export HPS_PERSIST="$TEST_DIR/persist"
  export HPS_CONSOLE="$TEST_DIR/console"
  export HPS_PATH_EXTRA="$TEST_DIR/bin"
  export HPS_TIMESYNC_DIR="$TEST_DIR/timesyncd.d" HPS_TIMESYNC_NO_RESTART=1
  export HPS_NAGIOS_CHECK="$TEST_DIR/pkg/nagios-check/nagios-check.pl"
  export HPS_STD_PLUGINS="$TEST_DIR/pkg/std"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/persist" "$HPS_ROOT/etc/ctrl-exec-agent" "$TEST_DIR/active"
  printf '# agent\nport = 7443\n\n[profile default]\nrun_as = nobody\n' > "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/slots/1/vmlinuz boot=live hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.bundle=kept" > "$HPS_CMDLINE"
  shims
  unpack_layer
}

teardown() { rm -rf "$TEST_DIR"; }

shims() {
  local b="$TEST_DIR/bin"
  cat > "$b/curl" <<'F'
#!/bin/bash
echo "curl $*" >> "$CALLS"
exit 22
F
  cat > "$b/systemctl" <<'F'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
verb=""
for a in "$@"; do
  case "$a" in -*) ;; *) verb="$a"; break ;; esac
done
case "$verb" in
  is-active) u="${@: -1}"; [[ -e "$TEST_DIR/active/$u" ]] ;;
  start | restart) for a in "$@"; do case "$a" in *.service | *.target | *.timer) touch "$TEST_DIR/active/$a" ;; esac; done ;;
  *) exit 0 ;;
esac
F
  for s in networkctl systemd-run chown chgrp; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 0\n' "$s" > "$b/$s"
  done
  chmod +x "$b"/*
}

unpack_layer() {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/bundle.tgz"
  mkdir -p "$HPS_RUN_DIR/b/x"
  tar -xzf "$TEST_DIR/bundle.tgz" -C "$HPS_RUN_DIR/b/x"
  ln -sfn b/x "$HPS_RUN_DIR/bundle"
  BUNDLE="$HPS_RUN_DIR/b/x"
}

# the programs of the rebuilt image: the ctrl-exec plugin (it records what it was asked), check_mem beside it, and the standard checks
packages_in() {
  mkdir -p "$TEST_DIR/pkg/nagios-check/plugins" "$TEST_DIR/pkg/std"
  printf '#!/bin/sh\necho "nagios-check-pl $*" >> "$CALLS"\n' > "$HPS_NAGIOS_CHECK"
  chmod +x "$HPS_NAGIOS_CHECK"
  printf '#!/bin/bash\necho mem\n' > "$TEST_DIR/pkg/nagios-check/plugins/check_mem"
  for p in check_disk check_load check_procs; do printf '#!/bin/bash\necho %s\n' "$p" > "$TEST_DIR/pkg/std/$p"; done
  chmod +x "$TEST_DIR/pkg/nagios-check/plugins/check_mem" "$TEST_DIR/pkg/std"/*
}

packages_out() { rm -rf "$TEST_DIR/pkg"; }

# a listing of the files layer-monitor writes: path, inode, mtime (a second run must not change any of it)
snapshot() {
  find "$HPS_RUN_DIR/nagios-plugins" "$HPS_ROOT/etc/nagios-checks" -type f -printf '%p %i %T@\n' | sort
  readlink "$HPS_RUN_DIR/nagios-check"
}

SC() { echo "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf"; }

# ---- the packages are in the image ----------------------------------------------------------------------------------------

@test "the packages present: the plugin directory, the link, checks.conf and the marker are written" {
  packages_in
  run bash "$BUNDLE/actions/layer-monitor"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
  d="$HPS_RUN_DIR/nagios-plugins"
  for p in check_disk check_load check_procs check_mem check_cpu check_net check_diskio check_fs check_swap_use check_sensors check_vms check_guest_nics; do
    [ -x "$d/$p" ] && [ ! -L "$d/$p" ]
  done
  [ ! -e "$d/check_zpool" ]
  [ "$(readlink "$HPS_RUN_DIR/nagios-check")" = "$HPS_NAGIOS_CHECK" ]
  [ -e "$HPS_RUN_DIR/monitor-enabled" ]
  c="$HPS_ROOT/etc/nagios-checks/checks.conf"
  grep -qx "plugin_dir = $d" "$c"
  grep -qx 'disk_root = check_disk -w 20% -c 10% -p /' "$c"
  grep -qx 'mem = check_mem -w 10 -c 5' "$c"
  grep -qx 'disk_other = check_fs -a -w 80 -c 90' "$c"
  grep -qx 'vms = check_vms' "$c"
  grep -qx 'guest_nics = check_guest_nics' "$c"
  grep -qx 'sensors = check_sensors' "$c"
  ! grep -q 'zpool' "$c"
  # the PATH line of the usage checks is filled in, and the marker word is gone
  ! grep -q '@HPS_PATH@' "$d/check_vms"
  grep -q '^export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:"\$PATH"$' "$d/check_vms"
}

@test "the checks of a layer host are the checks a base node's role step names" {
  packages_in
  bash "$BUNDLE/actions/layer-monitor" 2> /dev/null
  # role_monitor's printf lines for a BASE node (no SCH): the same names with the same arguments
  for k in disk_root load mem swap procs cpu net diskio sensors disk_other vms guest_nics; do
    grep -q "^$k = " "$HPS_ROOT/etc/nagios-checks/checks.conf"
  done
  [ "$(grep -c ' = ' "$HPS_ROOT/etc/nagios-checks/checks.conf")" -eq 15 ]
}

@test "a second run (a refresh) writes nothing: the same inodes and times, the same one line" {
  packages_in
  bash "$BUNDLE/actions/layer-monitor" 2> /dev/null
  before="$(snapshot)"
  sleep 1.1
  run bash "$BUNDLE/actions/layer-monitor"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
  [ "$before" = "$(snapshot)" ]
  [ ! -e "$HPS_RUN_DIR/nagios-plugins/check_vms.new" ]
}

@test "a changed check in a new bundle is written at the next run, and only that file" {
  packages_in
  bash "$BUNDLE/actions/layer-monitor" 2> /dev/null
  printf '%s\n' '# changed' >> "$BUNDLE/plugins/check_cpu"
  run bash "$BUNDLE/actions/layer-monitor"
  [ "$status" -eq 0 ]
  grep -q '^# changed$' "$HPS_RUN_DIR/nagios-plugins/check_cpu"
}

@test "init: the allowlist entry nagios-check profile=node is in scripts.conf, the action is the bundle's, the second run leaves it as it was" {
  packages_in
  run bash "$BUNDLE/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "nagios-check = $HPS_RUN_DIR/bundle/actions/nagios-check profile=node" "$(SC)"
  [ "$(grep -c '^nagios-check ' "$(SC)")" -eq 1 ]
  [ "$(grep -c '^[a-z]' "$(SC)")" -eq "$(( $(grep -c '^[a-z]' "$ROOT/bootstrap/allowlist") + 1 ))" ]
  cp "$(SC)" "$TEST_DIR/sc.1"
  snap="$(snapshot)"
  : > "$CALLS"
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$(SC)" "$TEST_DIR/sc.1"
  [[ "$output" == *"as they were"* ]]
  [ "$snap" = "$(snapshot)" ]
  ! grep -q 'systemctl reload ctrl-exec-agent' "$CALLS"
}

@test "the action asks the plugin the check names it is given and nothing else" {
  packages_in
  bash "$BUNDLE/actions/layer-monitor" 2> /dev/null
  : > "$CALLS"
  run bash "$BUNDLE/actions/nagios-check" --all
  [ "$status" -eq 0 ]
  grep -qx 'nagios-check-pl --all' "$CALLS"
}

# ---- the packages are not in the image ------------------------------------------------------------------------------------

@test "the packages absent: nothing is written, one line, exit 0" {
  run bash "$BUNDLE/actions/layer-monitor"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
  [[ "$output" == *"NOT_MONITORED"* && "$output" == *"$HPS_NAGIOS_CHECK"* ]]
  [ ! -e "$HPS_RUN_DIR/nagios-plugins" ]
  [ ! -e "$HPS_RUN_DIR/nagios-check" ]
  [ ! -e "$HPS_RUN_DIR/monitor-enabled" ]
  [ ! -e "$HPS_ROOT/etc/nagios-checks" ]
}

@test "the plugin present and one standard check missing is absent: nothing is written" {
  packages_in
  rm "$HPS_STD_PLUGINS/check_procs"
  run bash "$BUNDLE/actions/layer-monitor"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
  [[ "$output" == *"check_procs"* ]]
  [ ! -e "$HPS_RUN_DIR/nagios-plugins" ] && [ ! -e "$HPS_ROOT/etc/nagios-checks" ] && [ ! -e "$HPS_RUN_DIR/monitor-enabled" ]
}

@test "init on an image without the packages: no allowlist entry, the layer's own entries as before, exit 0" {
  run bash "$BUNDLE/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'nagios-check' "$(SC)"
  [ "$(grep -c '^[a-z]' "$(SC)")" -eq "$(grep -c '^[a-z]' "$ROOT/bootstrap/allowlist")" ]
  [ "$(printf '%s\n' "$output" | grep -c '^\[layer-monitor\]')" -eq 1 ]
  [ ! -e "$HPS_ROOT/etc/nagios-checks" ]
}

@test "a refresh turns the monitoring on when the image has the packages, and off again when it has not" {
  run bash "$BUNDLE/init" boot
  [ "$status" -eq 0 ]
  ! grep -q '^nagios-check ' "$(SC)"
  packages_in
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "nagios-check = $HPS_RUN_DIR/bundle/actions/nagios-check profile=node" "$(SC)"
  packages_out
  run bash "$BUNDLE/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^nagios-check ' "$(SC)"
}

# ---- the monitor ----------------------------------------------------------------------------------------------------------

@test "the monitor asks every host the same: nagios-check --all, no profile of checks; the layer's entry is the node's own" {
  grep -q "'nagios-check', '--all'" "$ROOT/bin/hps-monitor"
  [ "$(grep -c '^nagios-check ' "$ROOT/node-manager/bundle/allowlist")" -eq 1 ]
  [ "$(grep '^nagios-check ' "$ROOT/node-manager/bundle/allowlist")" = "$(grep '^nagios-check ' "$ROOT/bootstrap/monitor-allowlist")" ]
  ! grep -q '^nagios-check' "$ROOT/bootstrap/allowlist"
}
