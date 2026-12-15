#!/usr/bin/env bats
#
# The local client of the HPS Console TUI inside the boot server container (HPS_MENU_OP=local): hps-menu-op runs
# the tool through operator-menu/bin/hps-menu-local, which hands it to the real ips-admin gate
# (ips-admin/ips-admin-exec) as the operator API does. The tools are stubs; the gate is the real one, so a verb the
# gate refuses is refused here, and the freeze rule holds. Nothing reaches a network or a real cluster.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/base/sys/bin" "$T/base/config/system.db" "$T/bin" "$T/home"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s\n' "$T/base/sys" "$T/base/config" > "$T/base/hps.conf"
  local t
  for t in hps-onboard hps-log hps-cluster-config hps-issues; do
    printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\necho "caller=${ENVEXEC_CALLER_NAME:-none} foo=${FOO:-unset}"\n[[ "$1" == apply ]] && cat\nexit 0\n' > "$T/base/sys/bin/$t"
    chmod 0755 "$T/base/sys/bin/$t"
  done
  printf '#!/bin/bash\nexit 0\n' > "$T/bin/logger"
  chmod 0755 "$T/bin/logger"
  export HOME="$T/home"
  export HPS_MENU_CONF="$T/none.conf"
  export HPS_MENU_OP=local
  export HPS_MENU_LOCAL="$OPBIN/hps-menu-local"
  export HPS_MENU_LOCAL_SUDO=no
  export HPS_MENU_LOCAL_TREE="$ROOT"
  export HPS_MENU_LOCAL_CONF="$T/none.conf"
  export HPS_MENU_LOCAL_PATH="$T/bin:/usr/bin:/bin"
  export HPS_BASE="$T/base"
  unset HPS_MENU_CRED HPS_MENU_API HPS_MENU_TIMEOUT HPS_MENU_HPS_OP SUDO_USER
}

@test "the local client compiles and is executable Perl" {
  [ -x "$OPBIN/hps-menu-local" ]
  head -n 1 "$OPBIN/hps-menu-local" | grep -q perl
  run perl -c "$OPBIN/hps-menu-local"
  [ "$status" -eq 0 ]
}

@test "an admitted verb reaches the tool through the real gate, with its arguments as given" {
  run "$OPBIN/hps-menu-op" hps-onboard list --json
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "tool=hps-onboard args=list --json" ]]
}

@test "the caller is named in the gate's record and nothing of the caller's environment reaches the tool" {
  FOO=leaked run "$OPBIN/hps-menu-op" hps-onboard list
  [ "$status" -eq 0 ]
  [[ "${lines[1]}" == "caller=console-"* ]]
  [[ "${lines[1]}" == *"foo=unset" ]]
}

@test "a verb the gate does not open is refused with the gate's exit 2, and the tool does not run" {
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-log tail
  [ -z "$output" ]
  [[ "$stderr" == *"ips-admin:"* ]]
  [[ "$stderr" == *"only host, source"* ]]
}

