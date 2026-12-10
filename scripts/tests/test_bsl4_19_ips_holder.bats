#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# The holder of the floating boot server (docs/adr/0013-the-boot-server-floats.md, piece 1): hps-ips-launch start writes
# <state>/live.holder before the container starts and stop-post removes it; bootstrap-ips-prepare writes HOST into ips.env and
# hps-ips-launch gives it to the container as HPS_LAYER_HOST; bin/hps-ips-float-start makes the float key and records ips_active_host
# only when it differs. podman, ip and iptables are shims.

load bsl2_helpers

setup() {
  bsl2_setup
  LAUNCH="$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  START="$ROOT/bin/hps-ips-float-start"
  STATE="$TEST_DIR/state"
  mkdir -p "$TEST_DIR/root/var/lib" "$STATE/srv/hps-config" "$STATE/hps-system"
  ln -s "$STATE" "$TEST_DIR/root/var/lib/hps-ips"
  printf '41\n' > "$STATE/srv/hps-config/GENERATION"
  printf '0123abcd-4567-89ef-0123-456789abcdef\n' > "$TEST_DIR/boot_id"
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\nHOST=bsl1\n' > "$STATE/ips.env"
  printf '#!/bin/bash\necho "ip $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/ip"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/iptables"
  # podman records what the holder file held at the moment the container would start
  cat > "$TEST_DIR/bin/podman" << 'SHIM'
#!/bin/bash
echo "podman $*" >> "$TEST_DIR/calls"
if [[ $1 == run ]]; then cp "$STATE/live.holder" "$TEST_DIR/holder.at-start" 2> /dev/null || echo missing > "$TEST_DIR/holder.at-start"; fi
SHIM
  # arping records its call and answers with the exit code in $TEST_DIR/arping.rc (default 0)
  cat > "$TEST_DIR/bin/arping" << 'SHIM'
#!/bin/bash
echo "arping $*" >> "$TEST_DIR/calls"
exit "$(cat "$TEST_DIR/arping.rc" 2> /dev/null || echo 0)"
SHIM
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/iptables" "$TEST_DIR/bin/podman" "$TEST_DIR/bin/arping"
  export STATE HPS_CNH_ROOT="$TEST_DIR/root" HPS_BOOT_ID_FILE="$TEST_DIR/boot_id"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

@test "start writes live.holder before the container starts: host, boot_id, generation, since" {
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sed -n 's/^host=//p' "$TEST_DIR/holder.at-start")" == bsl1 ]
  [ "$(sed -n 's/^boot_id=//p' "$TEST_DIR/holder.at-start")" == 0123abcd-4567-89ef-0123-456789abcdef ]
  [ "$(sed -n 's/^generation=//p' "$TEST_DIR/holder.at-start")" == 41 ]
  [[ "$(sed -n 's/^since=//p' "$TEST_DIR/holder.at-start")" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
  [ "$(wc -l < "$STATE/live.holder")" -eq 4 ]
  # beside its name and renamed: nothing is left over
  [ -z "$(ls -A "$STATE" | grep '^\.live\.holder' || true)" ]
}

@test "start sends gratuitous ARP for the service address after the address is on the bridge and before the container starts" {
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'arping -U -c 3 -I br-ips 10.9.0.5' "$TEST_DIR/calls"
  a=$(grep -n '^ip addr replace 10.9.0.5/24 dev br-ips$' "$TEST_DIR/calls" | cut -d: -f1)
  g=$(grep -n '^arping ' "$TEST_DIR/calls" | cut -d: -f1)
  p=$(grep -n '^podman run ' "$TEST_DIR/calls" | cut -d: -f1)
  [ -n "$a" ] && [ -n "$g" ] && [ -n "$p" ]
  [ "$a" -lt "$g" ] && [ "$g" -lt "$p" ]
}

@test "a failed gratuitous ARP is logged and does not stop the start; a missing arping does not either" {
  printf '2\n' > "$TEST_DIR/arping.rc"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"arping -U for 10.9.0.5 on br-ips failed (exit 2): the start goes on"* ]]
  grep -q '^podman run ' "$TEST_DIR/calls"
  [ -f "$STATE/live.holder" ]
  rm -f "$TEST_DIR/bin/arping" "$STATE/live.holder"
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  [[ "$output" == *"the start goes on"* ]]
  grep -q '^podman run ' "$TEST_DIR/calls"
}

@test "the container is given the layer host as HPS_LAYER_HOST; with no HOST it is given nothing" {
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  grep -q '^podman run .*--env HPS_LAYER_HOST=bsl1 ' "$TEST_DIR/calls"
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\n' > "$STATE/ips.env"
  : > "$TEST_DIR/calls"
  run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  run ! grep -q 'HPS_LAYER_HOST' "$TEST_DIR/calls"
  # with no HOST the holder names this machine
  [ -n "$(sed -n 's/^host=//p' "$STATE/live.holder")" ]
}

@test "stop-post removes live.holder, also when ips.env cannot be read, and a stop leaves it to stop-post" {
  run bash "$LAUNCH" start
  [ -f "$STATE/live.holder" ]
  run bash "$LAUNCH" stop
  [ "$status" -eq 0 ]
  [ -f "$STATE/live.holder" ]
  run bash "$LAUNCH" stop-post
  [ "$status" -eq 0 ]
  [ ! -e "$STATE/live.holder" ]
  run bash "$LAUNCH" start
  rm -f "$STATE/ips.env"
  run bash "$LAUNCH" stop-post
  [ ! -e "$STATE/live.holder" ]
}

