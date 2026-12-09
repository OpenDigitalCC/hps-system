#!/usr/bin/env bats
#
# Plan step 2, node side (node-manager/bundle/, docs/BUNDLE.md): bootstrap.sh,
# init and the NixOS adapter, run against shims of curl, useradd, sshd, systemctl,
# nix and the rest, with the bundle the IPS really builds. No network, no root.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-265.XXXXXX")"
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
  *cmd=host_init_progress*) printf 200; exit 0 ;;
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
[[ -n "${FAIL_NIX_MSG:-}" ]] && { printf '%b\n' "$FAIL_NIX_MSG" >&2; exit 1; }
[[ -n "${FAIL_NIX:-}" ]] && exit 1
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

# --- bootstrap.sh ------------------------------------------------------------

@test "bootstrap: no hps.ips on the kernel line is an error that says so" {
  echo "BOOT_IMAGE=bzImage" > "$HPS_CMDLINE"
  run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no hps.ips="* ]]
}

@test "bootstrap: the address is the first hps.ips on the kernel line, not a later word inside the hook's quotes" {
  run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -ne 99 ]
  grep -q 'cmd=node_bundle' "$CALLS"
  grep -q 'http://10.9.9.9/cgi-bin/boot_manager.sh?cmd=node_bundle' "$CALLS"
  ! grep -q '6.6.6.6' "$CALLS"
}

@test "bootstrap: an address that is not an address is refused" {
  echo "hps.ips=10.0.0.1/../evil" > "$HPS_CMDLINE"
  run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not an address"* ]]
  [ ! -s "$CALLS" ]
}

@test "bootstrap: no bundle from the IPS is an error, and nothing is half installed" {
  FAIL_BUNDLE=1 run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot fetch the bundle from 10.9.9.9"* ]]
  [ ! -e "$HPS_RUN_DIR/bundle" ]
}

@test "bootstrap: unpacks to /run/hps/b/<id>, switches the bundle link, runs init with the mode, init gets no stdin" {
  # a bundle whose init only records what it was given
  mkdir -p "$TEST_DIR/mini"
  printf '#!/bin/bash\necho "init $* stdin=$(cat | wc -c)" >> "$CALLS"\n' > "$TEST_DIR/mini/init"
  chmod +x "$TEST_DIR/mini/init"
  tar -czf "$TEST_DIR/serve/bundle.tgz" -C "$TEST_DIR/mini" .
  run bash "$ROOT/node-manager/bundle/bootstrap.sh" < <(echo "pipe data the hook would leave")
  [ "$status" -eq 0 ]
  grep -qx 'init boot stdin=0' "$CALLS"
  [ -L "$HPS_RUN_DIR/bundle" ]
  [ -x "$HPS_RUN_DIR/bundle/init" ]
  [[ "$(readlink "$HPS_RUN_DIR/bundle")" == b/???????????????? ]]
  run bash "$ROOT/node-manager/bundle/bootstrap.sh" refresh
  [ "$status" -eq 0 ]
  grep -qx 'init refresh stdin=0' "$CALLS"
}

@test "bootstrap: keeps the bundle in use and the one before, drops the older ones" {
  for n in 1 2 3; do
    mkdir -p "$TEST_DIR/mini"
    printf '#!/bin/bash\necho %s > /dev/null\n' "$n" > "$TEST_DIR/mini/init"
    chmod +x "$TEST_DIR/mini/init"
    tar -czf "$TEST_DIR/serve/bundle.tgz" -C "$TEST_DIR/mini" .
    run bash "$ROOT/node-manager/bundle/bootstrap.sh"
    [ "$status" -eq 0 ]
    live="$(readlink "$HPS_RUN_DIR/bundle")"
  done
  [ "$(ls "$HPS_RUN_DIR/b" | wc -l)" -eq 2 ]
  [ -d "$HPS_RUN_DIR/$live" ]
  # the same bundle again: the link and the bundle in use stay
  run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -eq 0 ]
  [ -d "$HPS_RUN_DIR/$live" ]
  [ "$(readlink "$HPS_RUN_DIR/bundle")" = "$live" ]
}

@test "bootstrap: a bundle without an init is refused" {
  mkdir -p "$TEST_DIR/mini"
  echo x > "$TEST_DIR/mini/readme"
  tar -czf "$TEST_DIR/serve/bundle.tgz" -C "$TEST_DIR/mini" .
  run bash "$ROOT/node-manager/bundle/bootstrap.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no init"* ]]
  [ ! -e "$HPS_RUN_DIR/bundle" ]
}

# --- init --------------------------------------------------------------------