@test "an argument that is not a plain token is refused by the gate" {
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-onboard show 'a b'
  [[ "$stderr" == *"not a plain token"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-onboard show '$(id)'
  [ -z "$output" ]
}

@test "a name that is not a wrapper of the ips-admin directory is refused before the gate; the gate itself is not a tool" {
  run -2 --separate-stderr "$OPBIN/hps-menu-op" rm -rf x
  [[ "$stderr" == *"not an ips-admin tool"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" ips-admin-exec hps-onboard list
  [[ "$stderr" == *"unknown tool"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-operator issue x
  [[ "$stderr" == *"not an ips-admin tool"* ]]
}

@test "a frozen state is held by the gate: a write verb is refused, a read is not" {
  : > "$T/base/config/FREEZE"
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-onboard forget sch-001
  [[ "$stderr" == *"frozen"* ]]
  run "$OPBIN/hps-menu-op" hps-onboard list
  [ "$status" -eq 0 ]
}

@test "--input hands the input to the tool; without it the tool reads nothing" {
  printf 'k = v\n' | "$OPBIN/hps-menu-op" --input hps-cluster-config-apply --dry-run > "$T/out"
  grep -q 'args=apply - --dry-run' "$T/out"
  grep -q '^k = v$' "$T/out"
  printf 'not for the tool\n' | "$OPBIN/hps-menu-op" hps-cluster-config-apply --dry-run > "$T/out2"
  ! grep -q 'not for the tool' "$T/out2"
}

@test "the tool's exit status and the timeout are the gate's: a long call is stopped" {
  printf '#!/bin/bash\nexit 7\n' > "$T/base/sys/bin/hps-issues"
  run "$OPBIN/hps-menu-op" hps-issues list
  [ "$status" -eq 7 ]
  printf '#!/bin/bash\nsleep 30\n' > "$T/base/sys/bin/hps-issues"
  run "$OPBIN/hps-menu-op" --timeout 1 hps-issues list
  [ "$status" -eq 124 ]
}

@test "a missing local client is a configuration error with a way out, not a crash" {
  HPS_MENU_LOCAL="$T/missing" run -78 --separate-stderr "$OPBIN/hps-menu-op" hps-log attention
  [[ "$stderr" == *"not an executable file"* ]]
  [[ "$stderr" == *"hps-console-install"* ]]
}

@test "an account that is not root goes through sudo -n, with the local client's path as the one command" {
  [ "$(id -u)" -ne 0 ] || skip "root runs the client directly"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" > "%s/sudo.args"\n' "$T" > "$T/bin/sudo"
  chmod 0755 "$T/bin/sudo"
  unset HPS_MENU_LOCAL_SUDO
  PATH="$T/bin:$PATH" run "$OPBIN/hps-menu-op" hps-log attention
  [ "$status" -eq 0 ]
  [ "$(cat "$T/sudo.args")" = "-n $OPBIN/hps-menu-local op --timeout 120 hps-log attention" ]
}

@test "run by sudo the local client takes no path or setting from the environment" {
  SUDO_USER=hpsconsole HPS_MENU_LOCAL_TREE="$ROOT" HPS_BASE="$T/base" run -2 --separate-stderr "$OPBIN/hps-menu-local" op hps-onboard list
  # the tree is /srv/hps-system, not the one the environment names
  [[ "$stderr" == *"not an ips-admin tool"* ]]
  [ -z "$output" ]
}

@test "run by sudo the caller named to the gate is the account that called sudo, with no warning" {
  SUDO_USER=hpsconsole run --separate-stderr "$OPBIN/hps-menu-local" op hps-onboard list
  # (the tree is /srv/hps-system under sudo, so the tool is not found here; the name is checked by the next test)
  [[ "$stderr" != *"uninitialized"* ]]
  run perl -e 'my $s = do { local (@ARGV, $/) = ($ARGV[0]); <> }; exit($s =~ /\$sudo_user/ && $s =~ /ENVEXEC_CALLER_NAME/ ? 0 : 1)' "$OPBIN/hps-menu-local"
  [ "$status" -eq 0 ]
}

@test "state: unconfigured, then configured with the cluster's name" {
  run "$OPBIN/hps-menu-local" state
  [ "$output" = "unconfigured" ]
  printf '"lab"\n' > "$T/base/config/system.db/ACTIVE_CLUSTER.json"
  run "$OPBIN/hps-menu-local" state
  [ "$output" = "configured lab" ]
}

# --- bootstrap, with a fake script in a fake tree ---

fake_tree() {
  mkdir -p "$T/fake/scripts"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/boot.log"\n[ -e "%s/boot.fail" ] && exit 1\nexit 0\n' "$T" "$T" > "$T/fake/scripts/cluster-bootstrap.sh"
  printf '#!/bin/bash\necho started >> "%s/boot.log"\nexit 0\n' "$T" > "$T/fake/scripts/cluster-start-services.sh"
  chmod 0755 "$T/fake/scripts/"*.sh
  export HPS_MENU_LOCAL_TREE="$T/fake"
}

@test "bootstrap check runs the script with --check and only the allowed options" {
  fake_tree
  run "$OPBIN/hps-menu-local" bootstrap check --name lab --dhcp-iface eth1 --dns-domain lab.test
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --dns-domain lab.test" ]
}

@test "bootstrap refuses --force and any option that is not open, a repeat, an odd list and a line break" {
  fake_tree
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --force yes
  [[ "$stderr" == *"not open here"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --network-add x:10.0.0.0/24
  [[ "$stderr" == *"not open here"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --name a --name b
  [[ "$stderr" == *"twice"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --name
  [[ "$stderr" == *"OPTION VALUE pairs"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --description $'a\nb'
  [[ "$stderr" == *"line break"* ]]
  [ ! -e "$T/boot.log" ]
}

@test "bootstrap is refused, naming the cluster, once a cluster is active" {
  fake_tree
  printf '"lab"\n' > "$T/base/config/system.db/ACTIVE_CLUSTER.json"
  run -3 --separate-stderr "$OPBIN/hps-menu-local" bootstrap create --name other
  [[ "$stderr" == *"a cluster already exists: lab"* ]]
  [ ! -e "$T/boot.log" ]
}

@test "bootstrap create --start starts the services only after a successful create" {
  fake_tree
  run "$OPBIN/hps-menu-local" bootstrap create --start --name lab
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = $'--name lab\nstarted' ]
  rm "$T/boot.log"
  : > "$T/boot.fail"
  run "$OPBIN/hps-menu-local" bootstrap create --start --name lab
  [ "$status" -eq 1 ]
  [ "$(cat "$T/boot.log")" = "--name lab" ]
}
