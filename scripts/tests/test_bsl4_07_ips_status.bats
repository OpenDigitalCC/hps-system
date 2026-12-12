#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): bootstrap/scripts/ips-status, the read-only node script behind `hps-bootstrap ips-status HOST`. It
# says what the boot server container is and what it listens on and talks to, so that the isolation of a test container can be read
# through the agent: the unit and container state, ips.env's bridge and address, every listening socket marked as bound to the
# container address, loopback, a wildcard (the line starts with WILDCARD) or another address, the established connections by the /24
# of the peer, and the bridge's ports. ss, podman and systemctl are shims, with fixture output.

load bsl2_helpers

CID=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/ips-status"
  STATE="$TEST_DIR/state"
  mkdir -p "$STATE" "$TEST_DIR/net/br-ips/brif" "$TEST_DIR/cg/machine.slice/libpod-$CID.scope/container/payload" "$TEST_DIR/cg/system.slice"
  touch "$TEST_DIR/net/br-ips/brif/vnet1" "$TEST_DIR/net/br-ips/brif/vnet2"
  printf '100\n101\n' > "$TEST_DIR/cg/machine.slice/libpod-$CID.scope/cgroup.procs"
  printf '102\n' > "$TEST_DIR/cg/machine.slice/libpod-$CID.scope/container/payload/cgroup.procs"
  printf '500\n600\n' > "$TEST_DIR/cg/system.slice/cgroup.procs"
  printf '%s\n' 'IPS_ADDRESS=192.0.2.5' 'STATE_MOUNT=/var/lib/hps-ips' > "$TEST_DIR/persist/bootstrap.conf"
  # ips.env also holds the image name: the script reads two keys of it and prints neither the image nor anything else
  printf 'IMAGE=secret-looking-image:1\nIFACE=br-ips\nADDRESS=10.9.0.5/24\n' > "$STATE/ips.env"
  : > "$TEST_DIR/storage.conf"
  # the store is in use (root's podman has opened it since the boot: bootstrap-ips-prepare or bootstrap-ips-load wrote the mark beside the conf)
  : > "$TEST_DIR/ips-store-used"
  export HPS_IPS_DIR="$STATE" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/storage.conf"
  export HPS_IPSSTATUS_SS="$TEST_DIR/bin/ss" HPS_IPSSTATUS_PODMAN="$TEST_DIR/bin/podman" HPS_IPSSTATUS_SYSTEMCTL="$TEST_DIR/bin/systemctl"
  export HPS_IPSSTATUS_CGROUP="$TEST_DIR/cg" HPS_IPSSTATUS_NET="$TEST_DIR/net"
  export HPS_IPSSTATUS_LOGFWD="$TEST_DIR/log-forward.status"
  cat > "$TEST_DIR/bin/ss" << 'EOF'
#!/bin/bash
case "$*" in
  "-H -lntup")
    cat << 'OUT'
tcp   LISTEN 0 4096 10.9.0.5:80 0.0.0.0:* users:(("lighttpd",pid=100,fd=6))
udp   UNCONN 0 0 0.0.0.0:67 0.0.0.0:* users:(("dnsmasq",pid=101,fd=4))
tcp   LISTEN 0 128 127.0.0.1:631 0.0.0.0:* users:(("cupsd",pid=500,fd=7))
tcp   LISTEN 0 128 [::]:22 [::]:* users:(("sshd",pid=600,fd=3))
tcp   LISTEN 0 128 192.0.2.10:9100 0.0.0.0:* users:(("node_exporter",pid=700,fd=3))
udp   UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=800,fd=13))
tcp   LISTEN 0 128 *:8080 *:* users:(("java",pid=102,fd=9))
tcp   LISTEN 0 128 [::1]:25 [::]:*
udp   UNCONN 0 0 0.0.0.0%br-test:67 0.0.0.0:* users:(("dnsmasq",pid=101,fd=5))
OUT
    ;;
  "-H -tn state established")
    cat << 'OUT'
0 0 10.9.0.5:80 10.9.0.77:51000
0 0 10.9.0.5:80 10.9.0.78:51001
0 0 192.0.2.10:22 192.0.2.99:40000
0 0 10.9.0.5:443 [::ffff:203.0.113.4]:55555
0 0 [fd00::1]:80 [fd00::2]:5000
OUT
    ;;
esac
EOF
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $* | CSC=${CONTAINERS_STORAGE_CONF:-unset}" >> "$TEST_DIR/calls"
[[ $1 == inspect && -z ${SHIM_NO_CONTAINER:-} ]] && echo "running $CID"
[[ -z ${SHIM_NO_CONTAINER:-} ]]
EOF
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
case $1 in
  is-active) if [[ -n ${SHIM_LF_ABSENT:-} && "$*" == *hps-log-forward* ]]; then echo inactive; exit 3; fi; echo active ;;
  show) if [[ -n ${SHIM_LF_ABSENT:-} && "$*" == *LoadState* ]]; then echo not-found; elif [[ "$*" == *ActiveEnterTimestamp* ]]; then cat "$TEST_DIR/enter" 2> /dev/null || true; else echo 0; fi ;;
