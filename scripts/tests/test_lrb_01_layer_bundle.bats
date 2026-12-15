#!/usr/bin/env bats
#
# The bootstrap layer as a bundle (docs/BOOTSTRAP.md "The layer's bundle"): the variant the boot server serves, the RAM-boot hook,
# the layer's init under a fake root, the disk start from the kept copy (no network), and a refresh that keeps or leaves alone the
# kept copy. No network, no root, no systemd: curl, systemctl and the rest are shims that log to $CALLS.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/lrb-01.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_ROOT="$TEST_DIR/root"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  export HPS_PERSIST="$TEST_DIR/persist"
  export HPS_KEEP_DIR="$TEST_DIR/persist/hps"
  export HPS_BOOTSTRAP_CONF="$TEST_DIR/persist/bootstrap.conf"
  export HPS_CONSOLE="$TEST_DIR/console"
  export HPS_PATH_EXTRA="$TEST_DIR/bin"
  export HPS_FETCH_RETRY=0
  # the image's monitoring programs are not on the machine that runs the test (test_lrb_02 covers them)
  export HPS_NAGIOS_CHECK="$TEST_DIR/none/nagios-check.pl" HPS_STD_PLUGINS="$TEST_DIR/none/plugins"
  export HPS_TIMESYNC_DIR="$TEST_DIR/timesyncd.d" HPS_TIMESYNC_NO_RESTART=1
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/serve" "$TEST_DIR/persist" "$HPS_ROOT/etc/ctrl-exec-agent" "$TEST_DIR/active"
  printf '# agent\nport = 7443\n\n[profile default]\nrun_as = nobody\n' > "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  echo "BOOT_IMAGE=/vmlinuz boot=live ip=dhcp hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.domain=lab.test" > "$HPS_CMDLINE"
  shims
}

teardown() { rm -rf "$TEST_DIR"; }

shims() {
  local b="$TEST_DIR/bin"
  cat > "$b/curl" <<'F'
#!/bin/bash
echo "curl $*" >> "$CALLS"
out=""; url=""; prev=""
for a in "$@"; do
  [[ "$prev" == -o ]] && out="$a"
  prev="$a"
  case "$a" in http://*) url="$a" ;; esac
done
emit() { if [[ -n "$out" ]]; then cp "$1" "$out"; else cat "$1"; fi; }
case "$url" in
  *cmd=node_bundle) [[ -f "$TEST_DIR/serve/bundle.tgz" && -z "${FAIL_BUNDLE:-}" ]] || exit 22; emit "$TEST_DIR/serve/bundle.tgz" ;;
  *cmd=log_message*) exit 0 ;;
  *cmd=host_init_progress*) printf 200; exit 0 ;;
  *cmd=host_init_result*) printf 200; exit 0 ;;
  *) exit 22 ;;
esac
F
  cat > "$b/systemctl" <<'F'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
verb=""
for a in "$@"; do
  case "$a" in -*) ;; *) verb="$a"; break ;; esac
done
case "$verb" in
  is-active) u="${@: -1}"; if [[ -f "$TEST_DIR/state/$u" ]]; then cat "$TEST_DIR/state/$u"; [[ "$(cat "$TEST_DIR/state/$u")" == active ]]; else [[ -e "$TEST_DIR/active/$u" ]]; fi ;;
  start | restart) for a in "$@"; do case "$a" in *.service | *.target | *.timer) touch "$TEST_DIR/active/$a" ;; esac; done ;;
  *) exit 0 ;;
