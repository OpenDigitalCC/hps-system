#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): ips-seed --new-cluster. bootstrap/scripts/bootstrap-ips-seed makes srv for a NEW cluster by running
# scripts/cluster-bootstrap.sh of the unpacked hps-system tarball (here a tarball of this tree, so the real script, the real registry
# and the real pre-start checks run) against srv.new; no replica is read and nothing of the calling boot server is copied. The
# "calling boot server" is a FIXTURE replica on the same volume that the new-cluster seed must never touch or copy from.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-ips-seed"
  LAUNCH="$ROOT/node-manager/nixos-26/boot/hps-ips-launch.sh"
  DS="$ROOT/bootstrap/scripts/disk-show"
  STATE="$TEST_DIR/state"
  PUB="$TEST_DIR/pub/packages/cnh"
  mkdir -p "$STATE/replica/gen-40/hps-config/clusters/lab" "$STATE/replica/gen-40/ctrl-exec/conf" "$PUB"
  printf '40\n' > "$STATE/replica/gen-40/hps-config/GENERATION"
  printf 'calling-boot-server-fixture\n' > "$STATE/replica/gen-40/hps-config/clusters/lab/note"
  printf 'calling-boot-server-fixture\n' > "$STATE/replica/gen-40/ctrl-exec/conf/dispatcher.key"
  ln -s gen-40 "$STATE/replica/current"
  # the tarball: this tree without its tests
  tar -czf "$PUB/hps-system-0123456789abcdef.tar.gz" -C "$ROOT" --exclude=scripts/tests lib scripts bin
  SHA=$(sha256sum "$PUB/hps-system-0123456789abcdef.tar.gz" | cut -d' ' -f1)
  SIZE=$(stat -c %s "$PUB/hps-system-0123456789abcdef.tar.gz")
  URL="file://$PUB/hps-system-0123456789abcdef.tar.gz"
  printf '%s\n' 'STATE_DEVICE=/dev/md/hps-state' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' \
    'IPS_BRIDGE=br-test' 'IPS_CONTAINER_ADDRESS=10.77.0.1/24' 'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image/x.tar' \
    > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
[[ $1 == is-active && -e $TEST_DIR/running ]]
EOF
  cat > "$TEST_DIR/bin/df" << 'EOF'
#!/bin/bash
echo "Avail"
if [[ -f $TEST_DIR/avail ]]; then cat "$TEST_DIR/avail"; else echo 1073741824; fi
EOF
  # cluster-bootstrap.sh logs through logger; the run needs none of the host's
  printf '#!/bin/bash\necho "$*" >> "%s/logger.log"\n' "$TEST_DIR" > "$TEST_DIR/bin/logger"
  chmod +x "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/df" "$TEST_DIR/bin/logger"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_ALLOW_FILE_URL=1 HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl"
  export HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$STATE"
  unset HPS_BASE HPS_CONFIG_BASE HPS_RESOURCES HPS_LOG HPS_SYSTEM_PATH
}

teardown() { bsl2_teardown; }