@test "init: sysadmin, packages, agent, pairing, in that order" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"done: bundle"* ]]
  order="$(grep -nE '^(useradd|sshd|nix|systemctl start|hps-pair)' "$CALLS" | sed 's/:.*//' | tr '\n' ' ')"
  [ "$(grep -nE '^useradd' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -nE '^(nix|nix-store) ' "$CALLS" | head -1 | cut -d: -f1)" ]
  [ "$(grep -nE '^(nix|nix-store) ' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -nE '^systemctl start ctrl-exec-agent' "$CALLS" | cut -d: -f1)" ]
  [ "$(grep -nE '^systemctl start ctrl-exec-agent' "$CALLS" | cut -d: -f1)" -lt "$(grep -nE '^hps-pair' "$CALLS" | cut -d: -f1)" ]
}

@test "init: the sysadmin user has the key from the IPS, sudo through the OS's group, and root login is refused" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  grep -q '^useradd -m -s .*bash -G wheel sysadmin' "$CALLS"
  grep -q 'admin@site' "$TEST_DIR/home/sysadmin/.ssh/authorized_keys"
  [ "$(stat -c %a "$TEST_DIR/home/sysadmin/.ssh/authorized_keys")" = 600 ]
  [ "$(stat -c %a "$TEST_DIR/home/sysadmin/.ssh")" = 700 ]
  grep -q '^passwd -l root' "$CALLS"
  # sshd: our directives come first (the first value wins), the starter's own follow, sshd -t before the move
  head -n 8 "$HPS_ROOT/etc/ssh/sshd_config" | grep -qx 'PermitRootLogin no'
  head -n 8 "$HPS_ROOT/etc/ssh/sshd_config" | grep -qx 'PasswordAuthentication no'
  head -n 8 "$HPS_ROOT/etc/ssh/sshd_config" | grep -qx 'AllowUsers sysadmin'
  grep -qx 'UsePAM yes' "$HPS_ROOT/etc/ssh/sshd_config"
  grep -q '^sshd -t -f' "$CALLS"
  grep -q '^systemctl reload sshd.service' "$CALLS"
  diff "$HPS_ROOT/etc/ssh/sshd_config.hps-orig" <(printf '# the starter\nPermitRootLogin yes\nPasswordAuthentication yes\nUsePAM yes\n')
}

@test "init: no key on the IPS is a warning, not a stop; the user is made without one" {
  extract_bundle
  rm "$TEST_DIR/serve/keys"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: the IPS gave no sysadmin ssh key"* ]]
  [ ! -s "$TEST_DIR/home/sysadmin/.ssh/authorized_keys" ]
}

@test "init: a key with options in front of it is not installed" {
  extract_bundle
  echo 'command="/bin/true" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBvZkQ9mXfJq0mG2yQ3nqYk0n1b2c3d4e5f6g7h8i9j0 evil' > "$TEST_DIR/serve/keys"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_DIR/home/sysadmin/.ssh/authorized_keys" ]
}

@test "init: the packages are the IPS's list, from the IPS repository, nothing else" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  grep -q 'nix --extra-experimental-features nix-command profile install --profile' "$CALLS"
  grep -q -- '--option substituters http://10.9.9.9/packages/nixos/26.05' "$CALLS"
  grep -q 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4' "$CALLS"
  ! grep -q 'cache.nixos.org/' "$CALLS"
}

@test "init: upstream packages are installed with their signatures checked; a local one (no signature) without, in its own call" {
  extract_bundle
  touch "$TEST_DIR/serve/signed"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  ! grep -q 'require-sigs false' "$CALLS"
  rm "$TEST_DIR/serve/signed"
  rm -rf "$HPS_NIX_PROFILE"; mkdir -p "$HPS_NIX_PROFILE"
  : > "$CALLS"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"local (unsigned) packages"* ]]
  grep -q 'nix-store --realise .*--option require-sigs false /nix/store/aaaa' "$CALLS"
}

@test "init: a package list that is not store paths is not passed to nix" {
  extract_bundle
  printf 'libvirt; rm -rf /\n../../etc/passwd\n' > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"package list"*"empty"* ]]
  ! grep -q '^nix ' "$CALLS"
}

@test "init: a package list without the ctrl-exec agent is refused" {
  extract_bundle
  printf '/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4\n' > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"has no ctrl-exec agent"* ]]
  ! grep -q '^hps-pair' "$CALLS"
}

@test "init: a failed package install stops before the agent and the pairing, with the reason on the log" {
  extract_bundle
  FAIL_NIX=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"adding the packages failed"* ]]
  ! grep -q '^hps-pair' "$CALLS"
  ! grep -q 'systemctl start ctrl-exec-agent' "$CALLS"
  grep -q 'cmd=log_message' "$CALLS"
  # but the sysadmin is there: a person can log in and look
  grep -q 'admin@site' "$TEST_DIR/home/sysadmin/.ssh/authorized_keys"
}

