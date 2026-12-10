#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): the container store of the boot server is on the state volume. The layer runs from a live-boot root
# that is an overlayfs, where podman's overlay driver refuses to run (job 49: "'overlay' is not supported over overlayfs"). One
# storage.conf, written by bootstrap-ips-prepare and named through CONTAINERS_STORAGE_CONF (the unit and hps-conf.sh), puts the
# graph root at <state>/containers/storage. Every podman call of the layer's path carries it; a container host's does not; and
# `hps-bootstrap ips-image --remove` takes the container away again. The podman, ip and systemctl commands are shims that record
# their argv and the variable.

load bsl2_helpers

setup() {
  bsl2_setup
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  IMG="$ROOT/bootstrap/scripts/bootstrap-ips-image"
  LAUNCH="$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  STATE="$TEST_DIR/state"
  SC="$TEST_DIR/run/ips-containers-storage.conf"
  mkdir -p "$STATE" "$TEST_DIR/run"
  export HPS_IPS_DIR="$STATE" HPS_GUARD="$TEST_DIR/bin/guard" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$SC" HPS_IPS_RUNROOT="$TEST_DIR/run/containers"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_NET_DIR="$TEST_DIR/sys-net"
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  SHA=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_BRIDGE=br-ips' 'IPS_CONTAINER_ADDRESS=10.9.0.5/24' \
    'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "IPS_IMAGE_SHA256=$SHA" > "$TEST_DIR/persist/bootstrap.conf"
  mkdir -p "$TEST_DIR/sys-net/br-ips"
  printf '#!/bin/bash\necho "no foreign DHCP server"\n' > "$TEST_DIR/bin/guard"
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $* | CSC=${CONTAINERS_STORAGE_CONF:-unset}" >> "$TEST_DIR/calls"
case $1 in
  image) [[ -f "$TEST_DIR/loaded" ]]; exit $? ;;
  load) touch "$TEST_DIR/loaded" ;;
esac
EOF
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
echo "systemctl $*" >> "$TEST_DIR/calls"
if [[ $1 == is-active ]]; then
  [[ -f $TEST_DIR/unitstate ]] || exit 3
  cat "$TEST_DIR/unitstate"
  [[ $(cat "$TEST_DIR/unitstate") == active ]]
  exit $?
fi
exit 0
EOF
  printf '#!/bin/bash\necho "ip $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/ip"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/iptables"
  chmod +x "$TEST_DIR/bin/guard" "$TEST_DIR/bin/podman" "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/ip" "$TEST_DIR/bin/iptables"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

# every line of the log that is a podman call
podman_calls() { grep '^podman ' "$TEST_DIR/calls"; }

@test "every podman call of prepare carries the storage.conf of the state volume" {
  run bash "$P"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(podman_calls | wc -l)" -ge 3 ]
  # exists, load, exists: each one named the file
  [ "$(podman_calls | grep -c "| CSC=$SC\$")" -eq "$(podman_calls | wc -l)" ]
  podman_calls | grep -q '^podman load -i '
  [ -f "$SC" ]
  grep -qx 'driver = "overlay"' "$SC"
  grep -qx "graphroot = \"$STATE/containers/storage\"" "$SC"
  grep -qx "runroot = \"$TEST_DIR/run/containers\"" "$SC"
  [ -d "$STATE/containers/storage" ]
}

@test "the storage.conf of the unit and of the library are the same path, the run root is under /run, the graph root on the state volume" {
  grep -qx 'Environment=CONTAINERS_STORAGE_CONF=/run/hps/ips-containers-storage.conf' "$ROOT/bootstrap/units/hps-ips.service"
  grep -q 'conf=${HPS_IPS_STORAGE_CONF:-/run/hps/ips-containers-storage.conf}' "$ROOT/bootstrap/lib/hps-conf.sh"
  grep -q 'run=${HPS_IPS_RUNROOT:-/run/hps-ips/containers}' "$ROOT/bootstrap/lib/hps-conf.sh"
  grep -q 'graphroot = "%s/containers/storage"' "$ROOT/bootstrap/lib/hps-conf.sh"
}

@test "the state volume not mounted is refused in one line: no store on the RAM root, no podman, no ips.env" {
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: the state volume is not mounted at $STATE"*"never put on the RAM root"* ]]
  [ "$(printf '%s\n' "$output" | grep -c 'refused')" -eq 1 ]
  [ ! -s "$TEST_DIR/calls" ]
  [ ! -e "$SC" ]
  [ ! -e "$STATE/containers" ]
  [ ! -e "$STATE/ips.env" ]
}