snap() { (cd "$TEST_DIR" && find state persist -not -type d -exec sha256sum {} + 2> /dev/null | sort -k2; find state -type l -printf '%p -> %l\n' | sort); }
# the boot server of the fixture: cluster lab, its networks 192.0.2.0/24 and 198.51.100.0/24
newc() { bash "$S" --new-cluster bsltest --own-cluster lab --avoid 192.0.2.0/24 --avoid 198.51.100.0/24 \
  --dhcp-range 10.77.0.100-10.77.0.199 --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE" "$@"; }
key() { jq -r . "$STATE/srv/hps-config/clusters/bsltest/cluster.db/$1.json"; }

refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused: "*"$want"* ]]
  [ "$before" == "$after" ]
  [ ! -e "$STATE/srv.new" ] && [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
}

@test "a dry run reads, checks and writes nothing, and names the settings it will use" {
  before=$(snap)
  run newc
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED new-cluster=bsltest iface=br-test address=10.77.0.1/24 range=10.77.0.100-10.77.0.199 srv=new system=${SHA:0:16} dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [[ "$output" == *"no replica, no key or secret of the calling boot server"* ]]
  [[ "$output" == *"network_layout: one network, prov = 10.77.0.0/24, bridge br-prov, purpose provisioning, uplink boot"* ]]
  [ "$before" == "$(snap)" ]
  [ ! -e "$STATE/srv" ]
}

@test "--apply makes a cluster of its own from cluster-bootstrap.sh: registry, ACTIVE_CLUSTER, no key, nothing of the calling boot server" {
  run newc --domain bsltest.hps --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-SEED done"* ]]
  [ "$(jq -r . "$STATE/srv/hps-config/system.db/ACTIVE_CLUSTER.json")" == bsltest ]
  [ "$(key CLUSTER_NAME)" == bsltest ]
  [ "$(key network_dhcp_ip)" == 10.77.0.1 ]
  [ "$(key network_dhcp_iface)" == br-test ]
  [ "$(key network_cidr)" == 10.77.0.0/24 ]
  [ "$(key network_dhcp_range_start)" == 10.77.0.100 ]
  [ "$(key network_dhcp_range_end)" == 10.77.0.199 ]
  [ "$(key network_dns_domain)" == bsltest.hps ]
  # the layout: one network, prov, the provisioning network of the cluster on the boot bridge br-prov (not the container's br-test)
  [ "$(key network_layout | jq -cS .)" == '{"prov":{"bridge":"br-prov","cidr":"10.77.0.0/24","purpose":"provisioning","uplink":"boot"}}' ]
  # no secret exists yet: the container makes its CA, key and keysafe at its first start
  [ ! -e "$STATE/srv/ctrl-exec" ]
  [ -z "$(find "$STATE/srv" -iname '*keysafe*' -o -name '*.key' -o -name '*.crt' -o -name '*.pem')" ]
  # the staging directory's own paths are not left in srv: the container writes hps.conf at its start
  [ ! -e "$STATE/srv/hps.conf" ]
  [ -z "$(grep -rIlF "$STATE/srv.new" "$STATE/srv" || true)" ]
  # nothing of the calling boot server, and its cluster is not in the new srv
  [ -z "$(grep -rIlF calling-boot-server-fixture "$STATE/srv" "$STATE/hps-system" || true)" ]
  [ ! -e "$STATE/srv/hps-config/clusters/lab" ]
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  [ "$(cat "$STATE/hps-system/.hps-cnh-tarball-sha256")" == "$SHA" ]
  [ "$(sed -n 's/^new_cluster=//p' "$STATE/ips-seed.meta")" == bsltest ]
  [ -z "$(sed -n 's/^generation=//p' "$STATE/ips-seed.meta")" ]
  [ ! -e "$STATE/srv.new" ] && [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
  # the replica is untouched
  [ "$(cat "$STATE/replica/gen-40/hps-config/GENERATION")" == 40 ]
}

@test "the layout hps-ips-launch accepts is made" {
  mkdir -p "$TEST_DIR/root/var/lib/hps-ips" "$TEST_DIR/pbin"
  printf 'IMAGE=hps-ips:1\nIFACE=br-test\nADDRESS=10.77.0.1/24\n' > "$TEST_DIR/root/var/lib/hps-ips/ips.env"
  printf '#!/bin/bash\necho "ip $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/ip"
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/iptables"
  printf '#!/bin/bash\necho "podman $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/podman"
  chmod +x "$TEST_DIR/bin/ip" "$TEST_DIR/bin/iptables" "$TEST_DIR/bin/podman"
  : > "$TEST_DIR/calls"
  HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 3 ]
  run newc --apply
  [ "$status" -eq 0 ]
  rm -rf "$TEST_DIR/root/var/lib/hps-ips"
  ln -s "$STATE" "$TEST_DIR/root/var/lib/hps-ips"
  printf 'IMAGE=hps-ips:1\nIFACE=br-test\nADDRESS=10.77.0.1/24\n' > "$STATE/ips.env"
  HPS_CNH_ROOT="$TEST_DIR/root" run bash "$LAUNCH" start
  [ "$status" -eq 0 ]
  grep -q "podman run --name hps-ips .*--volume $TEST_DIR/root/var/lib/hps-ips/srv:/srv --volume $TEST_DIR/root/var/lib/hps-ips/hps-system:/srv/hps-system" "$TEST_DIR/calls"
}

@test "an existing srv is refused; --replace keeps it as srv.prev, and hps-system as hps-system.prev" {
  run newc --apply
  [ "$status" -eq 0 ]
  printf 'local change\n' > "$STATE/srv/hps-config/marker"
  refused "$STATE/srv exists: --replace" newc --apply
  [ -f "$STATE/srv/hps-config/marker" ]
  run newc --replace --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"srv=replaced"* ]]
  [ "$(cat "$STATE/srv.prev/hps-config/marker")" == "local change" ]
  [ ! -e "$STATE/srv/hps-config/marker" ]
  [ -x "$STATE/hps-system.prev/scripts/run-hps.sh" ]
  [ "$(jq -r . "$STATE/srv/hps-config/system.db/ACTIVE_CLUSTER.json")" == bsltest ]
  # a third one keeps one generation only
  printf 'second\n' > "$STATE/srv/hps-config/marker"
  run newc --replace --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/srv.prev/hps-config/marker")" == second ]
}