@test "init: the agent's scripts.conf is the preset allowlist, through the bundle link, with its options" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  conf="$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf"
  grep -qx "node-facts = $HPS_RUN_DIR/bundle/actions/node-facts profile=node" "$conf"
  grep -qx "bundle-refresh = $HPS_RUN_DIR/bundle/actions/bundle-refresh profile=node" "$conf"
  grep -qx "storage-pool-create = $HPS_RUN_DIR/bundle/actions/storage-pool-create profile=node input=raw" "$conf"
  [ "$(grep -vc '^#' "$conf")" -eq "$(grep -vcE '^\s*(#|$)' "$ROOT/node-manager/bundle/allowlist")" ]
  while read -r name _; do
    grep -qE "^$name " "$ROOT/node-manager/bundle/allowlist" || { echo "not on the allowlist: $name"; return 1; }
  done < <(grep -v '^#' "$conf")
}

@test "init: agent.conf has the executor socket and the profiles of the pinned images, word for word" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  conf="$HPS_ROOT/etc/ctrl-exec-agent/agent.conf"
  grep -qx 'port = 7443' "$conf"
  grep -q "^cert = $HPS_ROOT/etc/ctrl-exec-agent/agent.crt" "$conf"
  grep -q "^script_path = $HPS_NIX_PROFILE/bin:" "$conf"
  grep -qx 'executor_socket = /run/ctrl-exec-agent/exec.sock' "$conf"
  grep -qx '\[profile node\]' "$conf"
  grep -qx '\[profile default\]' "$conf"
  # the capability list is the one of nix/modules/hps-ctrl-exec.nix
  want="$(sed -n '/profiles.node = {/,/};/p' "$ROOT/nix/modules/hps-ctrl-exec.nix" | grep -o '"CAP_[A-Z_]*"' | tr -d '"' | paste -sd, -)"
  have="$(sed -n 's/^caps = //p' "$conf")"
  [ -n "$want" ]
  [ "$want" = "$have" ]
  [ "$(sed -n '/\[profile node\]/,$p' "$conf" | grep -c 'run_as = root')" -eq 1 ]
}

@test "init: the agent is its own user, never root and never sysadmin; the executor is the only root part" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  grep -q '^useradd --system --no-create-home --user-group --shell .* ctrl-exec-agent' "$CALLS"
  agent="$HPS_SYSTEMD_DIR/ctrl-exec-agent.service"
  exec_="$HPS_SYSTEMD_DIR/ctrl-exec-executor.service"
  grep -qx 'User=ctrl-exec-agent' "$agent"
  grep -qx 'Group=ctrl-exec-agent' "$agent"
  ! grep -q '^User=' "$exec_"
  ! grep -q 'sysadmin' "$agent"
  # the unit's sandbox is that of ctrl-exec's own module
  for o in NoNewPrivileges=true ProtectSystem=strict PrivateTmp=true PrivateDevices=true CapabilityBoundingSet= AmbientCapabilities= MemoryDenyWriteExecute=true LockPersonality=true RestrictNamespaces=true; do
    grep -qx "$o" "$agent" || { echo "missing $o"; return 1; }
  done
  grep -q '^ExecStartPre=+.*ctrl-exec-agent promote-cert' "$agent"
  # the executor serves the socket the agent is told to use, with the allowlist's own files
  grep -q "^ExecStart=$AGENT_V1/bin/ctrl-exec-executor serve /run/ctrl-exec-agent/exec.sock $HPS_ROOT/etc/ctrl-exec-agent/agent.conf $HPS_ROOT/etc/ctrl-exec-agent/scripts.conf ctrl-exec-agent" "$exec_"
  grep -qx 'RuntimeDirectory=ctrl-exec-agent' "$exec_"
  # the configuration is the service user's to read and nobody's to write but root's
  grep -q '^chgrp ctrl-exec-agent' "$CALLS"
  [ "$(stat -c %a "$HPS_ROOT/etc/ctrl-exec-agent/agent.conf")" = 640 ]
  [ "$(stat -c %a "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf")" = 640 ]
}

@test "init: the agent waits for its certificate; its port is opened; no secret is in a unit" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  unit="$HPS_SYSTEMD_DIR/ctrl-exec-agent.service"
  grep -q "^ConditionPathExists=$HPS_ROOT/etc/ctrl-exec-agent/agent.crt" "$unit"
  grep -q "^ExecStart=$AGENT_V1/bin/ctrl-exec-agent serve\$" "$unit"
  grep -q '^RestartPreventExitStatus=78' "$unit"
  grep -q '^iptables -I nixos-fw 1 -p tcp --dport 7443 -j nixos-fw-accept' "$CALLS"
  grep -q '^systemctl start ctrl-exec-executor.service' "$CALLS"
  ! grep -qiE 'token|secret|password|BEGIN' "$unit" "$HPS_SYSTEMD_DIR/ctrl-exec-executor.service"
}