@test "a start that is refused writes no holder; a bad HOST is refused" {
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\nHOST=bad host\n' > "$STATE/ips.env"
  run bash "$LAUNCH" start
  [ "$status" -eq 3 ]
  [[ "$output" == *"HOST 'bad host'"* ]]
  [ ! -e "$STATE/live.holder" ]
  rm -rf "$STATE/srv"
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\nHOST=bsl1\n' > "$STATE/ips.env"
  run bash "$LAUNCH" start
  [ "$status" -eq 3 ]
  [ ! -e "$STATE/live.holder" ]
}

@test "bootstrap-ips-prepare writes HOST from HOST_NAME into ips.env, and nothing when HOST_NAME is not set" {
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  sha=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/guard"
  printf '#!/bin/bash\ncase $1 in image) exit 0 ;; esac\n' > "$TEST_DIR/bin/podman"
  chmod +x "$TEST_DIR/bin/guard"
  export HPS_IPS_DIR="$TEST_DIR/ipsdir" HPS_GUARD="$TEST_DIR/bin/guard" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/ips-storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/ips-run"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "IPS_IMAGE_SHA256=$sha" 'HOST_NAME=bsl1' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$TEST_DIR/ipsdir/ips.env")" == "$(printf '%s\n' '# written by bootstrap-ips-prepare from bootstrap.conf at every start' 'IMAGE=hps-ips:1' 'IFACE=br-prov' 'ADDRESS=192.0.2.5/24' 'HOST=bsl1')" ]
  grep -v '^HOST_NAME=' "$TEST_DIR/persist/bootstrap.conf" > "$TEST_DIR/conf.new"
  mv "$TEST_DIR/conf.new" "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 0 ]
  run ! grep -q '^HOST=' "$TEST_DIR/ipsdir/ips.env"
  printf 'HOST_NAME=bad host\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 3 ]
}

@test "hps-ips-float-start makes the float key once and records ips_active_host only when it differs" {
  cfg="$TEST_DIR/cfg"
  mkdir -p "$cfg/system.db" "$cfg/clusters/lab/cluster.db" "$cfg/clusters/lab/hosts"
  printf '"lab"\n' > "$cfg/system.db/ACTIVE_CLUSTER.json"
  printf '10\n' > "$cfg/GENERATION"
  export HPS_CONFIG_BASE="$cfg" HPS_SYSTEM_REGISTRY="$cfg/system.db"
  run env HPS_LAYER_HOST=bsl1 perl "$START"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"the float key was made"* ]]
  [[ "$output" == *"ips_active_host is now bsl1"* ]]
  [ "$(stat -c %a "$cfg/float.key")" == 600 ]
  [[ "$(cat "$cfg/float.key")" =~ ^[0-9a-f]{64}$ ]]
  [ "$(cat "$cfg/GENERATION")" -eq 12 ]
  key=$(cat "$cfg/float.key")
  [[ "$output" != *"$key"* ]]
  # a restart on the same host moves nothing
  run env HPS_LAYER_HOST=bsl1 perl "$START"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the float key is there"* ]]
  [[ "$output" == *"ips_active_host is bsl1 already"* ]]
  [ "$(cat "$cfg/GENERATION")" -eq 12 ]
  [ "$(cat "$cfg/float.key")" == "$key" ]
  # a start on another host moves the generation once
  run env HPS_LAYER_HOST=bsl2 perl "$START"
  [ "$status" -eq 0 ]
  [ "$(cat "$cfg/GENERATION")" -eq 13 ]
  # no HPS_LAYER_HOST (a container host, a lab boot server): the key only, and ips_active_host is left as it was
  run env -u HPS_LAYER_HOST perl "$START"
  [ "$status" -eq 0 ]
  [ "$(cat "$cfg/GENERATION")" -eq 13 ]
  run env HPS_LAYER_HOST='bad host' perl "$START"
  [ "$status" -eq 1 ]
  # a frozen state is not written
  rm -f "$cfg/float.key"
  printf 'since=1\nby=test\nreason=test\n' > "$cfg/FREEZE"
  run env HPS_LAYER_HOST=bsl3 perl "$START"
  [ "$status" -eq 0 ]
  [[ "$output" == *"frozen"* ]]
  [ ! -e "$cfg/float.key" ]
  [ "$(cat "$cfg/GENERATION")" -eq 13 ]
}

@test "the unit of the float daemon, its allowlist entry, its module and its start by init" {
  U="$ROOT/bootstrap/units/hps-ips-float.service"
  grep -q '^ExecStart=/usr/local/sbin/hps-ips-float run$' "$U"
  grep -q '^Restart=on-failure$' "$U"
  # the unit of the boot server is not changed by it: no ordering after the float unit, no start of the float daemon in it
  run ! grep -qi 'float' "$ROOT/bootstrap/units/hps-ips.service"
  grep -qx 'ips-float profile=bootstrap' "$ROOT/bootstrap/allowlist"
  run ! grep -q '^hps-ips-float' "$ROOT/bootstrap/allowlist"
  grep -qx 'HPS::Float' "$ROOT/bootstrap/perl-modules"
  # init starts it in a call of its own, after the boot server's, and the boot server's start list is as it was
  grep -q 'run systemctl start --no-block hps-ips-float.service' "$ROOT/bootstrap/init"
  grep -q '^        units+=(hps-ips.service)$' "$ROOT/bootstrap/init"
}