@test "--replace over a srv seeded from a replica keeps that srv as srv.prev" {
  mkdir -p "$STATE/srv/hps-config/clusters/lab"
  printf 'calling-boot-server-fixture\n' > "$STATE/srv/hps-config/clusters/lab/note"
  refused "$STATE/srv exists" newc --apply
  run newc --replace --apply
  [ "$status" -eq 0 ]
  [ -f "$STATE/srv.prev/hps-config/clusters/lab/note" ]
  [ -z "$(grep -rIlF calling-boot-server-fixture "$STATE/srv" || true)" ]
}

@test "--replace keeps srv/hps-resources: moved into the new srv, never copied, and srv.prev has none" {
  run newc --apply
  [ "$status" -eq 0 ]
  mkdir -p "$STATE/srv/hps-resources/nixos/p1"
  printf 'big\n' > "$STATE/srv/hps-resources/nixos/p1/bzImage"
  ln -s p1 "$STATE/srv/hps-resources/nixos/cur"
  ino=$(stat -c %i "$STATE/srv/hps-resources/nixos/p1/bzImage")
  run newc --replace
  [ "$status" -eq 0 ]
  [[ "$output" == *"srv/hps-resources there is moved into the new srv (renamed, never copied): srv.prev then has none"* ]]
  [ -f "$STATE/srv/hps-resources/nixos/p1/bzImage" ]
  run newc --replace --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/srv/hps-resources/nixos/p1/bzImage")" == big ]
  [ "$(stat -c %i "$STATE/srv/hps-resources/nixos/p1/bzImage")" == "$ino" ]
  [ -L "$STATE/srv/hps-resources/nixos/cur" ] && [ "$(readlink "$STATE/srv/hps-resources/nixos/cur")" == p1 ]
  [ ! -e "$STATE/srv.prev/hps-resources" ]
  [ -d "$STATE/srv.prev/hps-config" ]
  [ "$(find "$STATE" -name bzImage | wc -l)" -eq 1 ]
  [ "$(jq -r . "$STATE/srv/hps-config/system.db/ACTIVE_CLUSTER.json")" == bsltest ]
}

@test "refused: the container is running; the state volume is not mounted; too little room" {
  touch "$TEST_DIR/running"
  refused "hps-ips.service is running" newc --apply
  rm -f "$TEST_DIR/running"
  HPS_IPSCMD_STATE_MOUNTED=0 refused "the state volume is not mounted" newc --apply
  echo 20000000 > "$TEST_DIR/avail"
  refused "the state volume has 19 MiB free and the seed needs" newc --apply
}

