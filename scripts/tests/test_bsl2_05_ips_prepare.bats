#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer), stage 2: bootstrap/scripts/bootstrap-ips-prepare, what hps-ips.service needs before the
# boot server container starts: no other boot server, the image loaded from its archive, ips.env.

load bsl2_helpers

setup() {
  bsl2_setup
  P="$ROOT/bootstrap/scripts/bootstrap-ips-prepare"
  export HPS_IPS_DIR="$TEST_DIR/ipsdir" HPS_GUARD="$TEST_DIR/bin/guard" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/ips-storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/ips-run"
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  SHA=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_IMAGE=hps-ips:1' \
    'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "IPS_IMAGE_SHA256=$SHA" > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/guard" << 'EOF'
#!/bin/bash
echo "guard $*" >> "$TEST_DIR/calls"
if [[ $1 == holder ]]; then
  echo "${SHIM_HOLDER_OUT:-no machine answers ARP}"
  exit "${SHIM_HOLDER_RC:-0}"
fi
echo "${SHIM_GUARD_OUT:-no foreign DHCP server}"
exit "${SHIM_GUARD_RC:-0}"
EOF
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $*" >> "$TEST_DIR/calls"
case $1 in
  image) [[ -f "$TEST_DIR/loaded" ]] && [[ -z ${SHIM_NO_IMAGE:-} ]]; exit $? ;;
  load) [[ -n ${SHIM_LOAD_OVERLAY:-} ]] && { echo "Error: configure storage: kernel does not support overlay fs: unable to create kernel-style whiteout: operation not permitted" >&2; exit 125; }
    [[ -n ${SHIM_LOAD_FAIL:-} ]] && exit 1; touch "$TEST_DIR/loaded" ;;
esac
EOF
  chmod +x "$TEST_DIR/bin/guard" "$TEST_DIR/bin/podman"
}

teardown() { bsl2_teardown; }

@test "a start loads the image from its archive and writes ips.env with the address and prefix on the bridge" {
  run bash "$P"
  [ "$status" -eq 0 ]
  grep -q "guard probe --iface br-prov --own-ip 192.0.2.10" "$TEST_DIR/calls"
  grep -q "podman load -i $TEST_DIR/persist/ips-image.tar" "$TEST_DIR/calls"
  [ "$(cat "$HPS_IPS_DIR/ips.env")" == "$(printf '%s\n' '# written by bootstrap-ips-prepare from bootstrap.conf at every start' 'IMAGE=hps-ips:1' 'IFACE=br-prov' 'ADDRESS=192.0.2.5/24')" ]
}

@test "an image already in the container store is not loaded again" {
  touch "$TEST_DIR/loaded"
  run bash "$P"
  [ "$status" -eq 0 ]
  ! grep -q "podman load" "$TEST_DIR/calls"
}

@test "another boot server answering refuses the start (3) and writes nothing" {
  SHIM_GUARD_RC=1 SHIM_GUARD_OUT="foreign DHCP server 192.0.2.99" run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"another DHCP server answers on br-prov"*"192.0.2.99"* ]]
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  ! grep -q "podman load" "$TEST_DIR/calls"
}

@test "a probe that could not run is said and the start goes on" {
  SHIM_GUARD_RC=2 run bash "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not run (exit 2)"* ]]
  [ -f "$HPS_IPS_DIR/ips.env" ]
}

@test "another machine answering for the container address refuses the start (3), names the MAC and the address, and writes nothing" {
  SHIM_HOLDER_RC=1 SHIM_HOLDER_OUT="192.0.2.5 is answered for on br-prov by 02:aa:bb:cc:dd:ee" run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"another machine answers for the boot server address 192.0.2.5 on br-prov"*"02:aa:bb:cc:dd:ee"* ]]
  grep -q "guard holder --iface br-prov --ip 192.0.2.5" "$TEST_DIR/calls"
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  ! grep -q "podman load" "$TEST_DIR/calls"
}

@test "no machine answering for the container address is one log line and the start goes on" {
  run bash "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no other machine answers for 192.0.2.5 on br-prov"* ]]
  [ -f "$HPS_IPS_DIR/ips.env" ]
}

@test "a holder check that could not run is said and the start goes on" {
  SHIM_HOLDER_RC=2 SHIM_HOLDER_OUT="no ip command" run bash "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"holder check of 192.0.2.5 on br-prov could not run (exit 2)"* ]]
  [ -f "$HPS_IPS_DIR/ips.env" ]
}

@test "the DHCP probe refusal comes first and the holder check is not asked" {
  SHIM_GUARD_RC=1 run bash "$P"
  [ "$status" -eq 3 ]
  ! grep -q "guard holder" "$TEST_DIR/calls"
}

@test "an archive that does not match its sha256 is refused and not loaded" {
  printf 'tampered\n' >> "$TEST_DIR/persist/ips-image.tar"
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"has sha256"* ]]
  ! grep -q "podman load" "$TEST_DIR/calls"
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
}

@test "no image and no archive, a missing archive file, and a load that fails or yields another image are refused" {
  grep -v 'IPS_IMAGE_ARCHIVE\|IPS_IMAGE_SHA256' "$TEST_DIR/persist/bootstrap.conf" > "$TEST_DIR/c2"
  cp "$TEST_DIR/persist/bootstrap.conf" "$TEST_DIR/c1"
  cp "$TEST_DIR/c2" "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPS_IMAGE_ARCHIVE is not set"* ]]
  cp "$TEST_DIR/c1" "$TEST_DIR/persist/bootstrap.conf"
  rm "$TEST_DIR/persist/ips-image.tar"
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"is not there"* ]]
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  SHIM_LOAD_FAIL=1 run bash "$P"
  [ "$status" -eq 1 ]
  SHIM_NO_IMAGE=1 run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"holds no image named hps-ips:1"* ]]
}