esac
EOF
  chmod +x "$TEST_DIR/bin/ss" "$TEST_DIR/bin/podman" "$TEST_DIR/bin/systemctl"
  export CID
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

@test "the float group: the unit, the role and the peers heard, from the table of the float daemon" {
  export HPS_FLOAT_TABLE="$TEST_DIR/float.json"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"float: unit hps-ips-float.service active"* ]]
  [[ "$output" == *"float: role not known"* ]]
  [[ "$output" == *"float: peers 0"* ]]
  now=$(date +%s)
  cat > "$HPS_FLOAT_TABLE" << JSON
{"updated":$now,"interval":2,"role":"warm","generation":40,"ready":"yes","rank":200,"host":"hostB","cluster":"lab","key":"yes",
 "dropped":{"mac":1,"cluster":0,"sequence":2,"malformed":0},
 "peers":[{"host":"hostA","role":"active","generation":41,"rank":100,"ready":"yes","seq":9,"boot_id":"ab12","heard":$((now - 3))}]}
JSON
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"float: role warm"* ]]
  [[ "$output" == *"float: generation 40   ready yes   rank 200"* ]]
  [[ "$output" == *"float: host hostB   cluster lab   key yes"* ]]
  [[ "$output" == *"float: dropped mac 1 cluster 0 sequence 2 malformed 0"* ]]
  [[ "$output" == *"float: peers 1"* ]]
  [[ "$output" == *"float: peer hostA role active generation 41 rank 100 ready yes seq 9 age "* ]]
}

@test "the float group: the switch, the hold, the last decision with its reason and the last election" {
  export HPS_FLOAT_TABLE="$TEST_DIR/float.json"
  now=$(date +%s)
  cat > "$HPS_FLOAT_TABLE" << JSON
{"updated":$now,"interval":2,"role":"held","generation":40,"ready":"yes","rank":200,"host":"hostB","cluster":"lab","key":"yes",
 "switch":"on","held":"yes","decision":{"action":"held","reason":"hold-mark","at":$((now - 4))},
 "election":{"winner":"hostC","candidates":["hostC","hostB"],"at":$((now - 30))},
 "dropped":{"mac":0,"cluster":0,"sequence":0,"malformed":0},"peers":[]}
JSON
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"float: switch on   hold yes"* ]]
  [[ "$output" == *"float: decision held (hold-mark) "*"s ago"* ]]
  [[ "$output" == *"float: election winner hostC candidates hostC,hostB "*"s ago"* ]]
  printf '{"updated":%s,"interval":2,"role":"warm","peers":[]}\n' "$now" > "$HPS_FLOAT_TABLE"
  run bash "$S"
  [[ "$output" == *"float: switch off   hold no"* ]]
  [[ "$output" == *"float: decision none yet"* ]]
  [[ "$output" == *"float: election none yet"* ]]
}

@test "the unit, the container, the bridge and address of ips.env and the bridge's ports" {
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"unit: hps-ips.service active restarts 0"* ]]
  [[ "$output" == *"container: running"* ]]
  [[ "$output" == *"state volume: mounted at $STATE"* ]]
  [[ "$output" == *"bridge: br-ips   address: 10.9.0.5/24"* ]]
  [[ "$output" == *"bridge ports: vnet1 vnet2"* ]]
  # podman is asked through the unit's storage.conf
  [ "$(grep -c '^podman' "$TEST_DIR/calls")" -ge 1 ]
  ! grep '^podman' "$TEST_DIR/calls" | grep -qv "| CSC=$TEST_DIR/storage.conf\$"
}

@test "every listening socket is classed: container address, loopback, wildcard (WILDCARD first on the line), another address" {
  run bash "$S"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" > "$TEST_DIR/out"
  grep -qx 'CONTAINER-ADDRESS tcp 10.9.0.5 80 lighttpd container' "$TEST_DIR/out"
  grep -qx 'WILDCARD udp 0.0.0.0 67 dnsmasq container' "$TEST_DIR/out"
  grep -qx 'LOOPBACK tcp 127.0.0.1 631 cupsd host' "$TEST_DIR/out"
  grep -qx 'WILDCARD tcp \[::\] 22 sshd host' "$TEST_DIR/out"
  grep -qx 'OTHER-ADDRESS tcp 192.0.2.10 9100 node_exporter host' "$TEST_DIR/out"
  grep -qx 'LOOPBACK udp 127.0.0.53%lo 53 systemd-resolve host' "$TEST_DIR/out"
  # a process in a sub-cgroup of the container's scope is the container's; a socket with no process name has a dash
  grep -qx 'WILDCARD tcp \* 8080 java container' "$TEST_DIR/out"
  grep -qx 'LOOPBACK tcp \[::1\] 25 - host' "$TEST_DIR/out"
  # a job greps for the word at the line start: exactly the three wildcard listeners (IPv4, IPv6 and the star form)
  [ "$(grep -c '^WILDCARD' "$TEST_DIR/out")" -eq 3 ]
  [ "$(grep -c 'WILDCARD' "$TEST_DIR/out")" -eq 3 ]
}