@test "refused: a name equal to the cluster of the calling boot server, in any case; a name that is no DNS label" {
  refused "the name of the cluster of the boot server that makes this call" bash "$S" --new-cluster lab --own-cluster lab --dhcp-range 10.77.0.100-10.77.0.199 \
    --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE" --apply
  refused "the name of the cluster of the boot server that makes this call" bash "$S" --new-cluster LAB --own-cluster lab --dhcp-range 10.77.0.100-10.77.0.199 \
    --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
  refused "is not a DNS label" bash "$S" --new-cluster "-x" --own-cluster lab --dhcp-range 10.77.0.100-10.77.0.199 \
    --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
  refused "is not a DNS label" bash "$S" --new-cluster "a--b" --own-cluster lab --dhcp-range 10.77.0.100-10.77.0.199 \
    --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
}

@test "refused: an address inside a network of the calling boot server's cluster, unless the host has a bridge of its own" {
  # no IPS_BRIDGE: the container is on the boot bridge, the lab's segment
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_CONTAINER_ADDRESS=192.0.2.77/24' > "$TEST_DIR/persist/bootstrap.conf"
  refused "inside 192.0.2.0/24, a network of the cluster of the boot server that makes this call" newc --iface br-prov --dhcp-range 192.0.2.150-192.0.2.199
  # the same on a network_layout subnet
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_CONTAINER_ADDRESS=198.51.100.9/24' > "$TEST_DIR/persist/bootstrap.conf"
  refused "inside 198.51.100.0/24" newc --iface br-prov --dhcp-range 198.51.100.100-198.51.100.199
  # an address outside every network is accepted on the boot bridge
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_CONTAINER_ADDRESS=10.77.0.1/24' > "$TEST_DIR/persist/bootstrap.conf"
  run newc --iface br-prov --dhcp-range 10.77.0.100-10.77.0.199
  [ "$status" -eq 0 ]
  # with a bridge of its own the same address in a network of the other cluster is allowed (nothing else is on that bridge)
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_BRIDGE=br-test' 'IPS_CONTAINER_ADDRESS=192.0.2.77/24' > "$TEST_DIR/persist/bootstrap.conf"
  run newc --dhcp-range 192.0.2.150-192.0.2.199
  [ "$status" -eq 0 ]
  [[ "$output" == *"a bridge of its own"* ]]
  # IPS_BRIDGE named the same as the boot bridge is not a bridge of its own
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_BRIDGE=br-prov' 'IPS_CONTAINER_ADDRESS=192.0.2.77/24' > "$TEST_DIR/persist/bootstrap.conf"
  refused "inside 192.0.2.0/24" newc --dhcp-range 192.0.2.150-192.0.2.199
}

@test "refused: settings that are missing, each named" {
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' > "$TEST_DIR/persist/bootstrap.conf"
  refused "missing: --iface (IPS_BRIDGE is not set on this host), --address (IPS_CONTAINER_ADDRESS is not set on this host), --dhcp-range" \
    bash "$S" --new-cluster bsltest --own-cluster lab --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'HOST_ADDRESS=192.0.2.10/24' 'BOOT_BRIDGE=br-prov' 'IPS_BRIDGE=br-test' 'IPS_CONTAINER_ADDRESS=10.77.0.1/24' > "$TEST_DIR/persist/bootstrap.conf"
  refused "missing: --dhcp-range" bash "$S" --new-cluster bsltest --own-cluster lab --system-url "$URL" --system-sha256 "$SHA" --system-size "$SIZE"
  refused "a new cluster is made by scripts/cluster-bootstrap.sh of the published hps-system tarball and none is given" bash "$S" --new-cluster bsltest --dhcp-range 10.77.0.100-10.77.0.199
}