@test "a start marks the container store as used by root, once its image is there (loaded or already in the store)" {
  run bash "$P"
  [ "$status" -eq 0 ]
  [ -f "$TEST_DIR/ips-store-used" ]
  rm -f "$TEST_DIR/ips-store-used"
  touch "$TEST_DIR/loaded"
  run bash "$P"
  [ "$status" -eq 0 ]
  [ -f "$TEST_DIR/ips-store-used" ]
}

@test "a load that fails with the overlay-support message says the likely cause and the remedy once, deletes nothing and marks nothing" {
  mkdir -p "$HPS_IPS_DIR/containers/storage" "$TEST_DIR/ips-run"
  : > "$HPS_IPS_DIR/containers/storage/keep"
  : > "$TEST_DIR/ips-run/keep"
  SHIM_LOAD_OVERLAY=1 run bash "$P"
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel does not support overlay fs"* ]]
  [[ "$output" == *"podman load of $TEST_DIR/persist/ips-image.tar failed"* ]]
  [ "$(grep -c 'without CAP_MKNOD' <<< "$output")" -eq 1 ]
  [[ "$output" == *"restart the host"* ]]
  [ -f "$HPS_IPS_DIR/containers/storage/keep" ]
  [ -f "$TEST_DIR/ips-run/keep" ]
  [ ! -e "$TEST_DIR/ips-store-used" ]
  # another failure of the load gets no such line
  SHIM_LOAD_FAIL=1 run bash "$P"
  [ "$status" -eq 1 ]
  [[ "$output" != *"CAP_MKNOD"* ]]
}

@test "each bad or missing value of bootstrap.conf is refused (3)" {
  local bad
  for bad in 'IPS_ADDRESS=192.0.2' 'HOST_ADDRESS=192.0.2.10' 'BOOT_BRIDGE=eth0' 'IPS_IMAGE=Bad Image'; do
    k=${bad%%=*}
    grep -v "^$k=" "$TEST_DIR/persist/bootstrap.conf" > "$TEST_DIR/c"
    echo "$bad" >> "$TEST_DIR/c"
    cp "$TEST_DIR/c" "$TEST_DIR/persist/bootstrap.conf"
    run bash "$P"
    [ "$status" -eq 3 ] || { echo "$bad: $status"; return 1; }
    printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_IMAGE=hps-ips:1' > "$TEST_DIR/persist/bootstrap.conf"
    echo "IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar" >> "$TEST_DIR/persist/bootstrap.conf"
    echo "IPS_IMAGE_SHA256=$SHA" >> "$TEST_DIR/persist/bootstrap.conf"
  done
  rm "$TEST_DIR/persist/bootstrap.conf"
  run bash "$P"
  [ "$status" -eq 3 ]
}

# ---- port 80 ----------------------------------------------------------------------------------------------------------------

# ss_shim LINE...: ss -H -ltn prints these lines
ss_shim() {
  { printf '#!/bin/bash\necho "ss $*" >> "$TEST_DIR/calls"\n'; printf 'echo "%s"\n' "$@"; } > "$TEST_DIR/bin/ss"
  chmod +x "$TEST_DIR/bin/ss"
  export HPS_SS="$TEST_DIR/bin/ss"
}

@test "port 80: a wildcard listener (tangd.socket) refuses the start (3) with one line naming it, before the image is loaded" {
  ss_shim 'LISTEN 0 4096 *:80 *:*' 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*'
  run bash "$P"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: port 80 is already listened on at *:80"*"192.0.2.5:80"* ]]
  [ "$(grep -c 'port 80' <<< "$output")" -eq 1 ]
  grep -q '^ss -H -ltn' "$TEST_DIR/calls"
  [ ! -e "$HPS_IPS_DIR/ips.env" ]
  ! grep -q "podman load" "$TEST_DIR/calls"
}

@test "port 80: 0.0.0.0, [::] and the container's own address on port 80 each refuse the start" {
  local l
  for l in '0.0.0.0:80' '[::]:80' '192.0.2.5:80'; do
    ss_shim "LISTEN 0 4096 $l *:*"
    run bash "$P"
    [ "$status" -eq 3 ] || { echo "$l: $output"; return 1; }
    [[ "$output" == *"listened on at $l"* ]]
  done
}

@test "port 80: another port, another address, or no listener at all leaves the start as it was" {
  ss_shim 'LISTEN 0 4096 *:7500 *:*' 'LISTEN 0 128 192.0.2.10:80 0.0.0.0:*' 'LISTEN 0 128 *:8080 *:*' 'LISTEN 0 128 127.0.0.1:80 *:*'
  run bash "$P"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$HPS_IPS_DIR/ips.env" ]
  ss_shim
  run bash "$P"
  [ "$status" -eq 0 ]
}

@test "port 80: an IPS_CONTAINER_ADDRESS is the container's address that is checked" {
  printf 'IPS_CONTAINER_ADDRESS=192.0.2.77/24\n' >> "$TEST_DIR/persist/bootstrap.conf"
  ss_shim 'LISTEN 0 128 192.0.2.5:80 *:*'
  run bash "$P"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ss_shim 'LISTEN 0 128 192.0.2.77:80 *:*'
  run bash "$P"
  [ "$status" -eq 3 ]
}

@test "port 80: a host without ss says so and goes on" {
  export HPS_SS="$TEST_DIR/bin/no-such-ss"
  run bash "$P"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ss is not installed: port 80 is not checked"* ]]
}