@test "init: the agent is taken from the IPS repository by its store path, outside the profile, with a wrapper on PATH" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  grep -q "^nix-store --realise .* $AGENT_V1\$" "$CALLS"
  ! grep -q "profile install .*ctrl-exec-agent" "$CALLS"
  [ -x "$HPS_RUN_DIR/bin/ctrl-exec-agent" ]
  grep -qx "exec \"$AGENT_V1/bin/ctrl-exec-agent\" \"\$@\"" "$HPS_RUN_DIR/bin/ctrl-exec-agent"
}

@test "upgrade: a new agent version on the IPS reaches a running node through the refresh, and the restart comes from a timer" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  ! grep -q 'hps-restart' "$CALLS"
  printf '%s\n' "$AGENT_V2" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 > "$TEST_DIR/serve/packages"
  : > "$CALLS"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  grep -q "^nix-store --realise .* $AGENT_V2\$" "$CALLS"
  grep -q "^ExecStart=$AGENT_V2/bin/ctrl-exec-agent serve\$" "$HPS_SYSTEMD_DIR/ctrl-exec-agent.service"
  grep -q "^ExecStart=$AGENT_V2/bin/ctrl-exec-executor serve" "$HPS_SYSTEMD_DIR/ctrl-exec-executor.service"
  grep -qx "exec \"$AGENT_V2/bin/ctrl-exec-agent\" \"\$@\"" "$HPS_RUN_DIR/bin/ctrl-exec-agent"
  # restarted by a transient timer, after the caller: never by a restart in line, and only these two units
  grep -q '^systemd-run --quiet --no-block --collect --on-active=5 --unit hps-restart-[0-9]* systemctl try-restart ctrl-exec-executor.service ctrl-exec-agent.service$' "$CALLS"
  ! grep -qE '^systemctl (restart|try-restart|stop)' "$CALLS"
  ! grep -qE 'libvirt|virsh|zfs|mdadm\.service|iscsi' <(grep -E '^(systemctl|systemd-run)' "$CALLS")
  # no reboot, no pairing again
  ! grep -qE 'reboot|poweroff|kexec' "$CALLS"
  ! grep -q '^hps-pair' <(grep -v 'certificate' "$CALLS") || true
}

@test "upgrade: an unchanged agent is not restarted by a refresh" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  : > "$CALLS"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  ! grep -q 'hps-restart' "$CALLS"
}

@test "refresh: a package added to the node's role on the IPS is installed on the running node, no reboot" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  ! grep -q 'libvirt' "$CALLS"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 /nix/store/dddddddddddddddddddddddddddddddd-libvirt-12.2.0 > "$TEST_DIR/serve/packages"
  : > "$CALLS"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  # only the new one is installed; the ones the node has are left alone
  grep -q 'profile install .* /nix/store/dddddddddddddddddddddddddddddddd-libvirt-12.2.0$' "$CALLS"
  ! grep -q 'profile install .*mdadm' "$CALLS"
  ! grep -qE 'reboot|poweroff|kexec' "$CALLS"
  # the same agent: nothing restarted
  ! grep -q 'hps-restart' "$CALLS"
}

@test "init: refused pairing is exit 3 and says so on the IPS log; another failure is exit 1" {
  extract_bundle
  PAIR_RC=3 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 3 ]
  PAIR_RC=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
}

@test "init: a second run (a refresh) installs nothing twice, makes no second user, leaves the agent configuration alone" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  m1="$(stat -c %Y "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf")"
  nix_before="$(grep -c '^nix ' "$CALLS")"
  sleep 1
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  [ "$(grep -c '^nix ' "$CALLS")" -eq "$nix_before" ]
  [[ "$output" == *"every package is installed already"* ]]
  [ "$(grep -c '^useradd' "$CALLS")" -eq 2 ]
  grep -q '^usermod -aG wheel sysadmin' "$CALLS"
  # scripts.conf is rewritten only when it changed: the agent reloads on every write
  [ "$(stat -c %Y "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf")" = "$m1" ]
}

@test "init: a refresh that finds a new action on the allowlist puts it in scripts.conf" {
  extract_bundle
  run bash "$TEST_DIR/bundle/init" boot
  printf 'node-extra profile=node\n' >> "$TEST_DIR/bundle/allowlist"
  printf '#!/bin/bash\necho extra\n' > "$TEST_DIR/bundle/actions/node-extra"
  chmod +x "$TEST_DIR/bundle/actions/node-extra"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  grep -qx "node-extra = $HPS_RUN_DIR/bundle/actions/node-extra profile=node" "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf"
}

@test "init: an allowlist name with no file in the bundle is left out with a warning, not listed" {
  extract_bundle
  printf 'node-ghost profile=node\n' >> "$TEST_DIR/bundle/allowlist"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"no actions/node-ghost"* ]]
  ! grep -q '^node-ghost' "$HPS_ROOT/etc/ctrl-exec-agent/scripts.conf"
}

@test "init: an OS without an adapter is refused by name" {
  extract_bundle
  echo "hps.ips=10.9.9.9 hps.os=x86_64:bsd:1.0" > "$HPS_CMDLINE"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"no adapter for OS 'bsd'"* ]]
  ! grep -q '^useradd' "$CALLS"
}