@test "an image that is in the store is not loaded again, on this start or after a reboot" {
  run bash "$P"
  [ "$status" -eq 0 ]
  [ "$(podman_calls | grep -c '^podman load')" -eq 1 ]
  # the store is on the state volume, so it is still there at the next boot: the storage.conf is written again, nothing is loaded
  rm -f "$SC"
  : > "$TEST_DIR/calls"
  run bash "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"is in the container store"* ]]
  [ "$(podman_calls | grep -c '^podman load')" -eq 0 ]
  [ "$(podman_calls | grep -c "| CSC=$SC\$")" -eq 1 ]
  [ -f "$SC" ]
}

# the launcher on a state volume prepared like the seed leaves it
launch_setup() {
  mkdir -p "$TEST_DIR/root/var/lib" "$STATE/srv" "$STATE/hps-system"
  ln -s "$STATE" "$TEST_DIR/root/var/lib/hps-ips"
  printf 'IMAGE=hps-ips:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\n' > "$STATE/ips.env"
}

@test "hps-ips-launch start and stop run podman with the unit's storage.conf, and refuse when the file is not there" {
  launch_setup
  : > "$SC"
  CONTAINERS_STORAGE_CONF="$SC" HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(podman_calls | grep -c "| CSC=$SC\$")" -eq 1 ]
  podman_calls | grep -q '^podman run --name hps-ips '
  : > "$TEST_DIR/calls"
  CONTAINERS_STORAGE_CONF="$SC" HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" stop
  [ "$status" -eq 0 ]
  [ "$(podman_calls)" == "podman stop --time 30 hps-ips | CSC=$SC" ]
  rm -f "$SC"
  : > "$TEST_DIR/calls"
  CONTAINERS_STORAGE_CONF="$SC" HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 3 ]
  [[ "$output" == *"CONTAINERS_STORAGE_CONF names $SC, which is not there"* ]]
  [ -z "$(podman_calls || true)" ]
}

@test "the container host's path of hps-ips-launch is unchanged: no storage setting without the layer's variable" {
  launch_setup
  R="$TEST_DIR/root/var/lib/hps-ips"
  env -u CONTAINERS_STORAGE_CONF HPS_CNH_ROOT="$TEST_DIR/root" bash "$LAUNCH" start
  want="podman run --name hps-ips --replace --rm --privileged --cgroupns=host --network=host --hostname=ips --log-driver=journald --log-opt=tag=hps-ips --stop-timeout=30 --volume $R/srv:/srv --volume $R/hps-system:/srv/hps-system --volume /sys/fs/cgroup:/sys/fs/cgroup:rw hps-ips:1 | CSC=unset"
  [ "$(podman_calls)" == "$want" ]
  : > "$TEST_DIR/calls"
  env -u CONTAINERS_STORAGE_CONF HPS_CNH_ROOT="$TEST_DIR/root" bash "$LAUNCH" stop
  [ "$(podman_calls)" == "podman stop --time 30 hps-ips | CSC=unset" ]
  # and the container host's own unit and scripts never name it
  ! grep -q 'CONTAINERS_STORAGE_CONF' "$ROOT/nix/modules/profiles/container-host.nix"
  ! grep -rq 'CONTAINERS_STORAGE_CONF' "$ROOT/node-manager/nixos-26/scripts"
}

@test "no script of the layer but prepare, load, ips-status, ips-log, ips-op and ips-op-input runs podman" {
  local f
  for f in "$ROOT"/bootstrap/scripts/* "$ROOT/bootstrap/init" "$ROOT/bootstrap/lib/hps-conf.sh"; do
    case $f in */bootstrap-ips-prepare | */bootstrap-ips-load | */ips-status | */ips-log | */ips-op | */ips-op-input) continue ;; esac
    if grep -Eq '^[[:space:]]*[^#[:space:]][^#]*(podman |podman$)' "$f"; then echo "podman is run in $f"; return 1; fi
  done
  grep -q 'ips_storage_use' "$P"
  grep -q 'CONTAINERS_STORAGE_CONF' "$ROOT/bootstrap/scripts/ips-status"
  grep -q 'CONTAINERS_STORAGE_CONF' "$ROOT/bootstrap/scripts/ips-log"
  grep -q 'CONTAINERS_STORAGE_CONF' "$ROOT/bootstrap/scripts/ips-op"
  grep -q 'CONTAINERS_STORAGE_CONF' "$ROOT/bootstrap/scripts/ips-op-input"
}

# ---- hps-bootstrap ips-image --remove ------------------------------------------------------------------------------------------------

snapconf() { sha256sum "$TEST_DIR/persist/bootstrap.conf"; }

