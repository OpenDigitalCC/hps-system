#!/usr/bin/env bats
#
# New cluster and the first Hosts actions of the HPS Console TUI: hps-menu-newcluster (the answers, the exact
# bootstrap command line built from them, validation, the definition file), scripts/cluster-bootstrap.sh --check
# (the validation-only mode), the pick-lists of the role form, and the forms' command lines. The bootstrap script
# is a fake that records its arguments in the tests that build a command; --check is the real script, with no
# registry and no network. The interface is read from a fake `ip`.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  TREE="$ROOT/operator-menu/hps"
  FAKE="$ROOT/scripts/tests/data/operator-menu/fake-hps-op"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/home" "$T/log" "$T/base/config/system.db" "$T/fake/scripts" "$T/bin"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s\n' "$T/base/sys" "$T/base/config" > "$T/base/hps.conf"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/boot.log"\nexit 0\n' "$T" > "$T/fake/scripts/cluster-bootstrap.sh"
  printf '#!/bin/bash\necho started >> "%s/boot.log"\nexit 0\n' "$T" > "$T/fake/scripts/cluster-start-services.sh"
  chmod 0755 "$T/fake/scripts/"*.sh
  # a fake ip: eth1 has 192.0.2.1/24, eth2 has none, eth3 has 198.51.100.7/25
  printf '#!/bin/bash\ncase "$*" in\n  *"dev eth1"*) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\n  *"dev eth3"*) echo "5: eth3    inet 198.51.100.7/25 brd 198.51.100.127 scope global eth3" ;;\n  *"dev "*) ;;\n  *) echo "1: lo    inet 127.0.0.1/8 scope host lo"; echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1"; echo "5: eth3    inet 198.51.100.7/25 scope global eth3" ;;\nesac\n' > "$T/bin/ip"
  chmod 0755 "$T/bin/ip"
  export HOME="$T/home"
  export HPS_MENU_IP="$T/bin/ip"
  export HPS_MENU_LOCAL="$OPBIN/hps-menu-local"
  export HPS_MENU_LOCAL_SUDO=no
  export HPS_MENU_LOCAL_TREE="$T/fake"
  export HPS_MENU_LOCAL_CONF="$T/none.conf"
  export HPS_BASE="$T/base"
  export HPS_MENU_CONF="$T/none.conf"
  export FAKE_OP_LOG="$T/log"
  unset HPS_MENU_OP HPS_MENU_CRED SUDO_USER
}

NC() { "$OPBIN/hps-menu-newcluster" "$@"; }