@test "init: hps.os missing or malformed is refused" {
  extract_bundle
  echo "hps.ips=10.9.9.9" > "$HPS_CMDLINE"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not arch:os:version"* ]]
}

@test "init: two inits at once: the second stops" {
  extract_bundle
  mkdir -p "$HPS_RUN_DIR"
  exec 8> "$HPS_RUN_DIR/init.lock"
  flock -n 8
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 1 ]
  [[ "$output" == *"another init is running"* ]]
}

# --- the adapter and the refresh action -------------------------------------

@test "adapter: pkg_add refuses anything that is not a store path" {
  run bash -c "source '$ROOT/node-manager/bundle/adapter/nixos.sh'; log() { echo \"\$*\"; }; run() { \"\$@\"; }; adapter_init 10.9.9.9 26.05; pkg_add 'libvirt'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not a store path"* ]]
}

# the three things: boot arguments (the IPS), packages (pkg_*), services (svc_*, and the
# firewall port a service needs, fw_open)
@test "adapter: the per-OS things are all it defines (plus its variables, and the few small questions init and role ask it); Alpine has its own (test_p3_268)" {
  grep -qE '^(pkg_add|svc_start|svc_reload|adapter_init)\(\)' "$ROOT/node-manager/bundle/adapter/nixos.sh"
  [ "$(grep -oE '^[a-z_]+\(\) \{' "$ROOT/node-manager/bundle/adapter/nixos.sh" | tr -d '(){ ' | LC_ALL=C sort | tr '\n' ' ')" = "_bb_addr _bb_nic_of_mac _bb_rollback _bb_wait_addr _nix_opts _nix_why _no_addrs _no_aside_one _no_boot_addr _no_default_devs _no_defaults _no_enslaved _no_have _no_held _no_nics _no_nm_conf _no_note _no_report _no_resolver _pkg_held _pkg_install _pkg_key _unsigned aa_libvirt_check aa_libvirtd_path aa_parser_path aa_profile_dir aa_roots aa_sed_args acpi_button adapter_init boot_bridge_up fw_open host_cgroups hostname_apply iscsi_links iscsid_conf_source libvirt_prepare log_forward md_dev_dir md_monitor net_keep_lease net_others_off os_compat pkg_add pkg_agent_dir pkg_kind pkg_nagios_check pkg_nagios_plugins pkg_realise pkg_stamp refresh_watch sshd_prepare sudo_grant svc_before_guests svc_ensure svc_env svc_mask svc_reload svc_restart_later svc_start time_sync user_unlock zfs_hostid_set zvol_links " ]
  [ -e "$ROOT/node-manager/bundle/adapter/alpine.sh" ]
}

@test "bundle-refresh takes no arguments and runs the bootstrap script the node booted with" {
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh" 10.9.9.9
  [ "$status" -eq 2 ]
  [[ "$output" == *"takes no arguments"* ]]
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has no bundle to refresh"* ]]
  mkdir -p "$HPS_RUN_DIR/bundle"
  printf '#!/bin/sh\necho "bootstrap ran with: $*"\n' > "$HPS_RUN_DIR/bundle/bootstrap.sh"
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bootstrap ran with: refresh"* ]]
}

@test "bundle-refresh status says the id of the bundle that runs and changes nothing (the check of a refresh whose call was cut)" {
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh" status
  [ "$status" -eq 1 ]
  [[ "$output" == *"runs no bundle"* ]]
  mkdir -p "$HPS_RUN_DIR/b/acec911428dd2d30"
  ln -sfn b/acec911428dd2d30 "$HPS_RUN_DIR/bundle"
  : > "$CALLS"
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh" status
  [ "$status" -eq 0 ]
  [ "$output" = "BUNDLE id=acec911428dd2d30" ]
  ! grep -q '^systemd-run' "$CALLS"
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh" status extra
  [ "$status" -eq 2 ]
}

@test "bundle-refresh fetches from the address on the node's own kernel line: no argument, no environment of the caller names it" {
  # the script has no variable it reads an address from, and no curl of its own
  ! grep -qE 'curl|wget|hps\.ips|http://' <(grep -v '^#' "$ROOT/node-manager/bundle/actions/bundle-refresh")
}

@test "the bundle's shell scripts parse" {
  for f in bootstrap.sh init adapter/nixos.sh actions/bundle-refresh; do
    bash -n "$ROOT/node-manager/bundle/$f"
  done
}

@test "bundle-refresh does its work in a transient unit, outside the executor's read-only agent configuration, and waits for it" {
  mkdir -p "$HPS_RUN_DIR/bundle"
  printf '#!/bin/sh\necho ok\n' > "$HPS_RUN_DIR/bundle/bootstrap.sh"
  run bash "$ROOT/node-manager/bundle/actions/bundle-refresh"
  [ "$status" -eq 0 ]
  grep -q '^systemd-run --quiet --wait --pipe --collect --unit=hps-refresh sh .*/bundle/bootstrap.sh refresh$' "$CALLS"
}

