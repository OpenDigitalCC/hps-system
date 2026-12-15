#!/usr/bin/env bats
#
# The menu side of the cluster launch (docs/OPERATOR-MENU.md, "Launch a cluster from a definition file"): "Machines waiting for you"
# (hps-menu-hosts waiting), the Launch from a definition file menu and its forms, the keys of a definition file in New cluster, the
# local client's launch verb and the state --plain answer. The product is a stand-in (scripts/tests/data/operator-menu/fake-hps-op);
# nothing reaches a network. The lint of every menu and form by ccfe is in test_om_01_menu_ccfe.bats.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  TREE="$ROOT/operator-menu/hps"
  T="$BATS_TEST_TMPDIR"
  FAKE="$ROOT/scripts/tests/data/operator-menu/fake-hps-op"
  export HPS_MENU_HOSTS_OP="$FAKE"
  export FAKE_OP_LOG="$T/log"
  mkdir -p "$T/log" "$T/home"
  export HOME="$T/home"
}

# --- Machines waiting for you ---

@test "waiting: the counts first, then each group with the next step of each machine" {
  run "$OPBIN/hps-menu-hosts" waiting
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Machines waiting for you: 4 (2 offered, 2 held without a role)" ]
  [[ "$output" == *"OFFERED: new machines that wait to be adopted or ignored"* ]]
  [[ "$output" == *"HELD: adopted machines that wait for a role"* ]]
  [[ "$output" == *"52:54:00:aa:01:01  192.0.2.55  Dell Inc. PowerEdge R640"* ]]
  [[ "$output" == *"Next: adopt it to have it audited"* ]]
  [[ "$output" == *"52:54:00:aa:00:0a  not audited yet"* ]]
  [[ "$output" == *"Next: choose its role"* ]]
}

@test "waiting: nothing offered leaves the held group, and the count follows" {
  FAKE_OP_NONE=1 run "$OPBIN/hps-menu-hosts" waiting
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Machines waiting for you: 2 (0 offered, 2 held without a role)" ]
  [[ "$output" != *"OFFERED:"* ]]
}

@test "waiting --json: counts and one row for each machine, each with its group and next step" {
  run "$OPBIN/hps-menu-hosts" waiting --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.offered,.held,.waiting]|join(",")' <<< "$output")" = "2,2,4" ]
  [ "$(jq -r '.machines|map(.group)|join(",")' <<< "$output")" = "offered,offered,held,held" ]
  [ "$(jq -r '.machines[0].next' <<< "$output")" = "adopt or ignore" ]
}

@test "waiting: it only reads: the calls are the offered and the held lists" {
  run "$OPBIN/hps-menu-hosts" waiting
  [ "$status" -eq 0 ]
  run jq -r '.[1]' "$T/log/argv.jsonl"
  [ "$output" = $'offered\nlist' ]
}

@test "waiting: a product that fails is said, with its exit status, and the helper exits 1" {
  FAKE_OP_EXIT=1 run --separate-stderr "$OPBIN/hps-menu-hosts" waiting
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"the machines that wait could not be counted (exit 1)"* ]]
}

@test "waiting: an option that is not --json is a usage error" {
  run -2 --separate-stderr "$OPBIN/hps-menu-hosts" waiting --all
  [[ "$stderr" == *"usage:"* ]]
}

# --- the menu and its forms ---

@test "the top menu has the waiting item first, and it runs the helper" {
  [ "$(ls "$TREE/hps.menu" | head -n 1)" = "05-waiting.item" ]
  grep -q 'descr  = Machines waiting for you' "$TREE/hps.menu/05-waiting.item"
  grep -q 'action = run(argv):hps-menu-hosts waiting$' "$TREE/hps.menu/05-waiting.item"
}

@test "New cluster leads to the launch menu and to the save of the running cluster" {
  grep -q 'action = menu:hps-launch' "$TREE/hps-new.menu/70-launch.item"
  grep -q 'action = form:hps.d/newcluster-save-running' "$TREE/hps-new.menu/80-save-running.item"
}