@test "a wildcard socket bound to a device is DEVICE-BOUND, not WILDCARD" {
  run bash "$S"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" > "$TEST_DIR/out"
  grep -qx 'DEVICE-BOUND udp 0.0.0.0%br-test 67 dnsmasq container' "$TEST_DIR/out"
  ! grep -q '^WILDCARD udp 0.0.0.0%br-test' "$TEST_DIR/out"
  # the same socket with no device stays WILDCARD
  grep -qx 'WILDCARD udp 0.0.0.0 67 dnsmasq container' "$TEST_DIR/out"
  [ "$(grep -c '^DEVICE-BOUND' "$TEST_DIR/out")" -eq 1 ]
}

@test "the code the container runs is printed from the seed record, and said when there is none" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"code: not known (no ips-seed.meta"* ]]
  printf 'hps_system_sha256=%s\nseeded=2026-12-04T10:00:00Z\n' "$(printf 'a%.0s' {1..64})" > "$STATE/ips-seed.meta"
  run bash "$S"
  [[ "$output" == *"code: aaaaaaaaaaaaaaaa since 2026-12-04T10:00:00Z"* ]]
  printf 'hps_system_sha256=%s\nseeded=2026-12-04T10:00:00Z\ncode_sha256=%s\ncode_at=2026-12-08T09:00:00Z\n' "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" > "$STATE/ips-seed.meta"
  run bash "$S"
  [[ "$output" == *"code: bbbbbbbbbbbbbbbb since 2026-12-08T09:00:00Z"* ]]
  [[ "$output" != *"aaaaaaaa"* ]]
}

@test "code: staged when the carry mark is not older than the start of the unit, in use when the unit started after it, nothing with no mark" {
  printf 'hps_system_sha256=%s\nseeded=2026-12-04T10:00:00Z\n' "$(printf 'a%.0s' {1..64})" > "$STATE/ips-seed.meta"
  printf 'Thu 2026-12-10 08:00:00 UTC\n' > "$TEST_DIR/enter"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" != *"code: staged"* && "$output" != *"the container runs the code on the volume"* ]]
  printf '%s\n' "$(date -u -d '2026-12-10 09:00:00 UTC' +%s)" > "$STATE/hps-system.carried"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"code: staged, the container still runs the code it started with at Thu 2026-12-10 08:00:00 UTC; it takes the new code at the next start of hps-ips.service"* ]]
  [ "$(grep -c '^code: ' <<< "$output")" -eq 2 ]
  [[ "$(sed -n '/^code: /{p;q}' <<< "$output")" == "code: aaaaaaaaaaaaaaaa since 2026-12-04T10:00:00Z" ]]
  printf 'Thu 2026-12-10 09:30:00 UTC\n' > "$TEST_DIR/enter"
  run bash "$S"
  [[ "$output" == *"code: the container runs the code on the volume (started at Thu 2026-12-10 09:30:00 UTC)"* ]]
  [[ "$output" != *"code: staged"* ]]
  rm "$TEST_DIR/enter"
  run bash "$S"
  [[ "$output" != *"code: staged"* && "$output" != *"the container runs the code on the volume"* ]]
}

@test "established connections are counted by the /24 of the peer: no peer port, no local address, no payload" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"remote 10.9.0.0/24 2"* ]]
  [[ "$output" == *"remote 192.0.2.0/24 1"* ]]
  [[ "$output" == *"remote 203.0.113.0/24 1"* ]]
  [[ "$output" == *"remote ipv6 1"* ]]
  for s in 51000 51001 40000 55555 5000 10.9.0.77 192.0.2.99 203.0.113.4 fd00; do
    [[ "$output" != *"$s"* ]] || { echo "the output holds $s"; return 1; }
  done
}

@test "no key material, environment, command line, image name or pid is printed" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" != *"secret-looking-image"* ]]
  [[ "$output" != *"pid="* ]]
  [[ "$output" != *"users:"* ]]
  [[ "$output" != *"fd="* ]]
}