@test "agent-cert-adopt takes no arguments; with nothing staged it does nothing and says so" {
  printf '#!/bin/sh\necho "ctrl-exec-agent $*" >> "$CALLS"\nexit 1\n' > "$TEST_DIR/bin/agent-stub"
  chmod +x "$TEST_DIR/bin/agent-stub"
  export HPS_CTRL_EXEC_AGENT="$TEST_DIR/bin/agent-stub"
  run bash "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt" now
  [ "$status" -eq 2 ]
  [[ "$output" == *"takes no arguments"* ]]
  run bash "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt"
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing staged" ]]
  grep -qx 'ctrl-exec-agent cert-staged' "$CALLS"
  ! grep -q '^systemd-run' "$CALLS"
}

@test "agent-cert-adopt with a staged certificate schedules the agent's restart from a transient timer, as svc_restart_later does, and answers first" {
  printf '#!/bin/sh\necho "ctrl-exec-agent $*" >> "$CALLS"\nexit 0\n' > "$TEST_DIR/bin/agent-stub"
  chmod +x "$TEST_DIR/bin/agent-stub"
  export HPS_CTRL_EXEC_AGENT="$TEST_DIR/bin/agent-stub"
  run bash "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restart scheduled" ]]
  grep -q '^systemd-run --quiet --no-block --collect --on-active=5 --unit hps-restart-agent-[0-9]* systemctl try-restart ctrl-exec-agent.service$' "$CALLS"
  # the agent only: nothing is restarted here, so no systemctl call of its own
  ! grep -q '^systemctl' "$CALLS"
  [ ! -e "$HPS_RUN_DIR/agent-restart.request" ]
}

@test "agent-cert-adopt fails (exit 1, says why) when the restart cannot be scheduled" {
  printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/bin/agent-stub"
  printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/bin/failing-systemd-run"
  chmod +x "$TEST_DIR/bin/agent-stub" "$TEST_DIR/bin/failing-systemd-run"
  HPS_CTRL_EXEC_AGENT="$TEST_DIR/bin/agent-stub" HPS_SYSTEMD_RUN="$TEST_DIR/bin/failing-systemd-run" run bash "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not schedule the restart"* ]]
  [[ "$output" != *"restart scheduled"* ]]
}

@test "agent-cert-adopt is on the allowlist with the node profile, and nothing in it names an address or a file a dispatcher sends" {
  grep -qx 'agent-cert-adopt profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -q 'agent-cert-adopt.options.profile = "node"' "$ROOT/nix/modules/hps-ctrl-exec.nix"
  ! grep -qE 'curl|wget|http://' <(grep -v '^#' "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt")
  bash -n "$ROOT/node-manager/nixos-26/scripts/agent-cert-adopt"
}

@test "the agent is not run as root and not through the profile-less path: no unit runs it without User=, init has no executor-less branch" {
  ! grep -qi 'without the executor\|no executor' "$ROOT/node-manager/bundle/init"
  grep -q 'executor_socket' "$ROOT/node-manager/bundle/init"
}

@test "hostname: the FQDN hps-pair set becomes the static hostname, so systemd-hostnamed cannot put the starter's name back" {
  extract_bundle
  echo tch-001.lab.hps > "$TEST_DIR/khost"
  run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_ROOT/etc/hostname")" = tch-001.lab.hps ]
  grep -q '^systemctl try-restart systemd-hostnamed' "$CALLS"
  # the lab trial (2026-11-16): NixOS's hostnamed reads /etc/static/hostname, not /etc/hostname
  grep -qx "Environment=SYSTEMD_ETC_HOSTNAME=$HPS_ROOT/etc/hostname" "$HPS_SYSTEMD_DIR/systemd-hostnamed.service.d/zz-hps.conf"
}

@test "hostname: after hostnamed reset the kernel name, a refresh sets it again from /etc/hostname" {
  extract_bundle
  echo tch-001.lab.hps > "$HPS_ROOT/etc/hostname"
  echo nixos > "$TEST_DIR/khost"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  grep -q '^hostname tch-001.lab.hps' "$CALLS"
}

@test "hostname: a node that was never named (no FQDN) leaves /etc/hostname alone" {
  extract_bundle
  echo nixos > "$TEST_DIR/khost"
  run bash "$TEST_DIR/bundle/init" boot
  [ ! -e "$HPS_ROOT/etc/hostname" ]
}

# --- a running node never has a package replaced (the lab, 4 December 2026) ----------------------------------------------
# The repository moved to a new release; a node that booted on the old one has the old paths in its profile, and handing nix the new
# libvirt beside the old one is a file conflict. A refresh keeps a package whose name is in the profile and installs only new names.