@test "the sample answers build the exact command of the bootstrap script" {
  run NC check name=lab description='Lab cluster' dns_domain=lab.test interface=eth1 dhcp_range_size=100 storage=yes storage_cidr=10.31.0.0/24
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain lab.test --description Lab cluster --storage-network 10.31.0.0/24 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
  [[ "${lines[1]}" == "scripts/cluster-bootstrap.sh --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain lab.test --description 'Lab cluster' --storage-network 10.31.0.0/24 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]]
}

@test "the defaults: DNS domain cluster.local, a range of 100, the old storage defaults, the description left to the script" {
  run NC check name=lab interface=eth1
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
}

@test "no storage network, an explicit range, and a /25 network read from the interface" {
  run NC check name=lab interface=eth3 storage=no dhcp_range_size=20
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth3 --network 198.51.100.0/25 --ips-ip 198.51.100.7 --dhcp-range 198.51.100.107-198.51.100.126 --dns-domain cluster.local --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
  rm "$T/boot.log"
  run NC check name=lab interface=eth1 dhcp_range=192.0.2.100-192.0.2.199
  [[ "$(cat "$T/boot.log")" == *"--dhcp-range 192.0.2.100-192.0.2.199 "* ]]
}

@test "create builds the same command, with --start by default, and says what it did" {
  run NC create name=lab interface=eth1
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = $'--name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network\nstarted' ]
  [[ "$output" == *"The cluster lab is created and its services are started."* ]]
  rm "$T/boot.log"
  run NC create name=lab interface=eth1 start_services=no
  [ "$(cat "$T/boot.log")" = "--name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
  [[ "$output" == *"its services are not started"* ]]
}

@test "validation: what the form refuses before the script runs" {
  run -1 --separate-stderr NC check interface=eth1
  [[ "$stderr" == *"name the cluster"* ]]
  run -1 --separate-stderr NC check name=lab
  [[ "$stderr" == *"name the interface"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth2
  [[ "$stderr" == *"eth2 has no IPv4 address"* ]]
  [[ "$stderr" == *"does not give an interface an address"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 dhcp_range_size=0
  [[ "$stderr" == *"positive number"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 dhcp_range_size=300
  [[ "$stderr" == *"does not fit"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 dhcp_range=nonsense
  [[ "$stderr" == *"START-END"* ]]
  run -1 --separate-stderr NC check name=lab interface='eth1;id'
  [[ "$stderr" == *"not an interface name"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 storage=maybe
  [[ "$stderr" == *"yes or no"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 colour=red
  [[ "$stderr" == *"not an answer"* ]]
  run -1 --separate-stderr NC create name=lab interface=eth1 start_services=perhaps
  [[ "$stderr" == *"start_services is yes or no"* ]]
  [ ! -e "$T/boot.log" ]
}

@test "a check that the script refuses is shown with its text and its exit status" {
  printf '#!/bin/bash\necho "cluster-bootstrap: invalid cluster name" >&2\nexit 1\n' > "$T/fake/scripts/cluster-bootstrap.sh"
  run --separate-stderr NC check name=lab interface=eth1
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"invalid cluster name"* ]]
  [[ "$output" == *"Check failed (exit 1)"* ]]
}

@test "when a cluster exists, check and create say so and name it, and run nothing" {
  printf '"lab"\n' > "$T/base/config/system.db/ACTIVE_CLUSTER.json"
  run -3 NC create name=other interface=eth1
  [[ "$output" == *"A cluster already exists: lab."* ]]
  run NC state
  [ "$status" -eq 0 ]
  [[ "$output" == "A cluster already exists: lab. "* ]]
  [ ! -e "$T/boot.log" ]
}

@test "state with no cluster says so" {
  run NC state
  [[ "$output" == "This boot server has no cluster yet."* ]]
}

@test "the file round trip: the form's answers saved, read back, give the same command" {
  run NC save --file="$T/answers.conf" name=lab description='Lab cluster' dns_domain=lab.test interface=eth1 dhcp_range_size=50 storage=no start_services=yes
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$T/answers.conf")" = "600" ]
  [ "$(grep -v '^#' "$T/answers.conf")" = $'name = lab\ndescription = Lab cluster\ndns_domain = lab.test\ninterface = eth1\ndhcp_range_size = 50\nstorage_network = none\nstart_services = yes' ]
  run NC file-check --file="$T/answers.conf"
  [ "$status" -eq 0 ]
  local from_file
  from_file="$(cat "$T/boot.log")"
  rm "$T/boot.log"
  NC check name=lab description='Lab cluster' dns_domain=lab.test interface=eth1 dhcp_range_size=50 storage=no > /dev/null
  [ "$from_file" = "$(cat "$T/boot.log")" ]
  rm "$T/boot.log"
  run NC file-create --file="$T/answers.conf"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = $'--name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.205-192.0.2.254 --dns-domain lab.test --description Lab cluster --onboard-new-machines offer --audit-max-concurrent 5 --prov-network\nstarted' ]
}

@test "a file written by hand: comments, spacing, a given network and address, and a refusal of an unknown key or a repeat" {
  printf '# by hand\n\nname=lab\n  interface = eth2\nnetwork = 203.0.113.0/24\nips_ip = 203.0.113.1\nstorage_network = none\n' > "$T/hand.conf"
  run NC file-check --file="$T/hand.conf"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth2 --network 203.0.113.0/24 --ips-ip 203.0.113.1 --dhcp-range 203.0.113.155-203.0.113.254 --dns-domain cluster.local --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]
  printf 'name = lab\ncolour = red\n' > "$T/bad.conf"
  run -1 --separate-stderr NC file-check --file="$T/bad.conf"
  [[ "$stderr" == *"'colour' is not a key of the definition file"* ]]
  printf 'name = a\nname = b\n' > "$T/bad2.conf"
  run -1 --separate-stderr NC file-check --file="$T/bad2.conf"
  [[ "$stderr" == *"given twice"* ]]
  run -1 --separate-stderr NC file-check --file="$T/missing.conf"
  [[ "$stderr" == *"not a readable file"* ]]
}

@test "init offers the interface when one has an address and only then" {
  export HPS_MENU_NEWCLUSTER_PICK="$OPBIN/hps-menu-pick"
  run NC init
  [ -z "$output" ]
  printf '#!/bin/bash\necho "3: eth1    inet 192.0.2.1/24 scope global eth1"\n' > "$T/bin/ip1"
  chmod 0755 "$T/bin/ip1"
  HPS_MENU_IP="$T/bin/ip1" run NC init
  [ "$output" = $'interface=eth1\nservice_address=192.0.2.2' ]
}

# --- the real script's validation-only mode ---

@test "cluster-bootstrap.sh --check accepts good answers, prints the plan and writes nothing" {
  run --separate-stderr "$ROOT/scripts/cluster-bootstrap.sh" --check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain lab.test --description 'Lab cluster' --storage-network 10.31.0.0/24
  [ "$status" -eq 0 ]
  [[ "$output" == "check: the arguments are accepted; nothing was written"* ]]
  [[ "$output" == *"DHCP range         192.0.2.155-192.0.2.254 (100 addresses)"* ]]
  [[ "$output" == *"static range       192.0.2.10-192.0.2.154"* ]]
  [[ "$output" == *"storage network    10.31.0.0/24"* ]]
}

@test "cluster-bootstrap.sh --check refuses what a run refuses, and loads no registry" {
  HPS_BASE="$T/nowhere" run --separate-stderr "$ROOT/scripts/cluster-bootstrap.sh" --check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.1-192.0.2.50
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"contains the IPS address"* ]]
  HPS_BASE="$T/nowhere" run --separate-stderr "$ROOT/scripts/cluster-bootstrap.sh" --check --name 'bad name' --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.100-192.0.2.150
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"invalid cluster name"* ]]
  [ ! -e "$T/nowhere" ]
}

# --- the pick-lists of the role form ---

@test "hps-menu-pick: held machines, pins, the synced OS releases, the default OS" {
  export HPS_MENU_OP="$FAKE"
  run "$OPBIN/hps-menu-pick" held
  [ "$output" = '[{"descr":"audited 2026-12-15T10:00:00Z","value":"52:54:00:aa:00:09"},{"descr":"not audited yet","value":"52:54:00:aa:00:0a"}]' ]
  run "$OPBIN/hps-menu-pick" pins
  [ "$output" = '[{"descr":"audit node-cnh (latest)","value":"pin-20261201"}]' ]
  run "$OPBIN/hps-menu-pick" os
  [ "$output" = '[{"descr":"starter 26.05.1","value":"x86_64:nixos:26.05"}]' ]
  run "$OPBIN/hps-menu-pick" default-os
  [ "$output" = "x86_64:nixos:26.05" ]
}

@test "hps-menu-pick: the interfaces with an IPv4 address, and no default OS when the call fails" {
  run "$OPBIN/hps-menu-pick" interfaces
  [ "$output" = '[{"descr":"192.0.2.1/24","value":"eth1"},{"descr":"198.51.100.7/25","value":"eth3"}]' ]
  FAKE_OP_EXIT=1 HPS_MENU_OP="$FAKE" run "$OPBIN/hps-menu-pick" default-os
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# --- the forms ---

@test "the New cluster forms: the fields of the first questions, in order, with the old defaults" {
  local f="$TREE/hps.d/newcluster-create.form"
  run grep -E '^  id ' "$f"
  [ "$output" = $'  id       = name\n  id       = description\n  id       = dns_domain\n  id       = interface\n  id       = service_address\n  id       = dhcp_range_size\n  id       = dhcp_range\n  id       = storage\n  id       = storage_cidr\n  id       = storage_count\n  id       = start_services\n  id       = onboard_new_machines\n  id       = audit_max_concurrent' ]
  grep -q 'default  = const:cluster.local' "$f"
  grep -q 'default  = const:100' "$f"
  grep -q 'default  = const:10.31.0.0/24' "$f"
  grep -q 'default  = const:offer' "$f"
  grep -q 'default  = const:5' "$f"
  grep -q 'list_cmd = json(value=value,descr=descr):single-val:hps-menu-pick interfaces' "$f"
  grep -q '^action { run(argv,confirm,log):hps-menu-newcluster create%{name}%{description}%{dns_domain}%{interface}%{service_address}%{dhcp_range_size}%{dhcp_range}%{storage}%{storage_cidr}%{storage_count}%{start_services}%{onboard_new_machines}%{audit_max_concurrent} }$' "$f"
  grep -q '^action { run(argv):hps-menu-newcluster check%{name}' "$TREE/hps.d/newcluster-check.form"
  ! grep -q confirm "$TREE/hps.d/newcluster-check.form"
  grep -q 'run(argv,confirm,log):hps-menu-newcluster file-create%{HPS_FILE}' "$TREE/hps.d/newcluster-file-create.form"
}

@test "the role form: held machine, role, profile, OS, pin, override; it asks first and calls the assign helper" {
  local f="$TREE/hps.d/host-role.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-hosts assign %{MAC}%{TYPE}%{PROFILE}%{OS}%{PIN}%{OVERRIDE} }$' "$f"
  grep -q 'list_cmd = json(value=value,descr=descr):single-val:hps-menu-pick roles$' "$f"
  grep -q 'list_cmd = json(value=value,descr=descr):single-val:hps-menu-pick profiles$' "$f"
  run grep -c 'const:single-val:"SCH"' "$f"
  [ "$output" = "0" ]
  grep -q 'list_cmd = json(value=value,descr=descr):single-val:hps-menu-pick held' "$f"
  grep -q '^init { command: hps-menu-hosts role-init }$' "$f"
  HPS_MENU_HOSTS_PICK=/bin/echo run "$OPBIN/hps-menu-hosts" role-init
  [ "$output" = "OS=default-os" ]
  grep -q 'option   = --type' "$f"
  grep -q 'option   = --profile' "$f"
  grep -q 'option   = --os' "$f"
  grep -q 'option   = --pin' "$f"
  grep -q 'option   = --override' "$f"
}

@test "forget: a dry run form and a form that asks first" {
  grep -q '^action { run(argv):hps-menu-op hps-onboard forget %{HOST} --dry-run }$' "$TREE/hps.d/host-forget-check.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-op hps-onboard forget %{HOST} }$' "$TREE/hps.d/host-forget.form"
}

@test "Held machines says what the list holds, then lists them with whether the audit is stored" {
  export HPS_MENU_HOSTS_OP="$FAKE"
  run "$OPBIN/hps-menu-hosts" held
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "A held machine is adopted and audited and waits here for a role."* ]]
  [[ "$output" != *"is not built"* ]]
  [ "${lines[2]}" = "fake-op: hps-onboard list" ]
  grep -q 'action = run(argv):hps-menu-hosts held' "$TREE/hps-hosts.menu/30-held.item"
  run -2 --separate-stderr "$OPBIN/hps-menu-hosts" other
}

@test "the role command line, as the form builds it, passes the ips-admin gate" {
  # the gate is the real one; the tool is a stub that prints its arguments
  mkdir -p "$T/base/sys/bin"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$T/base/sys/bin/hps-onboard"
  chmod 0755 "$T/base/sys/bin/hps-onboard"
  printf '#!/bin/bash\nexit 0\n' > "$T/bin/logger"
  chmod 0755 "$T/bin/logger"
  export HPS_MENU_OP=local HPS_MENU_LOCAL_TREE="$ROOT" HPS_MENU_LOCAL_PATH="$T/bin:/usr/bin:/bin"
  run "$OPBIN/hps-menu-op" hps-onboard assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05
  [ "$status" -eq 0 ]
  [ "$output" = "tool=hps-onboard args=assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05" ]
  run "$OPBIN/hps-menu-op" hps-onboard forget sch-001 --dry-run
  [ "$output" = "tool=hps-onboard args=forget sch-001 --dry-run" ]
}