@test "--remove is a dry run without --apply: it says what it would do and changes nothing" {
  printf 'active\n' > "$TEST_DIR/unitstate"
  before=$(snapconf)
  run bash "$IMG" --remove
  [ "$status" -eq 0 ]
  [[ "$output" == *"stop hps-ips.service (it is active)"* ]]
  [[ "$output" == *"IPS-IMAGE remove image=hps-ips:1 dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [ "$before" == "$(snapconf)" ]
  ! grep -q 'systemctl stop' "$TEST_DIR/calls"
  [ ! -e "$TEST_DIR/persist/bootstrap.conf.prev" ]
}

@test "--remove --apply stops the unit, removes the three image keys atomically and keeps .prev, the archive, the store and the bridge keys" {
  printf 'active\n' > "$TEST_DIR/unitstate"
  mkdir -p "$STATE/srv" "$STATE/hps-system" "$STATE/containers/storage"
  printf 'layer\n' > "$STATE/containers/storage/blob"
  cp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/conf.orig"
  run bash "$IMG" --remove --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-IMAGE remove image=hps-ips:1 done"* ]]
  grep -qx 'systemctl stop hps-ips.service' "$TEST_DIR/calls"
  grep -qx 'systemctl reset-failed hps-ips.service' "$TEST_DIR/calls"
  # stop before the keys go
  [ "$(grep -n 'systemctl stop' "$TEST_DIR/calls" | cut -d: -f1)" -lt "$(grep -n 'reset-failed' "$TEST_DIR/calls" | cut -d: -f1)" ]
  ! grep -q '^IPS_IMAGE' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_BRIDGE=br-ips' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_CONTAINER_ADDRESS=10.9.0.5/24' "$TEST_DIR/persist/bootstrap.conf"
  grep -qx 'IPS_ADDRESS=192.0.2.5' "$TEST_DIR/persist/bootstrap.conf"
  cmp "$TEST_DIR/conf.orig" "$TEST_DIR/persist/bootstrap.conf.prev"
  [ -f "$TEST_DIR/persist/ips-image.tar" ]
  [ -d "$STATE/srv" ] && [ -d "$STATE/hps-system" ]
  [ "$(cat "$STATE/containers/storage/blob")" == layer ]
  [ -z "$(ls "$TEST_DIR/persist" | grep -E '\.new' || true)" ]
  # no podman call: the store is not touched
  ! grep -q '^podman' "$TEST_DIR/calls"
}

@test "--remove --apply on a unit that is looping (activating) stops it; on a failed one resets it; on a stopped one only says so" {
  printf 'activating\n' > "$TEST_DIR/unitstate"
  run bash "$IMG" --remove --apply
  [ "$status" -eq 0 ]
  grep -qx 'systemctl stop hps-ips.service' "$TEST_DIR/calls"
  ! grep -q '^IPS_IMAGE' "$TEST_DIR/persist/bootstrap.conf"
  : > "$TEST_DIR/calls"
  printf 'IPS_ADDRESS=192.0.2.5\nIPS_IMAGE=hps-ips:1\n' > "$TEST_DIR/persist/bootstrap.conf"
  printf 'failed\n' > "$TEST_DIR/unitstate"
  run bash "$IMG" --remove --apply
  [ "$status" -eq 0 ]
  ! grep -q 'systemctl stop' "$TEST_DIR/calls"
  grep -qx 'systemctl reset-failed hps-ips.service' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  rm -f "$TEST_DIR/unitstate"
  run bash "$IMG" --remove --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"names no boot server image: nothing to remove there"* ]]
  ! grep -q 'systemctl stop' "$TEST_DIR/calls"
}

@test "--remove takes no other option, and a unit that cannot be stopped leaves bootstrap.conf as it was" {
  run bash "$IMG" --remove --image x:1
  [ "$status" -eq 2 ]
  run bash "$IMG" --remove --sha256 "$SHA"
  [ "$status" -eq 2 ]
  printf 'active\n' > "$TEST_DIR/unitstate"
  printf '#!/bin/bash\necho "systemctl $*" >> "$TEST_DIR/calls"\n[[ $1 == is-active ]] && { echo active; exit 0; }\n[[ $1 == stop ]] && exit 1\nexit 0\n' > "$TEST_DIR/bin/systemctl"
  before=$(snapconf)
  run bash "$IMG" --remove --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be stopped; bootstrap.conf is untouched"* ]]
  [ "$before" == "$(snapconf)" ]
}

@test "a host with no bootstrap.conf is refused" {
  rm -f "$TEST_DIR/persist/bootstrap.conf"
  run bash "$IMG" --remove --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"holds no deployment"* ]]
}