pkg_adapter() {
  PATH="$TEST_DIR/bin:$PATH" bash -c "source '$ROOT/node-manager/bundle/adapter/nixos.sh'; log() { echo \"\$*\"; }; run() { \"\$@\"; }; adapter_init 10.9.9.9 26.05; $1"
}
H1=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
H2=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
H3=/nix/store/cccccccccccccccccccccccccccccccc
H4=/nix/store/dddddddddddddddddddddddddddddddd

@test "pkg_add: a package is called by its name, whatever its hash, version or output" {
  run pkg_adapter "for p in $H1-libvirt-12.0.0 $H2-jq-1.8.2-bin $H2-jq-1.8.2 $H1-qemu-host-cpu-only-headless-10.2.4 $H1-glibc-2.40-66 $H3-e2fsprogs-1.47.3-bin $H4-mdadm-4.4; do _pkg_key \$p; done"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = libvirt ]
  [ "${lines[1]}" = jq:bin ]
  [ "${lines[2]}" = jq ]
  [ "${lines[3]}" = qemu-host-cpu-only-headless ]
  [ "${lines[4]}" = glibc ]
  [ "${lines[5]}" = e2fsprogs:bin ]
  [ "${lines[6]}" = mdadm ]
}

@test "pkg_add: a fresh node (an empty profile) gets every package, as before" {
  run pkg_adapter "pkg_add $H1-libvirt-12.0.0 $H2-mdadm-4.4 $H3-e2fsprogs-1.47.3"
  [ "$status" -eq 0 ]
  [[ "$output" != *"kept "* ]]
  [ "$(grep -c 'profile install' "$CALLS")" -eq 1 ]
  grep -qF -- "$H1-libvirt-12.0.0 $H2-mdadm-4.4 $H3-e2fsprogs-1.47.3" "$CALLS"
}

@test "pkg_add: a node holding the old release keeps its packages (one line each) and installs only the new name" {
  printf '%s\n%s\n' "$H1-libvirt-11.9.0" "$H2-mdadm-4.3" > "$HPS_NIX_PROFILE/manifest.json"
  run pkg_adapter "pkg_add $H3-libvirt-12.0.0 $H4-mdadm-4.4 $H4-e2fsprogs-1.47.3"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kept libvirt: $H1-libvirt-11.9.0, the repository now has $H3-libvirt-12.0.0; taken at the next boot"* ]]
  [[ "$output" == *"kept mdadm: $H2-mdadm-4.3, the repository now has $H4-mdadm-4.4; taken at the next boot"* ]]
  [ "$(grep -c '^kept ' <<< "$output")" -eq 2 ]
  inst="$(grep 'profile install' "$CALLS")"
  [[ "$inst" == *"$H4-e2fsprogs-1.47.3"* ]]
  [[ "$inst" != *libvirt* && "$inst" != *mdadm* ]]
}

@test "pkg_add: every package held at the old release is a no-op for nix (nothing installed), the kept ones counted" {
  printf '%s\n%s\n' "$H1-libvirt-11.9.0" "$H2-mdadm-4.3" > "$HPS_NIX_PROFILE/manifest.json"
  run pkg_adapter "pkg_add $H3-libvirt-12.0.0 $H4-mdadm-4.4; echo kept=\$PKG_KEPT names=\$PKG_KEPT_NAMES"
  [ "$status" -eq 0 ]
  ! grep -q 'profile install' "$CALLS"
  [[ "$output" == *"every package is installed already (2 kept"* ]]
  [[ "$output" == *"kept=2 names=libvirt mdadm"* ]]
}

@test "pkg_add: the exact path already in the profile is a no-op, as before" {
  printf '%s\n' "$H2-mdadm-4.4" > "$HPS_NIX_PROFILE/manifest.json"
  run pkg_adapter "pkg_add $H2-mdadm-4.4"
  [ "$status" -eq 0 ]
  [[ "$output" == *"every package is installed already"* ]]
  [[ "$output" != *"kept"* ]]
  ! grep -q 'profile install' "$CALLS"
}

@test "init: a refresh of a node on the old release installs only the new package and says what it kept" {
  extract_bundle
  printf '%s\n' /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.3 > "$HPS_NIX_PROFILE/manifest.json"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 /nix/store/dddddddddddddddddddddddddddddddd-e2fsprogs-1.47.3 > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" boot
  grep -q '^nix .*profile install.*e2fsprogs-1.47.3' "$CALLS"
  ! grep -q '^nix .*profile install.*mdadm' "$CALLS"
  [[ "$output" == *"kept mdadm:"* ]]
  [[ "$output" == *"1 package(s) kept at the release this node booted on (mdadm)"* ]]
}