esac
F
  for s in networkctl systemd-run chown chgrp; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 0\n' "$s" > "$b/$s"
  done
  chmod +x "$b"/*
}

# the layer bundle the boot server builds from this tree
build_bundle() {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/serve/bundle.tgz"
}

# a small bundle with a recording init, for the tests of bootstrap.sh itself. $1: a name, $2: the exit of its init
mini_bundle() {
  local d="$TEST_DIR/mini-$1"
  mkdir -p "$d"
  printf '#!/bin/sh\necho "init:%s $*" >> "$CALLS"\nexit %s\n' "$1" "${2:-0}" > "$d/init"
  chmod +x "$d/init"
  printf 'rollback\n' > "$d/rollback-on-failure"
  cp "$ROOT/node-manager/bundle/bootstrap.sh" "$d/bootstrap.sh"
  tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$d" -czf "$TEST_DIR/serve/$1.tgz" .
  sha256sum "$TEST_DIR/serve/$1.tgz" | cut -c1-16
}

BS() { sh "$ROOT/node-manager/bundle/bootstrap.sh" "$@"; }

# ---- what the boot server serves ------------------------------------------------------------------------------------------

@test "the variant: a BSL host or a Debian os_id is served the layer bundle, every other host the node bundle" {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  [ "$(node_bundle_variant BSL,BASE x86_64:debian:13)" = layer ]
  [ "$(node_bundle_variant BSL '')" = layer ]
  [ "$(node_bundle_variant CNH x86_64:debian:13)" = layer ]
  [ "$(node_bundle_variant CNH x86_64:nixos:26.05)" = node ]
  [ "$(node_bundle_variant '' '')" = node ]
}

@test "the layer bundle is not the node bundle, and the node bundle is as it was" {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  hps_log() { :; }
  node_bundle_tar "$ROOT" > "$TEST_DIR/n1"
  node_bundle_tar "$ROOT" node > "$TEST_DIR/n2"
  cmp "$TEST_DIR/n1" "$TEST_DIR/n2"
  node_bundle_tar "$ROOT" layer > "$TEST_DIR/l1"
  ! cmp -s "$TEST_DIR/n1" "$TEST_DIR/l1"
  tar -tzf "$TEST_DIR/l1" | grep -q 'actions/bundle-refresh'
  tar -tzf "$TEST_DIR/n1" | grep -q 'actions/bundle-refresh'
  ! tar -tzf "$TEST_DIR/n1" | grep -q 'units/hps-ips.service'
}

@test "the boot server's CGI picks the variant from the host's record and logs it" {
  grep -q 'node_bundle_variant' "$ROOT/http/cgi-bin/boot_manager.sh"
  grep -q 'node_bundle_tar "" "\$bundle_variant"' "$ROOT/http/cgi-bin/boot_manager.sh"
  grep -q 'node bundle served' "$ROOT/http/cgi-bin/boot_manager.sh"
}

# ---- the RAM-boot hook ----------------------------------------------------------------------------------------------------

@test "the Debian hook: one pipe, Debian's paths, none of the characters iPXE or the kernel line mangle, this boot server only" {
  source "$ROOT/lib/functions.d/debian-boot-functions.sh"
  run debian_boot_hook 10.0.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == 'systemd.run="/bin/sh -c '\''/usr/bin/curl '* ]]
  [[ "$output" == *"http://10.0.0.1/cgi-bin/boot_manager.sh?cmd=node_bootstrap | /bin/sh'\""* ]]
  [[ "$output" == *" systemd.run_success_action=none"* && "$output" == *" systemd.run_failure_action=none"* ]]
  [[ "$output" == *" systemd.wants=kernel-command-line.service" ]]
  [[ "$output" != *"&"* && "$output" != *"||"* && "$output" != *";"* ]]
  [[ "$output" != *'$'* && "$output" != *'\'* && "$output" != *'`'* && "$output" != *'#'* ]]
  [ "$(printf '%s' "$output" | tr -cd '"' | wc -c)" -eq 2 ]
  [ "$(printf '%s' "$output" | tr -cd '|' | wc -c)" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -o 'http://[^/ ]*' | sort -u)" = "http://10.0.0.1" ]
  [[ "$output" != *"key"* && "$output" != *"token"* && "$output" != *"secret"* && "$output" != *"password"* ]]
}

@test "ipxe_boot_debian puts the hook on the kernel line, after hps.domain" {
  grep -q 'debian_boot_hook "\$ips"' "$ROOT/lib/functions.d/debian-boot-functions.sh"
}

# ---- init under a fake root -----------------------------------------------------------------------------------------------

unpack_layer() {
  build_bundle
  mkdir -p "$HPS_RUN_DIR/b/x"
  tar -xzf "$TEST_DIR/serve/bundle.tgz" -C "$HPS_RUN_DIR/b/x"
  ln -sfn b/x "$HPS_RUN_DIR/bundle"
}

# a host that holds a deployment and started from its own disks: bootstrap.conf on hps-persist, hps.bundle=kept on the line
disk_host() {
  printf 'IPS_ADDRESS=10.9.9.9\n%s' "${1:-}" > "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/slots/1/vmlinuz boot=live hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.bundle=kept" > "$HPS_CMDLINE"
}

@test "a deployed host that is RAM-booted starts none of the layer's services: no state volume, no network unit, no boot server" {
  unpack_layer
  printf 'IPS_ADDRESS=10.9.9.9\nIPS_IMAGE=hps-ips:1\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"holds a deployment and is RAM-booted"* ]]
  ! grep -q 'hps-state.target' "$CALLS"
  ! grep -q 'hps-ips.service' "$CALLS"
  ! grep -q 'start hps-network.service' "$CALLS"
  ! grep -q 'hps-layer-init.service' "$CALLS"
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
}

@test "the boot server's unit is started only where bootstrap.conf names a boot server image" {
  unpack_layer
  disk_host
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-reserve-refresh.timer libvirtd.service' "$CALLS"
  ! grep -q 'start.*hps-ips.service' "$CALLS"
  [[ "$output" == *"names no boot server image (IPS_IMAGE): hps-ips.service is not started"* ]]
  : > "$CALLS"
  disk_host 'IPS_IMAGE=hps-ips:1
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-ips.service hps-reserve-refresh.timer libvirtd.service' "$CALLS"
  # IPS_FLOAT=on: the float daemon owns the start of the unit, so init leaves it out of the list and starts the float daemon
  : > "$CALLS"
  disk_host 'IPS_IMAGE=hps-ips:1
IPS_FLOAT=on
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-reserve-refresh.timer libvirtd.service' "$CALLS"
  ! grep -q 'start.*hps-ips.service' "$CALLS"
  grep -qx 'systemctl start --no-block hps-ips-float.service' "$CALLS"
  [[ "$output" == *"IPS_FLOAT=on: hps-ips.service is started by the float daemon"* ]]
  # IPS_FLOAT=off is the default
  : > "$CALLS"
  disk_host 'IPS_IMAGE=hps-ips:1
IPS_FLOAT=off
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-ips.service hps-reserve-refresh.timer libvirtd.service' "$CALLS"
}

@test "a refresh of a host whose image keys were removed stops a looping hps-ips.service and resets it; a failed one is reset; a running one is left" {
  unpack_layer
  mkdir -p "$TEST_DIR/state"
  disk_host
  # the unit retries every 15 s (prepare refuses without IPS_IMAGE): is-active says "activating"
  printf 'activating\n' > "$TEST_DIR/state/hps-ips.service"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl stop hps-ips.service' "$CALLS"
  grep -qx 'systemctl reset-failed hps-ips.service' "$CALLS"
  ! grep -q 'start.*hps-ips.service' "$CALLS"
  [[ "$output" == *"hps-ips.service is retrying with no boot server image named: stopped"* ]]
  printf 'failed\n' > "$TEST_DIR/state/hps-ips.service"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'systemctl stop hps-ips.service' "$CALLS"
  grep -qx 'systemctl reset-failed hps-ips.service' "$CALLS"
  printf 'active\n' > "$TEST_DIR/state/hps-ips.service"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'systemctl stop hps-ips.service' "$CALLS"
  ! grep -q 'reset-failed hps-ips.service' "$CALLS"
  [[ "$output" == *"runs although bootstrap.conf names no boot server image: left running"* ]]
  # the same host with its image keys back: started, not stopped
  printf 'activating\n' > "$TEST_DIR/state/hps-ips.service"
  disk_host 'IPS_IMAGE=hps-ips:1
'
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'systemctl stop hps-ips.service' "$CALLS"
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-ips.service hps-reserve-refresh.timer libvirtd.service' "$CALLS"
}

@test "init writes the units and scripts.conf under the fake root, and links the actions where the scripts look" {
  unpack_layer
  disk_host
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  for u in hps-ips.service hps-network.service hps-bridges.service hps-state.target hps-layer-init.service hps-agent-pair.service; do
    [ -f "$HPS_ROOT/run/systemd/system/$u" ]
  done
  sc="$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf"
  grep -qx "bundle-refresh = $HPS_RUN_DIR/bundle/actions/bundle-refresh profile=node" "$sc"
  grep -qx "bootstrap-deploy = $HPS_RUN_DIR/bundle/actions/bootstrap-deploy profile=bootstrap" "$sc"
  [ "$(grep -c '^[a-z]' "$sc")" -eq "$(grep -c '^[a-z]' "$ROOT/bootstrap/allowlist")" ]
  [ "$(readlink "$HPS_ROOT/usr/local/sbin/state-key")" = "$HPS_RUN_DIR/bundle/actions/state-key" ]
  [ "$(readlink "$HPS_ROOT/usr/local/lib/perl")" = "$HPS_RUN_DIR/bundle/lib/perl" ]
  grep -q '^script_path = ' "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  grep -q '^\[profile bootstrap\]' "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  grep -q '^\[profile node\]' "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  grep -q '\[profile default\]' "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  cmp "$ROOT/bootstrap/defaults" "$HPS_ROOT/etc/default/hps-bootstrap"
  grep -q '^systemctl start --no-block hps-state.target hps-bridges.service' "$CALLS"
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
}

@test "init is idempotent: a second run writes nothing that is unchanged, and restarts nothing" {
  unpack_layer
  disk_host
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  find "$HPS_ROOT" -type f -printf '%p %T@\n' | sort > "$TEST_DIR/before"
  find "$HPS_ROOT" -type l -printf '%p %l\n' | sort > "$TEST_DIR/links-before"
  : > "$CALLS"
  sleep 1
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  find "$HPS_ROOT" -type f -printf '%p %T@\n' | sort > "$TEST_DIR/after"
  find "$HPS_ROOT" -type l -printf '%p %l\n' | sort > "$TEST_DIR/links-after"
  cmp "$TEST_DIR/before" "$TEST_DIR/after"
  cmp "$TEST_DIR/links-before" "$TEST_DIR/links-after"
  ! grep -q '^systemctl restart' "$CALLS"
  ! grep -q '^systemctl daemon-reload' "$CALLS"
  ! grep -q '^networkctl' "$CALLS"
  ! grep -q '^systemctl reload' "$CALLS"
  [[ "$output" == *"the network files are as they were"* ]]
  [[ "$output" == *"hps-layer-init: unchanged and running"* ]]
}

@test "a refresh with a changed unit installs it and tells systemd once; a running service is not restarted for it" {
  unpack_layer
  disk_host
  bash "$HPS_RUN_DIR/bundle/init" boot > /dev/null
  : > "$CALLS"
  printf '# changed\n' >> "$HPS_RUN_DIR/b/x/units/hps-bridges.service"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  grep -q '# changed' "$HPS_ROOT/run/systemd/system/hps-bridges.service"
  [ "$(grep -c '^systemctl daemon-reload' "$CALLS")" -eq 1 ]
  ! grep -q '^systemctl restart' "$CALLS"
}

@test "a host with no bootstrap.conf (the RAM boot for deployment) starts only the pairing, not the layer's services" {
  unpack_layer
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
  ! grep -q 'hps-ips.service' "$CALLS"
  ! grep -q 'hps-network.service' "$CALLS"
}

@test "init starts the agent's executor before the pairing, and leaves a running one alone" {
  unpack_layer
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start ctrl-exec-executor.service' "$CALLS"
  [ "$(grep -n '^systemctl start ctrl-exec-executor.service' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^systemctl start --no-block hps-agent-pair.service' "$CALLS" | cut -d: -f1)" ]
  # and the login manager, which acts on the power button
  grep -qx 'systemctl start systemd-logind.service' "$CALLS"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'start ctrl-exec-executor.service' "$CALLS"
  ! grep -q 'start systemd-logind.service' "$CALLS"
}

@test "a login manager that cannot be started is a warning: the pairing is still started and init does not fail" {
  unpack_layer
  cat > "$TEST_DIR/bin/systemctl.real" < "$TEST_DIR/bin/systemctl"
  cat > "$TEST_DIR/bin/systemctl" <<'F'
#!/bin/bash
case "$*" in "start systemd-logind.service") echo "systemctl $*" >> "$CALLS"; exit 5 ;; esac
exec bash "$TEST_DIR/bin/systemctl.real" "$@"
F
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"warning: systemd-logind could not be started"* ]]
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
}

# networkctl needs the system bus, which may not be up when the hook runs at a boot
flaky_networkctl() {
  cat > "$TEST_DIR/bin/networkctl" <<'F'
#!/bin/bash
echo "networkctl $*" >> "$CALLS"
n=$(cat "$TEST_DIR/nctl.count" 2> /dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$TEST_DIR/nctl.count"
if [ "$n" -le "${NCTL_FAILS:-0}" ]; then echo "Failed to connect to system bus: No such file or directory" >&2; exit 1; fi
exit 0
F
  chmod +x "$TEST_DIR/bin/networkctl"
}

@test "the network step asks for the system bus and tries the reload again while the bus is not there" {
  unpack_layer
  flaky_networkctl
  NCTL_FAILS=2 HPS_NET_RELOAD_PAUSE=0 run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start dbus.service' "$CALLS"
  [ "$(grep -c '^networkctl reload' "$CALLS")" -eq 3 ]
  [[ "$output" != *"step failed"* ]]
}

@test "a reload that never works (networkd is not on the bus) is tried a bounded number of times, then networkd is restarted" {
  unpack_layer
  flaky_networkctl
  NCTL_FAILS=99 HPS_NET_RELOAD_PAUSE=0 run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^networkctl reload' "$CALLS")" -eq 3 ]
  grep -qx 'systemctl restart systemd-networkd.service' "$CALLS"
  [[ "$output" == *"networkctl reload failed 3 times"* && "$output" != *"step failed"* ]]
}

@test "when the restart of networkd fails too, the network step fails and says so" {
  unpack_layer
  flaky_networkctl
  cat > "$TEST_DIR/bin/systemctl.real" < "$TEST_DIR/bin/systemctl"
  cat > "$TEST_DIR/bin/systemctl" <<'F'
#!/bin/bash
case "$*" in "restart systemd-networkd.service") echo "systemctl $*" >> "$CALLS"; exit 1 ;; esac
exec bash "$TEST_DIR/bin/systemctl.real" "$@"
F
  NCTL_FAILS=99 HPS_NET_RELOAD_PAUSE=0 run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -ne 0 ]
  [[ "$output" == *"step failed"*"network"* ]]
}

@test "init in local mode (the disk start) contacts nobody: no curl, no report" {
  unpack_layer
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.mac=aa:bb:cc:dd:ee:ff" > "$HPS_CMDLINE"
  run bash "$HPS_RUN_DIR/bundle/init" local
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^curl' "$CALLS"
}

@test "init at the end of a disk start asks for the trial to be confirmed; a refresh and a RAM boot do not; a failed step does not" {
  unpack_layer
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$HPS_PERSIST/bootstrap.conf"
  printf '#!/bin/bash\necho "slot-write $*" >> "$CALLS"\necho "SLOT mode=confirm slot=2 version=- partitions=1 confirmed=1"\n' > "$TEST_DIR/bin/slot-write-spy"
  chmod +x "$TEST_DIR/bin/slot-write-spy"
  export HPS_UPDATE_SLOT_WRITE="$TEST_DIR/bin/slot-write-spy" HPS_UPDATE_BOOT_PARTS=/dev/null HPS_UPDATE_CMDLINE="$HPS_CMDLINE"
  echo "BOOT_IMAGE=/slots/2/vmlinuz boot=live live-media-path=/slots/2 hps.bundle=kept" > "$HPS_CMDLINE"
  run bash "$HPS_RUN_DIR/bundle/init" local
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^slot-write --confirm 2 --boot-partition /dev/null' "$CALLS"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  ! grep -q '^slot-write' "$CALLS"
  # a RAM boot from the boot server: no hps.bundle=kept, so the layer does not run its services and nothing is confirmed
  echo "BOOT_IMAGE=/vmlinuz boot=live live-media-path=/slots/2 hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff" > "$HPS_CMDLINE"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  ! grep -q '^slot-write' "$CALLS"
  # a step that failed: init ends before the confirmation
  echo "BOOT_IMAGE=/slots/2/vmlinuz boot=live live-media-path=/slots/2 hps.bundle=kept" > "$HPS_CMDLINE"
  rm -f "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  run bash "$HPS_RUN_DIR/bundle/init" local
  [ "$status" -ne 0 ]
  [[ "$output" == *"step failed"*"agent"* ]]
  ! grep -q '^slot-write' "$CALLS"
}

# ---- the disk start: bootstrap.sh from the kept copy ----------------------------------------------------------------------

keep_two() {
  # two kept bundles: A previous, B current, as two refreshes leave them
  A=$(mini_bundle a 0)
  B=$(mini_bundle b 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$HPS_KEEP_DIR/bundle-$A.tar.gz"
  cp "$TEST_DIR/serve/b.tgz" "$HPS_KEEP_DIR/bundle-$B.tar.gz"
  printf '%s\n' "$B" > "$HPS_KEEP_DIR/current"
  printf '%s\n' "$A" > "$HPS_KEEP_DIR/previous"
}

@test "disk start: a kept bundle and no network unpacks, links and runs init, and attempts no fetch" {
  keep_two
  echo "BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.9.9.9" > "$HPS_CMDLINE"
  run BS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^init:b local' "$CALLS"
  ! grep -q '^curl' "$CALLS"
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$B" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$B" ]
}

# Debian mounts /run noexec: a file made under /run/hps cannot be executable there, and the first layer boot refused its
# bundle with "the bundle has no init". The probe file stays non-executable here because chmod is a shim that leaves it alone.
noexec_run() {
  cat > "$TEST_DIR/bin/chmod" <<'F'
#!/bin/bash
case "$*" in *.exec-probe.*) exit 0 ;; esac
exec /bin/chmod "$@"
F
  printf '#!/bin/bash\necho "mount $*" >> "$CALLS"\nexit ${FAIL_MOUNT:-0}\n' > "$TEST_DIR/bin/mount"
  /bin/chmod +x "$TEST_DIR/bin/chmod" "$TEST_DIR/bin/mount"
}

@test "a run directory that cannot hold programs (Debian's noexec /run) gets a tmpfs of its own before the bundle is unpacked" {
  noexec_run
  keep_two
  echo "BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept" > "$HPS_CMDLINE"
  run BS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "mount -t tmpfs -o mode=0755,nosuid,nodev,exec hps-run $HPS_RUN_DIR" "$CALLS"
  [[ "$output" == *"mounted noexec"* ]]
  # the mount comes before the init of the bundle
  [ "$(grep -n '^mount ' "$CALLS" | head -n 1 | cut -d: -f1)" -lt "$(grep -n '^init:b' "$CALLS" | head -n 1 | cut -d: -f1)" ]
  [ ! -e "$HPS_RUN_DIR"/.exec-probe.* ]
}

@test "a run directory that holds programs is left as it is: no mount, on a fetch as on a disk start" {
  printf '#!/bin/bash\necho "mount $*" >> "$CALLS"\n' > "$TEST_DIR/bin/mount"
  chmod +x "$TEST_DIR/bin/mount"
  mini_bundle a 0 > /dev/null
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^mount' "$CALLS"
  grep -q '^init:a' "$CALLS"
}

@test "when the tmpfs cannot be mounted the start fails and says that programs cannot run from the directory" {
  noexec_run
  keep_two
  echo "BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept" > "$HPS_CMDLINE"
  FAIL_MOUNT=32 run BS
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot mount a tmpfs on $HPS_RUN_DIR"* ]]
  ! grep -q '^init:' "$CALLS"
}

@test "disk start: a damaged current copy starts the previous one and says so" {
  keep_two
  printf 'damage' >> "$HPS_KEEP_DIR/bundle-$B.tar.gz"
  echo "BOOT_IMAGE=/vmlinuz hps.bundle=kept" > "$HPS_CMDLINE"
  run BS
  [ "$status" -eq 0 ]
  grep -q '^init:a local' "$CALLS"
  [[ "$output" == *"does not match its id"* && "$output" == *"starting from the previous one"* ]]
}

@test "disk start: nothing kept fails with a clear line on the console, and starts nothing" {
  echo "BOOT_IMAGE=/vmlinuz hps.bundle=kept" > "$HPS_CMDLINE"
  run BS
  [ "$status" -ne 0 ]
  grep -q 'no kept bundle' "$HPS_CONSOLE"
  grep -q 'RAM-boot it from its boot server and deploy it again' "$HPS_CONSOLE"
  ! grep -q '^init:' "$CALLS"
  ! grep -q '^curl' "$CALLS"
  mkdir -p "$HPS_KEEP_DIR"
  : > "$HPS_CONSOLE"
  run BS
  [ "$status" -ne 0 ]
  grep -q 'no usable kept bundle' "$HPS_CONSOLE"
}

# ---- refresh and the kept copy --------------------------------------------------------------------------------------------

@test "keep: the live bundle's archive, its bootstrap.sh and its id go to the kept directory; current becomes previous" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
  cmp "$HPS_RUN_DIR/bundle.tar.gz" "$HPS_KEEP_DIR/bundle-$A.tar.gz"
  [ -x "$HPS_KEEP_DIR/bootstrap.sh" ]
  [ ! -e "$HPS_KEEP_DIR/previous" ]
  B=$(mini_bundle b 0)
  cp "$TEST_DIR/serve/b.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$B" ]
  [ "$(cat "$HPS_KEEP_DIR/previous")" = "$A" ]
  [ -f "$HPS_KEEP_DIR/bundle-$A.tar.gz" ] && [ -f "$HPS_KEEP_DIR/bundle-$B.tar.gz" ]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$B" ]
  C=$(mini_bundle c 0)
  cp "$TEST_DIR/serve/c.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_KEEP_DIR/previous")" = "$B" ]
  [ ! -e "$HPS_KEEP_DIR/bundle-$A.tar.gz" ]
}

@test "refresh: a failed fetch changes nothing, the link, the kept copy and the running bundle, and says why" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  BS > /dev/null
  : > "$CALLS"
  FAIL_BUNDLE=1 run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot fetch the bundle"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
  ! grep -q '^init:' "$CALLS"
}

@test "refresh: an archive that does not unpack, or has no init, changes nothing" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  BS > /dev/null
  : > "$CALLS"
  printf 'not an archive' > "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not unpack"* ]]
  mkdir -p "$TEST_DIR/noinit"
  echo x > "$TEST_DIR/noinit/file"
  tar -czf "$TEST_DIR/serve/bundle.tgz" -C "$TEST_DIR/noinit" .
  run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"no init"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
  [ ! -e "$HPS_KEEP_DIR/previous" ]
  ! grep -q '^init:' "$CALLS"
}

@test "refresh: an init that fails puts the old bundle back and leaves the kept copy as it was" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  BS > /dev/null
  F=$(mini_bundle f 1)
  cp "$TEST_DIR/serve/f.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -eq 1 ]
  [[ "$output" == *"init of bundle $F failed"* && "$output" == *"is b/$A again"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
  [ ! -e "$HPS_KEEP_DIR/bundle-$F.tar.gz" ]
}

# a bundle of the node kind: an init and a role, and no rollback-on-failure
node_mini() {
  local d="$TEST_DIR/mini-$1"
  mkdir -p "$d"
  printf '#!/bin/sh\necho "init:%s $*" >> "$CALLS"\nexit 0\n' "$1" > "$d/init"
  chmod +x "$d/init"
  printf 'role\n' > "$d/role"
  tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$d" -czf "$TEST_DIR/serve/$1.tgz" .
  sha256sum "$TEST_DIR/serve/$1.tgz" | cut -c1-16
}

@test "refresh: a bundle that is not a layer bundle is refused on a layer host, and the old bundle stays live and kept" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  BS > /dev/null
  : > "$CALLS"
  N=$(node_mini n)
  cp "$TEST_DIR/serve/n.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"gave a node bundle"*"id $N"*"not a layer bundle"*"refused"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
  [ ! -e "$HPS_RUN_DIR/b/$N" ]
  [ -f "$HPS_RUN_DIR/bundle/rollback-on-failure" ]
  ! grep -q '^init:' "$CALLS"
  # the same on a disk boot that has no kept directory yet, told by the kernel line
  rm -rf "$HPS_KEEP_DIR" "$HPS_RUN_DIR/bundle.tar.gz"
  echo "BOOT_IMAGE=/vmlinuz hps.bundle=kept hps.ips=10.9.9.9" > "$HPS_CMDLINE"
  run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a layer bundle"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
}

@test "refresh: a node that is not a layer host (no kept directory, no layer bundle running) still takes a node bundle" {
  N=$(node_mini n)
  cp "$TEST_DIR/serve/n.tgz" "$TEST_DIR/serve/bundle.tgz"
  run BS refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^init:n refresh' "$CALLS"
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$N" ]
}

@test "refresh: a kept copy that cannot be written after a good init puts the old bundle back" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  BS > /dev/null
  B=$(mini_bundle b 0)
  cp "$TEST_DIR/serve/b.tgz" "$TEST_DIR/serve/bundle.tgz"
  printf '#!/bin/bash\ncase "$*" in *bundle-*.tar.gz.new*) exit 1 ;; esac\nexec /bin/cp "$@"\n' > "$TEST_DIR/bin/cp"
  chmod +x "$TEST_DIR/bin/cp"
  run BS refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"kept copy of bundle $B could not be written"*"is b/$A again"* ]]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "b/$A" ]
  [ "$(cat "$HPS_KEEP_DIR/current")" = "$A" ]
}

@test "the variant: a request from an address of the boot server's own machine is served the layer bundle, a remote one is not" {
  source "$ROOT/lib/functions.d/node-bundle-functions.sh"
  printf '#!/bin/bash\nprintf "1: lo    inet 127.0.0.1/8 scope host lo\\n2: br-prov    inet 10.140.1.1/24 scope global br-prov\\n2: br-prov    inet 10.140.1.21/24 scope global br-prov\\n"\n' > "$TEST_DIR/bin/ip"
  chmod +x "$TEST_DIR/bin/ip"
  PATH="$TEST_DIR/bin:$PATH"
  [ "$(node_bundle_variant '' '' 10.140.1.1)" = layer ]
  [ "$(node_bundle_variant '' '' 10.140.1.21)" = layer ]
  [ "$(node_bundle_variant '' '' 127.0.0.1)" = layer ]
  [ "$(node_bundle_variant '' '' 10.140.1.22)" = node ]
  [ "$(node_bundle_variant '' '' 10.140.1.2)" = node ]
  [ "$(node_bundle_variant '' '' '')" = node ]
  [ "$(node_bundle_variant CNH x86_64:nixos:26.05 10.140.1.22)" = node ]
  grep -q '"${REMOTE_ADDR:-}")"' "$ROOT/http/cgi-bin/boot_manager.sh"
}

@test "refresh on a disk boot fetches from IPS_ADDRESS of bootstrap.conf, never from the dispatcher" {
  A=$(mini_bundle a 0)
  mkdir -p "$HPS_KEEP_DIR"
  cp "$TEST_DIR/serve/a.tgz" "$TEST_DIR/serve/bundle.tgz"
  printf 'IPS_ADDRESS=10.8.8.8\n' > "$HPS_BOOTSTRAP_CONF"
  echo "BOOT_IMAGE=/vmlinuz hps.bundle=kept" > "$HPS_CMDLINE"
  run BS refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^curl .*http://10.8.8.8/cgi-bin/boot_manager.sh?cmd=node_bundle' "$CALLS"
  ! grep -q '10.9.9.9' "$CALLS"
  grep -q 'IPS_ADDRESS\|hps.ips' "$ROOT/node-manager/bundle/actions/bundle-refresh"
}

@test "the layer's bundle-refresh needs no argument and takes none from the dispatcher" {
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh" some-address
  [ "$status" -eq 2 ]
}

# ---- tangd.socket: a key server only where key-server-setup made one --------------------------------------------------------

# the package's unit file in the fake root, and a systemctl that says tangd.socket is enabled and running
tang_package() {
  mkdir -p "$HPS_ROOT/usr/lib/systemd/system" "$TEST_DIR/state"
  : > "$HPS_ROOT/usr/lib/systemd/system/tangd.socket"
  printf 'active\n' > "$TEST_DIR/state/tangd.socket"
}

@test "tang: a host that key-server-setup did not make a key server has tangd.socket stopped and disabled by init" {
  unpack_layer
  disk_host
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl disable --now tangd.socket' "$CALLS"
  [[ "$output" == *"tangd.socket is enabled or running on a host that key-server-setup did not make a key server: stopped and disabled"* ]]
}

@test "tang: a host with the drop-in of key-server-setup is a key server and tangd.socket is not touched" {
  unpack_layer
  disk_host
  tang_package
  mkdir -p "$HPS_ROOT/etc/systemd/system/tangd.socket.d"
  printf '[Socket]\nListenStream=\nListenStream=7500\n' > "$HPS_ROOT/etc/systemd/system/tangd.socket.d/10-hps.conf"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'tangd.socket' "$CALLS"
  [[ "$output" == *"tangd.socket: this host is a key server"* ]]
}

@test "tang: a RAM-booted host and a host with no tang package are handled the same way and the rest of init is as it was" {
  unpack_layer
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl disable --now tangd.socket' "$CALLS"
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
  rm -f "$HPS_ROOT/usr/lib/systemd/system/tangd.socket"
  : > "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'tangd.socket' "$CALLS"
}

@test "tang: a socket that is already disabled and stopped is left alone (a second init changes nothing)" {
  unpack_layer
  disk_host
  tang_package
  cat > "$TEST_DIR/bin/systemctl" <<'F'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
case "$*" in
  *is-enabled*tangd.socket* | *is-active*tangd.socket*) exit 1 ;;
esac
exit 0
F
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'disable' "$CALLS"
}

# key-server-setup in the unpacked bundle replaced by a recorder (the script itself is tested in test_state2_06_key_server.bats)
stub_key_server_setup() {
  printf '#!/bin/bash\necho "key-server-setup $*" >> "$CALLS"\nexit "${KSS_EXIT:-0}"\n' > "$HPS_RUN_DIR/bundle/actions/key-server-setup"
  chmod +x "$HPS_RUN_DIR/bundle/actions/key-server-setup"
}

@test "tang: a record in bootstrap.conf makes init run key-server-setup with the recorded port before the services step, and tangd.socket is not disabled" {
  unpack_layer
  stub_key_server_setup
  disk_host $'KEY_SERVER=yes\nKEY_SERVER_PORT=7500\n'
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "key-server-setup --key-dir $HPS_PERSIST/tang --port 7500" "$CALLS"
  ! grep -q 'disable --now tangd.socket' "$CALLS"
  [[ "$output" == *"bootstrap.conf records this host as a key server (port 7500)"* ]]
  # before the state volume is asked for
  first=$(grep -n 'key-server-setup' "$CALLS" | head -n 1 | cut -d: -f1)
  state=$(grep -n 'hps-state.target' "$CALLS" | head -n 1 | cut -d: -f1)
  [ -n "$first" ] && [ -n "$state" ] && [ "$first" -lt "$state" ]
}

@test "tang: a record with a kept port passes --keep-port; a second init runs the same call again (idempotent by the script)" {
  unpack_layer
  stub_key_server_setup
  disk_host $'KEY_SERVER=yes\nKEY_SERVER_PORT=7500\nKEY_SERVER_KEEP_PORT=80\n'
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "key-server-setup --key-dir $HPS_PERSIST/tang --port 7500 --keep-port 80" "$CALLS"
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^key-server-setup ' "$CALLS")" -eq 2 ]
  ! grep -q 'disable --now tangd.socket' "$CALLS"
}

@test "tang: a record with an unusable port fails the tang step, says so, and the rest of init still runs" {
  unpack_layer
  stub_key_server_setup
  disk_host $'KEY_SERVER=yes\n'
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"KEY_SERVER=yes with no usable KEY_SERVER_PORT"* ]]
  ! grep -q '^key-server-setup ' "$CALLS"
  grep -q '^systemctl start --no-block hps-agent-pair.service' "$CALLS"
}

@test "tang: no record and no drop-in still has tangd.socket stopped and disabled, key-server-setup not run" {
  unpack_layer
  stub_key_server_setup
  disk_host
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl disable --now tangd.socket' "$CALLS"
  ! grep -q '^key-server-setup ' "$CALLS"
}

@test "tang: the drop-in with no record is left alone and init says it is gone at the next restart" {
  unpack_layer
  stub_key_server_setup
  disk_host
  tang_package
  mkdir -p "$HPS_ROOT/etc/systemd/system/tangd.socket.d"
  printf '[Socket]\nListenStream=\nListenStream=7500\n' > "$HPS_ROOT/etc/systemd/system/tangd.socket.d/10-hps.conf"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"bootstrap.conf records no key server: it is gone at the next restart"* ]]
  ! grep -q 'tangd.socket' "$CALLS"
  ! grep -q '^key-server-setup ' "$CALLS"
}

@test "tang: a record on a RAM-booted host is not applied (the layer's services stay down there)" {
  unpack_layer
  stub_key_server_setup
  printf 'IPS_ADDRESS=10.9.9.9\nKEY_SERVER=yes\nKEY_SERVER_PORT=7500\n' > "$HPS_PERSIST/bootstrap.conf"
  tang_package
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^key-server-setup ' "$CALLS"
}

@test "the unlock unit orders itself after tangd.socket and never pulls it in" {
  # a Wants= started the listener again at every boot, after init's tang step had stopped it on a host that is no key server
  run grep -E '^Wants=.*tangd' "$ROOT/bootstrap/units/hps-state-unlock.service"
  [ "$status" -eq 1 ]
  grep -qE '^After=.*tangd\.socket' "$ROOT/bootstrap/units/hps-state-unlock.service"
}

# never <grep args>: fails the test when the pattern is found (a mid-test "! cmd" does not fail it)
never() {
  if grep "$@"; then
    echo "unexpected match: $*" >&2
    return 1
  fi
}

@test "the cluster VM's unit is started by init only where bootstrap.conf holds the record, in the same start as the boot server's unit, and with no boot server image too" {
  unpack_layer
  disk_host
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  never -q 'hps-cluster-vm.service' "$CALLS"
  [[ "$output" == *"holds no cluster VM record: hps-cluster-vm.service is not started"* ]]
  # a record and no boot server image: the VM starts with no boot server
  : > "$CALLS"
  disk_host 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03
CLUSTER_VM_DISKS=ata-D1
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-reserve-refresh.timer libvirtd.service hps-cluster-vm.service' "$CALLS"
  never -q 'start.*hps-ips.service' "$CALLS"
  # a record and a boot server image: one transaction, the unit after the container's
  : > "$CALLS"
  disk_host 'IPS_IMAGE=hps-ips:1
CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03
CLUSTER_VM_DISKS=ata-D1
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-ips.service hps-reserve-refresh.timer libvirtd.service hps-cluster-vm.service' "$CALLS"
  # the unit is installed from the bundle with the rest
  [ -f "$HPS_ROOT/run/systemd/system/hps-cluster-vm.service" ]
}

@test "a RAM-booted deployed host does not start the cluster VM either" {
  unpack_layer
  printf 'IPS_ADDRESS=10.9.9.9\nCLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03\nCLUSTER_VM_DISKS=ata-D1\n' > "$HPS_PERSIST/bootstrap.conf"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  never -q 'hps-cluster-vm.service' "$CALLS"
}

# the host VMs of a host that has no cluster VM (docs/BOOTSTRAP.md, "Host VMs"): one instance of hps-host-vm@.service for each record under
# hps-persist/host-vms, started in the same transaction as the layer's other units, ordered by drop-ins
host_vm_record() { # NAME ORDER
  mkdir -p "$HPS_PERSIST/host-vms"
  printf 'HOST_VM_NAME=%s\nHOST_VM_ORDER=%s\nHOST_VM_NIC_MAC=52:54:00:aa:bb:%02d\nHOST_VM_MEMORY_MIB=2048\nHOST_VM_VCPUS=1\nHOST_VM_BRIDGES=br-prov\n' "$1" "$2" "$2" > "$HPS_PERSIST/host-vms/$1.conf"
}

@test "the host VMs: one instance each, in the order of their records, with the drop-ins that order them, and the cluster VM's unit is not started" {
  unpack_layer
  host_vm_record compute1 20
  host_vm_record storage1 10
  disk_host 'IPS_IMAGE=hps-ips:1
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'systemctl start --no-block hps-state.target hps-bridges.service hps-ips.service hps-reserve-refresh.timer libvirtd.service hps-host-vm@storage1.service hps-host-vm@compute1.service' "$CALLS"
  never -q 'hps-cluster-vm.service' "$CALLS"
  [ -f "$HPS_ROOT/run/systemd/system/hps-host-vm@.service" ]
  [ ! -e "$HPS_ROOT/run/systemd/system/hps-host-vm@storage1.service.d" ]
  [ "$(sed -n 's/^After=//p' "$HPS_ROOT/run/systemd/system/hps-host-vm@compute1.service.d/10-order.conf")" == "hps-host-vm@storage1.service" ]
  grep -q 'systemctl daemon-reload' "$CALLS"
}

@test "the host VMs: a host with no record starts none and keeps the line it had; a record next to a cluster VM record starts the cluster VM and says so; a RAM boot starts none" {
  unpack_layer
  disk_host
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  never -q 'hps-host-vm' "$CALLS"
  [[ "$output" == *"holds no cluster VM record: hps-cluster-vm.service is not started"* ]]
  : > "$CALLS"
  host_vm_record storage1 10
  disk_host 'CLUSTER_VM_NIC_MAC=52:54:00:aa:bb:03
CLUSTER_VM_DISKS=ata-D1
'
  run bash "$HPS_RUN_DIR/bundle/init" refresh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"a host has either, so no host VM is started"* ]]
  grep -q 'hps-cluster-vm.service' "$CALLS"
  never -q 'start.*hps-host-vm@' "$CALLS"
  : > "$CALLS"
  printf 'IPS_ADDRESS=10.9.9.9\n' > "$HPS_PERSIST/bootstrap.conf"
  echo "BOOT_IMAGE=/vmlinuz boot=live ip=dhcp hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.domain=lab.test" > "$HPS_CMDLINE"
  run bash "$HPS_RUN_DIR/bundle/init" boot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  never -q 'hps-host-vm@' "$CALLS"
}