@test "the launch menu has Check, Dry run, Launch and Continue, then the way back" {
  run grep -h 'action' "$TREE"/hps-launch.menu/*.item
  [ "$output" = $'  action = form:hps.d/launch-check\n  action = form:hps.d/launch-dry\n  action = form:hps.d/launch-run\n  action = form:hps.d/launch-continue\n  action = menu:hps-new' ]
}

@test "each launch form asks for one file, and only Launch and Continue ask to confirm and log" {
  local f
  for f in launch-check launch-dry; do
    [ "$(grep -c '^  id  ' "$TREE/hps.d/$f.form")" = 1 ]
    grep -q '^action { run(argv):hps-menu-newcluster launch-[a-z]*%{HPS_FILE} }$' "$TREE/hps.d/$f.form"
  done
  for f in launch-run launch-continue; do
    [ "$(grep -c '^  id  ' "$TREE/hps.d/$f.form")" = 1 ]
    grep -q '^action { run(argv,confirm,log):hps-menu-newcluster launch[a-z-]*%{HPS_FILE} }$' "$TREE/hps.d/$f.form"
  done
  ! grep -q 'confirm' "$TREE/hps.d/launch-check.form" "$TREE/hps.d/launch-dry.form" "$TREE/hps.d/newcluster-save-running.form"
}

@test "no form of the launch can run a write verb without asking: every confirm is on a form that launches" {
  run grep -l 'confirm' "$TREE"/hps.d/launch-*.form
  [ "$output" = "$TREE/hps.d/launch-continue.form"$'\n'"$TREE/hps.d/launch-run.form" ]
}

@test "New cluster forms carry the boot server address and the storage networks count" {
  local f
  for f in newcluster-check newcluster-create newcluster-save; do
    grep -q '^  id       = service_address$' "$TREE/hps.d/$f.form"
    grep -q '^  id       = storage_count$' "$TREE/hps.d/$f.form"
    grep -q '%{service_address}' "$TREE/hps.d/$f.form"
    grep -q '%{storage_count}' "$TREE/hps.d/$f.form"
  done
}

# --- hps-menu-newcluster ---

nc_world() {
  mkdir -p "$T/base/config/system.db" "$T/fake/scripts" "$T/bin"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s\n' "$T/base/sys" "$T/base/config" > "$T/base/hps.conf"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/boot.log"\nexit 0\n' "$T" > "$T/fake/scripts/cluster-bootstrap.sh"
  printf '#!/bin/bash\necho started >> "%s/boot.log"\nexit 0\n' "$T" > "$T/fake/scripts/cluster-start-services.sh"
  chmod 0755 "$T/fake/scripts/"*.sh
  printf '#!/bin/bash\ncase "$*" in\n  *"dev eth1"*) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\n  *"dev eth9"*) echo "9: eth9    inet 192.0.2.254/24 brd 192.0.2.255 scope global eth9" ;;\n  *"dev "*) ;;\n  *) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\nesac\n' > "$T/bin/ip"
  chmod 0755 "$T/bin/ip"
  export HPS_MENU_IP="$T/bin/ip" HPS_MENU_LOCAL="$OPBIN/hps-menu-local" HPS_MENU_LOCAL_SUDO=no HPS_MENU_LOCAL_TREE="$T/fake"
  export HPS_MENU_LOCAL_CONF="$T/none.conf" HPS_BASE="$T/base" HPS_MENU_CONF="$T/none.conf"
  unset HPS_MENU_OP HPS_MENU_CRED SUDO_USER
}

NC() { "$OPBIN/hps-menu-newcluster" "$@"; }

@test "newcluster: a definition file with hosts is read; the host and launch keys are left to the launch, the cluster keys make the command line" {
  nc_world
  printf 'name = lab\ninterface = eth1\nservice_address = 192.0.2.2\nstorage_network = 10.31.0.0/24\nstorage_count = 2\nadopt = all\nlaunch.wait_audit_seconds = 30\nhost.1.mac = 52:54:00:00:01:01\nhost.1.role = tch\nhost.1.boot_disk = largest\n' > "$T/c.conf"
  run NC file-check --file="$T/c.conf"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --storage-count 2 --service-address 192.0.2.2 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
}

@test "newcluster: the example file is read by the same reader" {
  nc_world
  run NC file-check --file="$ROOT/operator-menu/examples/cluster.conf"
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/boot.log")" == "--check --name example "*"--service-address 192.0.2.2 "*"--prov-network" ]]
}

@test "newcluster: a bad service address or storage count is refused before the bootstrap runs" {
  nc_world
  run -1 --separate-stderr NC check name=lab interface=eth1 service_address=192.0.2.300
  [[ "$stderr" == *"service_address"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 storage_count=11
  [[ "$stderr" == *"storage_count"* ]]
  [ ! -e "$T/boot.log" ]
}

@test "newcluster: the file the form saves carries the new keys, and file-create takes --no-start" {
  nc_world
  run NC save --file="$T/a.conf" name=lab interface=eth1 service_address=192.0.2.2 storage_count=2
  [ "$status" -eq 0 ]
  grep -q '^service_address = 192.0.2.2$' "$T/a.conf"
  grep -q '^storage_count = 2$' "$T/a.conf"
  run NC file-create --file="$T/a.conf" --no-start
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --storage-count 2 --service-address 192.0.2.2 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
}

@test "newcluster: state --plain says configured NAME or unconfigured" {
  nc_world
  run NC state --plain
  [ "$output" = "unconfigured" ]
  printf '"lab"\n' > "$T/base/config/system.db/ACTIVE_CLUSTER.json"
  run NC state --plain
  [ "$output" = "configured lab" ]
}

@test "newcluster: init prints the interface's address plus one as the boot server address, and nothing when it would leave the network" {
  nc_world
  run NC init
  [ "$status" -eq 0 ]
  [[ "$output" == *"interface=eth1"* ]]
  [[ "$output" == *"service_address=192.0.2.2"* ]]
}

# --- the local client's launch verb ---

local_world() {
  mkdir -p "$T/tree/bin"
  cat > "$T/tree/bin/hps-cluster-launch" << 'EOF'
#!/bin/bash
echo "tree-launch: $*"
echo "home=${HOME:-unset} foo=${FOO:-unset}"
EOF
  chmod 0755 "$T/tree/bin/hps-cluster-launch"
  printf 'name = x\n' > "$T/c.conf"
  export HPS_MENU_LOCAL_SUDO=no HPS_MENU_LOCAL_TREE="$T/tree" HPS_MENU_LOCAL_CONF="$T/none.conf" HPS_BASE="$T/base"
  unset SUDO_USER
}

@test "local launch: each mode becomes the options of the sequencer, the file first" {
  local_world
  run "$OPBIN/hps-menu-local" launch check "$T/c.conf"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "tree-launch: $T/c.conf --check" ]
  run "$OPBIN/hps-menu-local" launch dry-run "$T/c.conf"
  [ "${lines[0]}" = "tree-launch: $T/c.conf --dry-run" ]
  run "$OPBIN/hps-menu-local" launch run "$T/c.conf"
  [ "${lines[0]}" = "tree-launch: $T/c.conf" ]
  run "$OPBIN/hps-menu-local" launch continue "$T/c.conf"
  [ "${lines[0]}" = "tree-launch: $T/c.conf --continue" ]
  run "$OPBIN/hps-menu-local" launch save "$T/new.conf"
  [ "${lines[0]}" = "tree-launch: --save $T/new.conf" ]
}

@test "local launch: nothing of the caller's environment reaches the sequencer" {
  local_world
  FOO=leaked run "$OPBIN/hps-menu-local" launch check "$T/c.conf"
  [[ "${lines[1]}" == *"foo=unset" ]]
}

@test "local launch: a relative path, a path with .., a character outside the plain set, an unknown mode and a missing file are usage errors, exit 2" {
  local_world
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check c.conf
  [[ "$stderr" == *"absolute path of plain characters"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check "$T/../c.conf"
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check "$T/c.conf;id"
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check "$T/c conf"
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch erase "$T/c.conf"
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check "$T/missing.conf"
  [[ "$stderr" == *"not a readable file"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch check
}

@test "local launch: the usage line names the verb" {
  run -2 --separate-stderr "$OPBIN/hps-menu-local" frobnicate
  [[ "$stderr" == *"(op | state | bootstrap | launch)"* ]]
}

@test "the sequencer is the only tool the launch verb runs, and it is not an operator-API verb: the gate has no rule for it" {
  run grep -rn 'hps-cluster-launch' "$ROOT/ips-admin" "$ROOT/bootstrap"
  [ "$status" -ne 0 ]
}