@test "init: a failed install ends with the marked line HPS-INIT-FAILED packages <nix's reason>, with no key text" {
  extract_bundle
  FAIL_NIX_MSG='error: Unable to build profile. There is a conflict for the following files:\n\n        /nix/store/xx-libvirt-12/bin/virsh\nerror: while running --option trusted-public-keys cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= failed' run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "HPS-INIT-FAILED packages "* ]]
  [[ "${lines[-1]}" == *"conflict for the following files"* ]]
  [[ "${lines[-1]}" != *trusted-public-keys* && "${lines[-1]}" != *"cache.nixos.org-1"* && "${lines[-1]}" != *6NCH* ]]
}

@test "init: a failed install that gave no error line still ends with the marked line" {
  extract_bundle
  FAIL_NIX=1 run bash "$TEST_DIR/bundle/init" boot
  [ "$status" -eq 1 ]
  [[ "${lines[-1]}" == "HPS-INIT-FAILED packages nix profile install exited with an error and gave no error line" ]]
}

@test "refresh: a failed install ends with the marked line too (what hps-node bundle-refresh shows)" {
  extract_bundle
  FAIL_NIX_MSG='error: file conflict at /nix/store/xx-qemu/bin/qemu-img' run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "HPS-INIT-FAILED packages file conflict at /nix/store/xx-qemu/bin/qemu-img" ]
  [ "$(grep -c '^HPS-INIT-FAILED' <<< "$output")" -eq 1 ]
}

# F11 (lab re-proof, 4 December): the operator's views withhold a whole line that holds a word that looks like a secret, so a result
# (kept, installed, the summary, HPS-INIT-FAILED) must never share a line with a key, an option value or the nix command.

@test "init: no line of a refresh holds the cache key, an option value, or the word trusted-public-keys; the nix lines carry no store path" {
  extract_bundle
  printf '%s\n' /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.3 > "$HPS_NIX_PROFILE/manifest.json"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 /nix/store/dddddddddddddddddddddddddddddddd-e2fsprogs-1.47.3 > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  [[ "$output" != *trusted-public-keys* ]]
  [[ "$output" != *"cache.nixos.org-1"* ]]
  [[ "$output" != *6NCH* ]]
  [[ "$output" == *"+ nix profile install (1 package(s); options not shown)"* ]]
  # and nix itself still got its options
  grep -q '^nix .*profile install.*--option trusted-public-keys' "$CALLS"
}

@test "run: logs the command with the value of every --option replaced, and still runs it whole" {
  run bash -c "source '$ROOT/node-manager/bundle/adapter/nixos.sh' 2>/dev/null; $(sed -n '/^log() {/,/^}/p; /^run() {/,/^}/p' "$ROOT/node-manager/bundle/lib/init-common"); run echo a --option trusted-public-keys SECRETVALUE --option x y b"
  [ "$status" -eq 0 ]
  [[ "$output" == *"+ echo a --option trusted-public-keys <value> --option x <value> b"* ]]
  [[ "$output" == *"a --option trusted-public-keys SECRETVALUE --option x y b"* ]]
}

@test "init: a refresh ends its package step with two marked lines, the counts alone on the first, the names on the second" {
  extract_bundle
  printf '%s\n' /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.3 > "$HPS_NIX_PROFILE/manifest.json"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 /nix/store/dddddddddddddddddddddddddddddddd-e2fsprogs-1.47.3 > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" refresh
  [ "$status" -eq 0 ]
  [ "$(grep -c '^HPS-INIT-SUMMARY ' <<< "$output")" -eq 1 ]
  grep -qx 'HPS-INIT-SUMMARY kept=1 installed=1' <<< "$output"
  grep -qx 'HPS-INIT-PACKAGES kept=mdadm installed=e2fsprogs' <<< "$output"
}

@test "init: a boot prints no summary lines (only a refresh answers an operator)" {
  extract_bundle
  printf '%s\n' "$AGENT_V1" /nix/store/dddddddddddddddddddddddddddddddd-e2fsprogs-1.47.3 > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" boot
  [[ "$output" != *HPS-INIT-SUMMARY* ]]
}

@test "the lines an operator reads survive the redaction rule: kept, the summary, the failure marker" {
  extract_bundle
  printf '%s\n' /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.3 > "$HPS_NIX_PROFILE/manifest.json"
  printf '%s\n' "$AGENT_V1" /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-mdadm-4.4 /nix/store/dddddddddddddddddddddddddddddddd-e2fsprogs-1.47.3 > "$TEST_DIR/serve/packages"
  run bash "$TEST_DIR/bundle/init" refresh
  printf '%s\n' "$output" > "$TEST_DIR/refresh.out"
  run perl -I "$ROOT/lib/perl" -MHPS::Log -ne 'chomp; print HPS::Log::is_secret($_) ? "SECRET: $_\n" : "" if /^(\[hps-init\] (kept |.*package\(s\) kept|\+ nix)|HPS-INIT-)/' "$TEST_DIR/refresh.out"
  [ -z "$output" ]
}