@test "no container, no storage.conf and a state volume that is not mounted are each said, and the script still answers" {
  SHIM_NO_CONTAINER=1 run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"container: none"* ]]
  # the container's sockets are then the host's
  [[ "$output" == *"lighttpd host"* ]]
  rm -f "$TEST_DIR/storage.conf"
  : > "$TEST_DIR/calls"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"container: not known (no storage configuration"* ]]
  [ ! -s "$TEST_DIR/calls" ]
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state volume: not mounted at $STATE"* ]]
  [[ "$output" == *"bridge: none   address: none"* ]]
  [[ "$output" == *"bridge ports: not known"* ]]
}

@test "a mounted volume whose container store was never used: podman is not called once, the line says so, the rest is answered" {
  rm -f "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\nexit 3\n' > "$TEST_DIR/bin/unit-inactive"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/unit-active"
  chmod +x "$TEST_DIR/bin/unit-inactive" "$TEST_DIR/bin/unit-active"
  export HPS_IPS_SYSTEMCTL="$TEST_DIR/bin/unit-inactive"
  : > "$TEST_DIR/calls"
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$TEST_DIR/ips-store-used" ]
  [[ "$output" == *"container: not known (the container store has not been used yet since the boot)"* ]]
  [[ "$output" == *"state volume: mounted at $STATE"* ]]
  [[ "$output" == *"bridge: br-ips   address: 10.9.0.5/24"* ]]
  [ ! -s "$TEST_DIR/calls" ]
  # the mark appears: the same call asks podman, as before
  : > "$TEST_DIR/ips-store-used"
  run bash "$S"
  [[ "$output" == *"container: running"* ]]
  [ "$(grep -c '^podman' "$TEST_DIR/calls")" -ge 1 ]
}

@test "no mark but hps-ips.service active (a unit started by an older prepare): podman is asked as before, and the mark is written" {
  rm -f "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/unit-active"
  chmod +x "$TEST_DIR/bin/unit-active"
  HPS_IPS_SYSTEMCTL="$TEST_DIR/bin/unit-active" run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"container: running"* ]]
  [ "$(grep -c '^podman' "$TEST_DIR/calls")" -ge 1 ]
  [ -f "$TEST_DIR/ips-store-used" ]
}

@test "a bridge that does not exist is said; a bad STATE_MOUNT is refused" {
  rm -rf "$TEST_DIR/net/br-ips"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bridge ports: the bridge br-ips does not exist"* ]]
  unset HPS_IPS_DIR
  printf 'STATE_MOUNT=/var/../x\n' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S"
  [ "$status" -eq 3 ]
  [[ "$output" == *"STATE_MOUNT is an absolute path"* ]]
}

@test "ips-status is in the allowlist with the bootstrap profile and no input" {
  grep -qx 'ips-status profile=bootstrap' "$ROOT/bootstrap/allowlist"
  [ -x "$S" ]
}

# the layer's log forwarder (real-host fixes, 9 December 2026): the state of hps-log-forward.service and what its sender last wrote, so that a
# forwarder that sends nothing can be told from one that does without a shell on the host
@test "the log forwarder: the unit's state, its targets, lines sent and dropped, the last error" {
  now=$(date +%s)
  printf '%s\n' 'schema=hps-log-forward-status/1' "updated=$now" 'pid=77' 'sent=120' 'dropped=7' 'last_error=10.100.1.5:514 Connection refused at Wed Dec  9 20:50:00 2026' \
    'target=10.77.0.1 port=514 role=container state=up sent=120 dropped=0' \
    'target=10.100.1.5 port=514 role=outer state=down sent=0 dropped=7' > "$TEST_DIR/log-forward.status"
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"log-forward: unit hps-log-forward.service active"* ]]
  [[ "$output" == *"log-forward: targets 10.77.0.1:514 container up sent 120 dropped 0; 10.100.1.5:514 outer down sent 0 dropped 7"* ]]
  [[ "$output" == *"log-forward: lines sent 120 dropped 7"* ]]
  [[ "$output" == *"log-forward: last error 10.100.1.5:514 Connection refused at Wed Dec  9 20:50:00 2026"* ]]
  [[ "$output" == *"log-forward: status written "*" s ago"* ]]
}

@test "the log forwarder: a unit that is not there is absent, and no status file is said" {
  SHIM_LF_ABSENT=1 run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"log-forward: unit hps-log-forward.service absent"* ]]
  [[ "$output" == *"log-forward: status file not written"* ]]
}

@test "the log forwarder: only fields of the known shapes are printed" {
  printf '%s\n' 'sent=abc' 'dropped=1;rm' 'target=evil port=1 role=x state=up sent=1 dropped=1' $'last_error=ok\001bad' > "$TEST_DIR/log-forward.status"
  run bash "$S"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"log-forward: targets none"* ]]
  [[ "$output" == *"log-forward: lines sent 0 dropped 0"* ]]
  # the injected value "1;rm" is not printed (the float group has a word with "rm" in it: malformed)
  [[ "$output" != *"1;rm"* ]]
}
