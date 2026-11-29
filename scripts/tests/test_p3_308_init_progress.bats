#!/usr/bin/env bats
#
# The init hook's early progress (node-manager/bundle/init, docs/BUNDLE.md "Boot
# progress"): each step tells the IPS when it starts and ends, the network is reported
# once at the start, a failed step carries the last lines it wrote (cut, size-capped,
# anything that looks like a secret withheld), and none of it can fail, slow or stop
# the boot when the IPS does not answer. curl is a shim that records what it is sent.
setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-308.XXXXXX")"
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TEST_DIR ROOT
  export AGENT_V1=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-ctrl-exec-agent-0.14.7
  export AGENT_V2=/nix/store/cccccccccccccccccccccccccccccccc-ctrl-exec-agent-0.14.8
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_ROOT="$TEST_DIR/root"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  export HPS_NIX_PROFILE="$TEST_DIR/profile"
  export HPS_SYSTEMD_DIR="$TEST_DIR/systemd"
  export HPS_PATH_EXTRA="$TEST_DIR/bin"
  export HPS_SYS_NET="$TEST_DIR/sysnet"
  mkdir -p "$HPS_SYS_NET"
  export HPS_FETCH_RETRY=0
  export HPS_SYSTEMD_RUN="$TEST_DIR/bin/systemd-run"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/serve" "$TEST_DIR/home/sysadmin" "$HPS_ROOT/etc/ssh" "$HPS_NIX_PROFILE"
  echo "BOOT_IMAGE=bzImage console=ttyS0 hps.ips=10.9.9.9 hps.mac=aa:bb:cc:dd:ee:ff hps.os=x86_64:nixos:26.05 hps.profile=STARTER hps.domain=lab.test systemd.run=\"/bin/sh -c 'curl hps.ips=6.6.6.6'\"" > "$HPS_CMDLINE"
  printf '# the starter\nPermitRootLogin yes\nPasswordAuthentication yes\nUsePAM yes\n' > "$HPS_ROOT/etc/ssh/sshd_config"
  shims
  node_bundle() {
    source "$ROOT/lib/functions.d/node-bundle-functions.sh"
    hps_log() { :; }
    node_bundle_tar "$ROOT"
  }
  node_bundle > "$TEST_DIR/serve/bundle.tgz"
  # the agent tarball the IPS serves, in miniature
  # the agent package (a local package): a directory standing in for its store path
  export HPS_AGENT_FS="$TEST_DIR/agentpkg"
  mkdir -p "$HPS_AGENT_FS/bin"
  printf '#!/bin/sh\necho "ctrl-exec-agent 0.14.7"\n' > "$HPS_AGENT_FS/bin/ctrl-exec-agent"
  printf '#!/bin/sh\n' > "$HPS_AGENT_FS/bin/ctrl-exec-executor"
  chmod +x "$HPS_AGENT_FS"/bin/*
  echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBvZkQ9mXfJq0mG2yQ3nqYk0n1b2c3d4e5f6g7h8i9j0 admin@site' > "$TEST_DIR/serve/keys"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 > "$TEST_DIR/serve/packages"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# shims: stand-ins for what init calls on a node. Each logs "name args" to $CALLS.
shims() {
  local b="$TEST_DIR/bin" s
  cat > "$b/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$CALLS"
case "$*" in
  *cmd=host_init_progress*)
    body=""; prev=""
    for a in "$@"; do [[ "$prev" == --data-binary ]] && body="$a"; prev="$a"; done
    mkdir -p "$TEST_DIR/progress"
    n="$(ls "$TEST_DIR/progress" | wc -l)"
    printf '%s\n' "$body" > "$TEST_DIR/progress/$(printf '%03d' $((n + 1))).json"
    [[ -z "${PROGRESS_HANG:-}" ]] || exec sleep "$PROGRESS_HANG"
    [[ -z "${PROGRESS_FAIL:-}" ]] || { printf 000; exit 7; }
    [[ -z "${PROGRESS_FAIL_FIRST:-}" ]] || (( n + 1 > PROGRESS_FAIL_FIRST )) || { printf 000; exit 7; }
    printf 200
    exit 0 ;;
esac
out=""; url=""; prev=""
for a in "$@"; do
  [[ "$prev" == -o ]] && out="$a"
  prev="$a"
  case "$a" in http://*) url="$a" ;; esac
done
emit() { if [[ -n "$out" ]]; then cp "$1" "$out"; else cat "$1"; fi; }
case "$url" in
  *cmd=node_bundle) [[ -f "$TEST_DIR/serve/bundle.tgz" && -z "${FAIL_BUNDLE:-}" ]] || exit 22; emit "$TEST_DIR/serve/bundle.tgz" ;;
  *cmd=node_sysadmin_keys) [[ -f "$TEST_DIR/serve/keys" ]] || exit 22; emit "$TEST_DIR/serve/keys" ;;
  *cmd=node_packages) [[ -f "$TEST_DIR/serve/packages" ]] || exit 22; emit "$TEST_DIR/serve/packages" ;;
  *.narinfo) if [[ -f "$TEST_DIR/serve/signed" ]]; then printf 'StorePath: x\nSig: cache.nixos.org-1:abc\n'; else printf 'StorePath: x\n'; fi ;;
  *get_remote_functions) exit 22 ;;
  *cmd=log_message*) exit 0 ;;
  *cmd=host_init_result*) printf 200; exit 0 ;;
  *) echo "unexpected url $url" >&2; exit 22 ;;
esac
EOF
  cat > "$b/id" <<'EOF'
#!/bin/bash
case "$*" in
  "-gn "*) echo users ;;
  [a-z]*) [[ -e "$TEST_DIR/user-$1" ]] || exit 1; echo "uid=1001($1)" ;;
  *) /usr/bin/id "$@" ;;
esac
EOF
  cat > "$b/getent" <<'EOF'
#!/bin/bash
echo "sysadmin:x:1001:100::$TEST_DIR/home/sysadmin:/bin/bash"
EOF
  cat > "$b/useradd" <<'EOF'
#!/bin/bash
echo "useradd $*" >> "$CALLS"
touch "$TEST_DIR/user-${!#}"
EOF
  cat > "$b/install" <<'EOF'
#!/bin/bash
# the real install without -o/-g (the tests do not run as root)
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac
done
/usr/bin/install "${args[@]}"
EOF
  cat > "$b/hostname" <<'EOS'
#!/bin/bash
if [[ $# -gt 0 ]]; then echo "hostname $*" >> "$CALLS"; printf '%s\n' "$1" > "$TEST_DIR/khost"; else cat "$TEST_DIR/khost" 2> /dev/null || echo nixos; fi
EOS
  # the network, as the first step of init asks about it (net_others_off): one NIC, the boot NIC,
  # no other physical device (HPS_SYS_NET), and no NetworkManager that answers
  printf '#!/bin/bash\n[[ "$*" == "-o link show" ]] && echo "2: enp1s0: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\\    link/ether aa:bb:cc:dd:ee:ff brd ff:ff:ff:ff:ff:ff"\n[[ "$*" == "-o -4 addr show dev enp1s0 scope global" ]] && echo "2: enp1s0    inet 10.9.9.8/24 scope global enp1s0"\nexit 0\n' > "$b/ip"
  printf '#!/bin/bash\nexit 8\n' > "$b/nmcli"
  chmod +x "$b/ip" "$b/nmcli"
  for s in usermod chown chgrp passwd systemctl iptables sshd; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\n[[ "%s" == iptables && "$1" == -C ]] && exit 1\nexit 0\n' "$s" "$s" > "$b/$s"
  done
  cat > "$b/nix" <<'EOF'
#!/bin/bash
echo "nix $*" >> "$CALLS"
if [[ -n "${FAIL_NIX:-}" ]]; then echo "error: cannot open the cache (password=hunter2)" >&2; echo "error: building failed" >&2; exit 1; fi
# record the installed paths in the profile's manifest, as nix profile does
for a in "$@"; do [[ "$a" == /nix/store/* ]] && echo "$a" >> "$HPS_NIX_PROFILE/manifest.json"; done
exit 0
EOF
    cat > "$b/nix-store" <<'EOS'
#!/bin/bash
echo "nix-store $*" >> "$CALLS"
exit 0
EOS
  cat > "$b/systemd-run" <<'EOS'
#!/bin/bash
echo "systemd-run $*" >> "$CALLS"
# the refresh action asks for --wait --pipe: run what it was given
if [[ " $* " == *" --wait "* ]]; then
  while [[ "$1" == --* ]]; do shift; done
  exec "$@"
fi
exit 0
EOS
# the pairing step is its own script with its own tests (test_p1_102): a stand-in here
  cat > "$TEST_DIR/hps-pair-stub" <<'EOF'
#!/bin/bash
echo "hps-pair $*" >> "$CALLS"
exit "${PAIR_RC:-0}"
EOF
  chmod +x "$b"/* "$TEST_DIR/hps-pair-stub"
}

# extract_bundle: the bundle the IPS built, unpacked, with the pairing stub in place
extract_bundle() {
  mkdir -p "$TEST_DIR/bundle"
  tar -xzf "$TEST_DIR/serve/bundle.tgz" -C "$TEST_DIR/bundle"
  cp "$TEST_DIR/hps-pair-stub" "$TEST_DIR/bundle/lib/hps-pair"
}

# progress <n>: the n-th progress body sent
progress() { cat "$TEST_DIR/progress/$(printf '%03d' "$1").json"; }
nprogress() { ls "$TEST_DIR/progress" 2> /dev/null | wc -l; }

@test "progress: the network once first, then a start and an end for each step, in order" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [ "$(progress 1 | jq -r .phase)" = net ]
  [ "$(progress 1 | jq -r '.nics | length')" -eq 1 ]
  [ "$(progress 1 | jq -r '.nics[0]')" = "enp1s0 aa:bb:cc:dd:ee:ff UP no-ipv4" ]
  steps="$(for i in $(seq 2 "$(nprogress)"); do progress "$i" | jq -r '"\(.phase):\(.step)"'; done | tr '\n' ' ')"
  [[ "$steps" == "start:compat end:compat start:clock end:clock start:other NICs note:other NICs note:other NICs note:other NICs note:other NICs end:other NICs start:boot bridge end:boot bridge start:sysadmin end:sysadmin start:packages end:packages start:agent end:agent "* ]]
  [[ "$steps" == *"start:pairing end:pairing start:hostname end:hostname "* ]]
  # every end of a step that went well says rc 0 and carries no tail
  [ "$(for i in $(seq 2 "$(nprogress)"); do progress "$i" | jq -r 'select(.phase == "end") | "\(.rc)/\(.tail)"'; done | sort -u)" = "0/" ]
  [ "$(progress 2 | jq -r .bundle)" = "$(basename "$TEST_DIR/bundle")" ]
}

@test "progress: it is posted to the IPS the node booted from, as JSON, within the timeout and with no retry" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  grep -q 'curl .*-m 4 .*-X POST .*http://10.9.9.9/cgi-bin/boot_manager.sh?cmd=host_init_progress' "$CALLS"
  if grep 'cmd=host_init_progress' "$CALLS" | grep -q -- '--retry'; then false; fi
  grep 'cmd=host_init_progress' "$CALLS" | grep -q -- 'Content-Type: application/json'
}

@test "progress: a step that fails reports rc, seconds and the last lines it wrote; a line that mentions a password is withheld" {
  extract_bundle
  FAIL_NIX=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  last="$(nprogress)"
  # the failure is reported from the EXIT trap, after the other steps' reports
  fail="$(for i in $(seq 1 "$last"); do progress "$i" | jq -c 'select(.phase == "end" and .rc != 0)'; done)"
  [ "$(printf '%s\n' "$fail" | wc -l)" -eq 1 ]
  [ "$(jq -r .step <<< "$fail")" = packages ]
  [ "$(jq -r .rc <<< "$fail")" -ne 0 ]
  tail="$(jq -r .tail <<< "$fail")"
  [[ "$tail" == *"adding the packages failed"* ]]
  [[ "$tail" == *"building failed"* ]]
  [[ "$tail" == *"[line withheld]"* ]]
  [[ "$tail" != *hunter2* ]]
  [ "$(printf '%s' "$tail" | wc -c)" -le 810 ]
  [ "$(printf '%s\n' "$tail" | wc -l)" -le 6 ]
  # and no body anywhere carries the secret
  if cat "$TEST_DIR"/progress/*.json | grep -q hunter2; then false; fi
}

@test "progress: a body is always small" {
  extract_bundle
  FAIL_NIX=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$(cat "$TEST_DIR"/progress/*.json | awk '{ if (length($0) > m) m = length($0) } END { print m }')" -lt 2000 ]
}

@test "progress: an IPS that does not answer the reports changes nothing: init ends as it would, after two tries it stops asking" {
  extract_bundle
  PROGRESS_FAIL=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"done: bundle"* ]]
  [ "$(nprogress)" -eq 2 ]
  grep -q '^hps-pair' "$CALLS"
  # the init result is still sent
  grep -q 'cmd=host_init_result' "$CALLS"
}

@test "progress: a curl that hangs is cut at the timeout, twice at most, and init finishes" {
  extract_bundle
  start=$SECONDS
  HPS_PROGRESS_TIMEOUT=1 PROGRESS_HANG=60 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"done: bundle"* ]]
  [ "$(nprogress)" -eq 2 ]
  [ $((SECONDS - start)) -lt 25 ]
  grep -q '^hps-pair' "$CALLS"
}

@test "progress: bundle-refresh sends none" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  [ "$(nprogress)" -eq 0 ]
}

@test "progress: init's own output is unchanged (it still goes to stderr, lines in order)" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  first="$(printf '%s\n' "$output" | grep -n 'init starts\|mode boot' | head -1 | cut -d: -f1)"
  [ -n "$first" ]
  [[ "$output" == *"[hps-init] done: bundle"* ]]
  # the copy init keeps in RAM has the same lines
  grep -q 'done: bundle' "$HPS_RUN_DIR/init.log"
}

@test "progress: the network lists every NIC but lo, with its state and addresses, sixteen at most" {
  extract_bundle
  {
    echo '#!/bin/bash'
    echo 'case "$*" in'
    echo '  "-o link show")'
    echo '    echo "1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN mode DEFAULT group default qlen 1000\    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00"'
    echo '    echo "2: enp1s0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:ff brd ff:ff:ff:ff:ff:ff"'
    echo '    echo "3: enp2s0: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:01 brd ff:ff:ff:ff:ff:ff"'
    echo '    echo "4: vnet0@if7: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:02 brd ff:ff:ff:ff:ff:ff"'
    echo '    ;;'
    echo '  "-o -4 addr show")'
    echo '    echo "2: enp1s0    inet 10.9.9.50/24 brd 10.9.9.255 scope global dynamic enp1s0\       valid_lft 3600sec"'
    echo '    echo "2: enp1s0    inet 10.9.9.51/24 brd 10.9.9.255 scope global secondary enp1s0\       valid_lft 3600sec"'
    echo '    ;;'
    echo 'esac'
    echo 'exit 0'
  } > "$TEST_DIR/bin/ip"
  chmod +x "$TEST_DIR/bin/ip"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$(progress 1 | jq -r '.nics | join("|")')" = "enp1s0 aa:bb:cc:dd:ee:ff UP 10.9.9.50/24,10.9.9.51/24|enp2s0 aa:bb:cc:dd:ee:01 DOWN no-ipv4|vnet0 aa:bb:cc:dd:ee:02 UP no-ipv4" ]
}

@test "progress: a report that does not get through is said on the console, giving up is said, and the first one that does is followed by 'resumed, N lost'" {
  extract_bundle
  PROGRESS_FAIL_FIRST=3 HPS_PROGRESS_RETRY_EVERY=0 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"boot progress: the report 'net network' did not reach the IPS (1 lost so far)"* ]]
  [[ "$output" == *"boot progress: reporting given up after 2 failures in a row"* ]]
  [[ "$output" == *"boot progress: the IPS answers again; 3 report(s) were lost"* ]]
  # the note itself reached the IPS, right after the first report that got through
  n="$(for i in $(seq 1 "$(nprogress)"); do progress "$i" | jq -r 'select(.phase == "note" and .step == "reports") | .tail'; done)"
  [ "$n" = "resumed, 3 lost" ]
}

@test "progress: while reporting is given up the tries are spaced, and what was skipped is counted as lost" {
  extract_bundle
  PROGRESS_FAIL=1 HPS_PROGRESS_RETRY_EVERY=3600 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [ "$(nprogress)" -eq 2 ]
  [[ "$output" == *"reporting given up after 2 failures in a row; one try every 3600s"* ]]
  read -r fails lost next < "$HPS_RUN_DIR/progress.state"
  [ "$fails" -eq 2 ]
  [ "$lost" -gt 2 ]
}