@test "refused: an interface or address that is not the container's, and settings that do not fit" {
  refused "--iface br-other is not the bridge the container is put on (br-test" newc --iface br-other
  refused "--address 10.77.0.9/24 is not the container's address 10.77.0.1/24" newc --address 10.77.0.9/24
  refused "--dhcp-range 10.88.0.100-10.88.0.199 is not inside the cluster network 10.77.0.0/24" newc --dhcp-range 10.88.0.100-10.88.0.199
  refused "--dhcp-range 10.77.0.1-10.77.0.199 contains the address of the boot server" newc --dhcp-range 10.77.0.1-10.77.0.199
  refused "--dhcp-range 10.77.0.199-10.77.0.100: the first address is after the last" newc --dhcp-range 10.77.0.199-10.77.0.100
  refused "--dhcp-range is <first>-<last>" newc --dhcp-range 10.77.0.300-10.77.0.400
  refused "no default static range" newc --dhcp-range 10.77.0.5-10.77.0.9
  refused "--domain is a DNS domain" newc --domain "bad domain"
  refused "--static-range is <first>-<last>" newc --static-range nonsense
}

@test "a tarball that does not match, or is not published, refuses before anything is written" {
  refused "the tarball has sha256" bash "$S" --new-cluster bsltest --own-cluster lab --dhcp-range 10.77.0.100-10.77.0.199 \
    --system-url "$URL" --system-sha256 "$(printf 'b%.0s' {1..64})" --system-size "$SIZE" --apply
}

@test "cluster-bootstrap.sh refusing the settings leaves srv, hps-system and the record as they were" {
  run newc --apply
  [ "$status" -eq 0 ]
  before=$(snap)
  run newc --replace --static-range 10.77.0.150-10.77.0.160 --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"overlaps --dhcp-range"* ]]
  [[ "$output" == *"scripts/cluster-bootstrap.sh failed; nothing was changed"* ]]
  [ "$before" == "$(snap)" ]
  [ ! -e "$STATE/srv.prev" ]
  [ ! -e "$STATE/srv.new" ] && [ ! -e "$STATE/hps-system.new" ] && [ ! -e "$STATE/.ips-seed" ]
}

@test "the script never writes the host's resolv.conf: cluster-bootstrap.sh is given a file of the work directory" {
  grep -q 'HPS_RESOLV_CONF="\$WORK/resolv.conf"' "$S"
}

@test "options of a new cluster without --new-cluster, and --from-replica with it, are usage errors" {
  run bash "$S" --from-replica --ips-generation 40 --dhcp-range 10.77.0.100-10.77.0.199
  [ "$status" -eq 2 ]
  run bash "$S" --from-replica --ips-generation 40 --new-cluster x
  [ "$status" -eq 2 ]
  run bash "$S" --iface br-test
  [ "$status" -eq 2 ]
}

@test "disk-show says seed: new cluster NAME, and a replica seed still says seed generation" {
  export HPS_DISKSHOW_NO_ROOT_CHECK=1 HPS_DISKSHOW_PERSIST="$TEST_DIR/persist" HPS_DISKSHOW_STATE="$STATE" HPS_DISKSHOW_MNT="$TEST_DIR/dsmnt"
  export HPS_DISKSHOW_CMDLINE="$TEST_DIR/cmdline" HPS_DISKSHOW_EFI_DIR="$TEST_DIR/noefi" HPS_DISKSHOW_MDSTAT="$TEST_DIR/mdstat"
  : > "$TEST_DIR/cmdline"
  : > "$TEST_DIR/mdstat"
  printf '#!/bin/bash\ncase $1 in -q) [[ $2 == "%s" || $2 == "%s" ]] ;; *) exit 1 ;; esac\n' "$TEST_DIR/persist" "$STATE" > "$TEST_DIR/bin/mountpoint"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/lsblk"
  chmod +x "$TEST_DIR/bin/mountpoint" "$TEST_DIR/bin/lsblk"
  run newc --apply
  [ "$status" -eq 0 ]
  run bash "$DS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"srv: present"* ]]
  [[ "$output" == *"seed: new cluster bsltest"* ]]
  [[ "$output" != *"seed generation"* ]]
  # a record of a replica seed keeps its form
  printf 'generation=40\nboot_server_generation=41\nhps_system_sha256=%s\nseeded=2026-12-08T00:00:00Z\n' "$SHA" > "$STATE/ips-seed.meta"
  run bash "$DS"
  [[ "$output" == *"seed generation: 40"* ]]
  [[ "$output" != *"new cluster"* ]]
}
