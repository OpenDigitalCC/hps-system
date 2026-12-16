#!/usr/bin/env bats
#
# Define and launch a cluster in the HPS Console (docs/OPERATOR-MENU.md): the menu and its forms, the Define form's init and pick-list (the machines
# the boot server has seen, with a proposed class), the definition file the form writes (read back by the launch's own parser), the refusal to
# overwrite, and the launch verbs by cluster name (check the plan, launch in the background, progress, restart) through the local client. The
# product is a stand-in (scripts/tests/data/operator-menu/fake-hps-op) and a stand-in for the sequencer where only the arguments matter; the
# detached start itself, and the progress reader, are tested against the real sequencer in t/605-cluster-launch-console.t.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  TREE="$ROOT/operator-menu/hps"
  T="$BATS_TEST_TMPDIR"
  FAKE="$ROOT/scripts/tests/data/operator-menu/fake-hps-op"
  mkdir -p "$T/log" "$T/home" "$T/base/config/system.db" "$T/bin" "$T/tree/bin"
  export HOME="$T/home"
  export FAKE_OP_LOG="$T/log"
  export HPS_MENU_NEWCLUSTER_OP="$FAKE"
  export HPS_MENU_LAUNCH_DIR="$T/base/launch"
  export HPS_MENU_LOCAL="$OPBIN/hps-menu-local" HPS_MENU_LOCAL_SUDO=no HPS_MENU_LOCAL_TREE="$T/tree"
  export HPS_MENU_LOCAL_CONF="$T/none.conf" HPS_BASE="$T/base" HPS_MENU_CONF="$T/none.conf"
  unset HPS_MENU_OP HPS_MENU_CRED SUDO_USER
  printf '#!/bin/bash\ncase "$*" in\n  *"dev eth1"*) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\n  *"dev "*) ;;\n  *) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\nesac\n' > "$T/bin/ip"
  chmod 0755 "$T/bin/ip"
  export HPS_MENU_IP="$T/bin/ip"
}

NC() { "$OPBIN/hps-menu-newcluster" "$@"; }

# the real sequencer, for the writer
real_tree() { export HPS_MENU_LOCAL_TREE="$ROOT"; }

# a stand-in for the sequencer that prints how it was called
fake_tree() {
  cat > "$T/tree/bin/hps-cluster-launch" << 'EOF'
#!/bin/bash
echo "tree-launch: $*"
# the local client rebuilds the environment: the status to end with is a file beside this one
if [ -f "$(dirname "$0")/exit-code" ]; then
  exit "$(cat "$(dirname "$0")/exit-code")"
fi
exit 0
EOF
  chmod 0755 "$T/tree/bin/hps-cluster-launch"
  mkdir -p "$T/base/launch"
  printf 'name = lab\n' > "$T/base/launch/lab.conf"
}

# parse(FILE): the launch's own parser; prints the number of faults, the roles of the hosts, then the faults
parse() {
  perl -I"$ROOT/lib/perl" -MHPS::ClusterLaunch -e '
    my ( $d, $e ) = HPS::ClusterLaunch::parse_file( $ARGV[0] );
    print scalar( @{$e} ), " ", join( ",", map { $_->{role} } @{ $d->{hosts} } ), "\n";
    print "$_\n" for @{$e};' "$1"
}

# --- the menu and its forms ---

@test "the top menu opens Define and launch a cluster, between New cluster and Cluster settings" {
  grep -q 'descr  = Define and launch a cluster' "$TREE/hps.menu/15-define-launch.item"
  grep -q 'action = menu:hps-define' "$TREE/hps.menu/15-define-launch.item"
  [ "$(ls "$TREE/hps.menu" | tr '\n' ' ')" = "05-waiting.item 10-new-cluster.item 15-define-launch.item 20-settings.item 30-manage.item definition " ]
}

@test "the define menu: the machines seen, define, where the files are, show, check the plan, launch, progress, restart, then the way back" {
  run grep -h 'action' "$TREE"/hps-define.menu/*.item
  [ "$output" = $'  action = run(argv):hps-menu-newcluster define-seen\n  action = form:hps.d/console-define\n  action = run(argv):hps-menu-newcluster run-where\n  action = form:hps.d/console-show\n  action = form:hps.d/console-plan\n  action = form:hps.d/console-start\n  action = form:hps.d/console-progress\n  action = form:hps.d/console-restart\n  action = menu:hps' ]
}

@test "the Define form asks nine questions and the file, the machines and the replace; it writes no cluster, so it asks no confirm" {
  local f="$TREE/hps.d/console-define.form"
  run grep -h '^  id  ' "$f"
  [ "$output" = $'  id       = name\n  id       = dns_domain\n  id       = interface\n  id       = service_address\n  id       = dhcp_range_size\n  id       = storage_network\n  id       = pool\n  id       = storage_machines\n  id       = compute_machines\n  id       = replace' ]
  grep -q '^init { command: hps-menu-newcluster define-init }$' "$f"
  grep -q '^action { run(argv):hps-menu-newcluster define%{name}%{dns_domain}%{interface}%{service_address}%{dhcp_range_size}%{storage_network}%{pool}%{storage_machines}%{compute_machines}%{replace} }$' "$f"
  [ "$(grep -c 'multi-val:hps-menu-newcluster define-machines' "$f")" = 2 ]
  grep -q 'Lines you set by hand in an existing file' "$f"
  grep -q 'are kept and listed in the output' "$f"
  grep -q '/srv/launch/NAME.conf' "$f"
  run grep -q 'confirm' "$f"
  [ "$status" -eq 1 ]
}

@test "the forms that start or discard a launch ask first and log; the restart asks for the word; the reads do not" {
  grep -q '^action { run(argv,confirm,log):hps-menu-newcluster run-start%{name} }$' "$TREE/hps.d/console-start.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-newcluster run-restart%{name}%{word} }$' "$TREE/hps.d/console-restart.form"
  grep -q 'option   = --confirm=' "$TREE/hps.d/console-restart.form"
  grep -q 'the word restart' "$TREE/hps.d/console-restart.form"
  run grep -l 'confirm' "$TREE"/hps.d/console-*.form
  [ "$output" = "$TREE/hps.d/console-restart.form"$'\n'"$TREE/hps.d/console-start.form" ]
  grep -q '^action { run(argv):hps-menu-newcluster run-check%{name} }$' "$TREE/hps.d/console-plan.form"
  grep -q '^action { run(argv):hps-menu-newcluster run-progress%{name} }$' "$TREE/hps.d/console-progress.form"
  grep -q '^action { run(argv):hps-menu-newcluster run-show%{name} }$' "$TREE/hps.d/console-show.form"
}

@test "the start form says it runs in the background and goes on when the menu is closed" {
  grep -q 'starts the launch in the background' "$TREE/hps.d/console-start.form"
  grep -q 'closed' "$TREE/hps.d/console-start.form"
}

@test "the path of a cluster launched with no machines is said in the Launch and Progress forms" {
  grep -q 'A cluster$' "$TREE/hps.d/console-start.form" || grep -q 'A cluster launched with no machines goes on after Define lists them' "$TREE/hps.d/console-start.form"
  grep -q 'launched with no machines it says to Define again and Launch' "$TREE/hps.d/console-progress.form"
}

# --- the Define form's init and pick-list ---

@test "define-init: no file yet, the interface and the service address as New cluster gives them, the machines seen with a class each" {
  run NC define-init
  [ "$status" -eq 0 ]
  [[ "$output" == *"interface=eth1"* ]]
  [[ "$output" == *"service_address=192.0.2.2"* ]]
  [[ "$output" == *"replace=no"* ]]
  # the held machine whose audit found disks for a pool is storage-class; offered machines and a held machine with no audit are compute-class
  [[ "$output" == *"storage_machines=52:54:00:aa:00:09"* ]]
  [[ "$output" == *"compute_machines=52:54:00:aa:01:01,52:54:00:aa:01:02,52:54:00:aa:00:0a"* ]]
}

@test "define-init: nothing seen, no machine fields" {
  FAKE_OP_NONE=1 FAKE_OP_EXIT=1 run NC define-init
  [ "$status" -eq 0 ]
  [[ "$output" != *"_machines="* ]]
}

@test "define-init: the one file there is is re-opened as the defaults, and the machines of the file keep their class" {
  mkdir -p "$T/base/launch"
  cat > "$T/base/launch/lab.conf" << 'EOF'
name = lab
dns_domain = lab.test
interface = eth1
service_address = 192.0.2.7
dhcp_range_size = 50
storage_network = none
host.1.mac = 52:54:00:aa:01:01
host.1.role = sch-layer
host.1.pool = tank
host.2.mac = 52:54:00:aa:00:09
host.2.role = tch
EOF
  run NC define-init
  [ "$status" -eq 0 ]
  [[ "$output" == *"name=lab"* ]]
  [[ "$output" == *"dns_domain=lab.test"* ]]
  [[ "$output" == *"service_address=192.0.2.7"* ]]
  [[ "$output" == *"dhcp_range_size=50"* ]]
  [[ "$output" == *"storage_network=none"* ]]
  [[ "$output" == *"pool=tank"* ]]
  [[ "$output" == *"replace=yes"* ]]
  [[ "$output" == *"storage_machines=52:54:00:aa:01:01"* ]]
  [[ "$output" == *"compute_machines=52:54:00:aa:00:09,52:54:00:aa:01:02,52:54:00:aa:00:0a"* ]]
}

@test "define-init: two files are not guessed between, so the form opens on the defaults" {
  mkdir -p "$T/base/launch"
  printf 'name = a\n' > "$T/base/launch/a.conf"
  printf 'name = b\n' > "$T/base/launch/b.conf"
  run NC define-init
  [[ "$output" != *"name="* ]]
  [[ "$output" == *"replace=no"* ]]
}

@test "define-machines: the pick-list is JSON, a MAC and what is known of it" {
  run NC define-machines
  [ "$status" -eq 0 ]
  [ "$(jq -r 'map(.value)|join(",")' <<< "$output")" = "52:54:00:aa:00:09,52:54:00:aa:00:0a,52:54:00:aa:01:01,52:54:00:aa:01:02" ]
  [[ "$(jq -r '.[2].descr' <<< "$output")" == "192.0.2.55  Dell Inc. PowerEdge R640  (offered, not audited)" ]]
  [[ "$(jq -r '.[0].descr' <<< "$output")" == "(held, audited: 2 disk(s) for a pool)" ]]
}

@test "define-seen: each machine with its proposed class, and a plain word when none is seen" {
  run NC define-seen
  [ "$status" -eq 0 ]
  [[ "$output" == *"4 machine(s) seen."* ]]
  [[ "$output" == *"52:54:00:aa:00:09"*"proposed: storage-class"* ]]
  [[ "$output" == *"the audit found 2 disk(s) for a pool"* ]]
  FAKE_OP_NONE=1 FAKE_OP_EXIT=1 run NC define-seen
  [ "$status" -eq 0 ]
  [[ "$output" == *"has seen no machine yet"* ]]
}

@test "the calls the init and the pick-list make are reads: offered, list and roles" {
  NC define-init > /dev/null
  run jq -r '.[0] + " " + .[1]' "$T/log/argv.jsonl"
  [[ "$output" == *"hps-onboard offered"* ]]
  [[ "$output" == *"hps-onboard list"* ]]
  [[ "$output" == *"hps-onboard roles"* ]]
  run grep -E 'assign|adopt|ignore|forget' "$T/log/argv.jsonl"
  [ "$status" -ne 0 ]
}

# --- the file Define writes ---

@test "define: the file is written where the launch looks, and the launch's own parser accepts it" {
  real_tree
  run NC define name=lab dns_domain=lab.test interface=eth1 service_address=192.0.2.2 dhcp_range_size=100 storage_network=10.31.0.0/24 \
    storage_machines=52:54:00:aa:00:09 compute_machines=52:54:00:aa:01:01,52:54:00:aa:01:02
  [ "$status" -eq 0 ]
  [[ "$output" == *"The cluster lab: 2 compute-class and 1 storage-class machine(s)."* ]]
  [[ "$output" == *"bsl-001 at 192.0.2.154"* ]]
  [[ "$output" == *"The file is $T/base/launch/lab.conf"* ]]
  [[ "$output" == *"Next: Check the plan, then Launch."* ]]
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 tch,tch,sch-layer" ]
  [ "$(stat -c %a "$T/base/launch/lab.conf")" = 600 ]
  grep -q '^name = lab$' "$T/base/launch/lab.conf"
  grep -q '^service_address = 192.0.2.2$' "$T/base/launch/lab.conf"
  grep -q '^host.3.address = 192.0.2.154$' "$T/base/launch/lab.conf"
  grep -q '^host.3.name = bsl-001$' "$T/base/launch/lab.conf"
  grep -q '^# launch.wait_vm = 2700$' "$T/base/launch/lab.conf"
}

@test "define: two storage-class machines get the top of the free part of the network, downwards, and never the service address" {
  real_tree
  run NC define name=lab interface=eth1 service_address=192.0.2.153 storage_machines=52:54:00:aa:00:09,52:54:00:aa:00:0a
  [ "$status" -eq 0 ]
  grep -q '^host.1.address = 192.0.2.154$' "$T/base/launch/lab.conf"
  grep -q '^host.1.name = bsl-001$' "$T/base/launch/lab.conf"
  grep -q '^host.2.address = 192.0.2.152$' "$T/base/launch/lab.conf"
  grep -q '^host.2.name = bsl-002$' "$T/base/launch/lab.conf"
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 sch-layer,sch-layer" ]
}

@test "define: a pool that is not the cluster name is written for the storage-class machines" {
  real_tree
  run NC define name=lab interface=eth1 pool=tank storage_machines=52:54:00:aa:00:09
  [ "$status" -eq 0 ]
  grep -q '^host.1.pool = tank$' "$T/base/launch/lab.conf"
}

@test "define: the answers are New cluster's answers, so a bad one is refused before anything is written" {
  real_tree
  run -1 --separate-stderr NC define name=lab interface=eth1 service_address=192.0.2.300
  [[ "$stderr" == *"service_address"* ]]
  run -1 --separate-stderr NC define name=lab interface=eth1 storage_machines=nonsense
  [[ "$stderr" == *"not a MAC address"* ]]
  run -1 --separate-stderr NC define name=lab interface=eth1 storage_machines=52:54:00:aa:00:09 compute_machines=52:54:00:aa:00:09
  [[ "$stderr" == *"in both lists"* ]]
  run -1 --separate-stderr NC define name='bad name' interface=eth1
  [[ "$stderr" == *"not a cluster name"* ]]
  run -1 --separate-stderr NC define interface=eth1
  [[ "$stderr" == *"name the cluster"* ]]
  run -1 --separate-stderr NC define name=lab interface=eth1 colour=red
  [[ "$stderr" == *"not an answer of this form"* ]]
  [ ! -e "$T/base/launch/lab.conf" ]
}

@test "define: an existing file is not overwritten without Replace; with it, the old file is kept" {
  real_tree
  run NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:01
  [ "$status" -eq 0 ]
  cp "$T/base/launch/lab.conf" "$T/first.conf"
  run NC define name=lab interface=eth1 dns_domain=other.test
  [ "$status" -eq 3 ]
  [[ "$output" == *"exists. Define writes the whole file anew and keeps this one as lab.conf.previous: set Replace to yes"* ]]
  [[ "$output" == *"open it with an editor"* ]]
  cmp "$T/base/launch/lab.conf" "$T/first.conf"
  run NC define name=lab interface=eth1 dns_domain=other.test replace=yes
  [ "$status" -eq 0 ]
  cmp "$T/base/launch/lab.conf.previous" "$T/first.conf"
  grep -q '^dns_domain = other.test$' "$T/base/launch/lab.conf"
}

@test "define: a file defined, opened again, and defined again with its own defaults is the same file" {
  real_tree
  run NC define name=lab interface=eth1 dns_domain=lab.test service_address=192.0.2.2 storage_machines=52:54:00:aa:00:09 compute_machines=52:54:00:aa:01:01
  [ "$status" -eq 0 ]
  cp "$T/base/launch/lab.conf" "$T/first.conf"
  FAKE_OP_NONE=1 FAKE_OP_EXIT=1 run NC define-init
  [[ "$output" == *"storage_machines=52:54:00:aa:00:09"* ]]
  [[ "$output" == *"compute_machines=52:54:00:aa:01:01"* ]]
  run NC define name=lab interface=eth1 dns_domain=lab.test service_address=192.0.2.2 dhcp_range_size=100 storage_network=10.31.0.0/24 storage_machines=52:54:00:aa:00:09 compute_machines=52:54:00:aa:01:01 replace=yes
  [ "$status" -eq 0 ]
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 tch,sch-layer" ]
}

@test "define: the machine fields take several arguments or one list, as ccfe gives them" {
  real_tree
  run NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:01 compute_machines=52:54:00:aa:01:02 compute_machines=52:54:00:aa:0a:0a,52:54:00:aa:0b:0b
  [ "$status" -eq 0 ]
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 tch,tch,tch,tch" ]
}

@test "define: no machine is no fault, and the output says the cluster alone is defined" {
  real_tree
  run NC define name=lab interface=eth1
  [ "$status" -eq 0 ]
  [[ "$output" == *"No machine is listed: the cluster alone is defined."* ]]
  [[ "$output" == *"Define again (it lists them) and Launch again, which goes on with them."* ]]
}

@test "define again: what a person set by hand in the file is kept, each line is listed, and no commented default is written beside it" {
  real_tree
  run NC define name=lab interface=eth1 dns_domain=lab.test service_address=192.0.2.2
  [ "$status" -eq 0 ]
  printf 'launch.wait_vm = 5400\nlaunch.ips_image_archive = ec0d1425a193\nlaunch.wait_audit_seconds = 900\nlaunch.key_server = http://192.0.2.9:7500\ndescription = The lab\naudit_max_concurrent = 7\n' >> "$T/base/launch/lab.conf"
  run NC define name=lab interface=eth1 dns_domain=lab.test service_address=192.0.2.2 compute_machines=52:54:00:aa:01:01 storage_machines=52:54:00:aa:00:09 replace=yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"kept from the file: launch.wait_vm = 5400"* ]]
  [[ "$output" == *"kept from the file: launch.ips_image_archive = ec0d1425a193"* ]]
  [[ "$output" == *"kept from the file: launch.wait_audit_seconds = 900"* ]]
  [[ "$output" == *"kept from the file: launch.key_server = http://192.0.2.9:7500"* ]]
  [[ "$output" == *"kept from the file: description = The lab"* ]]
  [[ "$output" == *"kept from the file: audit_max_concurrent = 7"* ]]
  grep -q '^launch.wait_vm = 5400$' "$T/base/launch/lab.conf"
  grep -q '^description = The lab$' "$T/base/launch/lab.conf"
  run grep -E '^# (launch.wait_vm|launch.wait_audit_seconds|launch.ips_image_archive|launch.key_server|description|audit_max_concurrent) =' "$T/base/launch/lab.conf"
  [ "$status" -ne 0 ]
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 tch,sch-layer" ]
  grep -q '^launch.wait_vm = 5400$' "$T/base/launch/lab.conf.previous"
}

@test "define again: a machine still listed keeps its lines at its new number, a machine no longer listed is dropped and said" {
  real_tree
  run NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:01 storage_machines=52:54:00:aa:00:09
  [ "$status" -eq 0 ]
  sed -i -e 's/^host.2.name = .*/host.2.name = store-a/' -e 's/^host.2.address = .*/host.2.address = 192.0.2.140/' "$T/base/launch/lab.conf"
  printf 'host.2.boot_disk = sdb\nhost.1.name = web\n' >> "$T/base/launch/lab.conf"
  run NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:01,52:54:00:aa:01:02 storage_machines=52:54:00:aa:00:09 replace=yes
  [ "$status" -eq 0 ]
  # the menu hands the name and the address on as the machine's own, so they are not a line the form did not ask
  grep -q '^host.3.name = store-a$' "$T/base/launch/lab.conf"
  [[ "$output" == *"kept from the file: host.3.boot_disk = sdb (machine 52:54:00:aa:00:09)"* ]]
  [[ "$output" == *"kept from the file: host.1.name = web (machine 52:54:00:aa:01:01)"* ]]
  grep -q '^host.3.address = 192.0.2.140$' "$T/base/launch/lab.conf"
  grep -q '^host.3.boot_disk = sdb$' "$T/base/launch/lab.conf"
  grep -q '^host.1.name = web$' "$T/base/launch/lab.conf"
  run parse "$T/base/launch/lab.conf"
  [ "${lines[0]}" = "0 tch,tch,sch-layer" ]
  run NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:02 replace=yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"dropped from the file: host.3 (machine 52:54:00:aa:00:09) is no longer listed:"* ]]
  [[ "$output" == *"dropped from the file: host.1 (machine 52:54:00:aa:01:01) is no longer listed: host.1.role = tch, host.1.name = web"* ]]
}

@test "define again: a line the launch's parser refuses fails the Define with its message and writes nothing" {
  real_tree
  run NC define name=lab interface=eth1
  [ "$status" -eq 0 ]
  printf 'launch.wait_vm = soon\n' >> "$T/base/launch/lab.conf"
  cp "$T/base/launch/lab.conf" "$T/first.conf"
  run --separate-stderr NC define name=lab interface=eth1 compute_machines=52:54:00:aa:01:01 replace=yes
  [ "$status" -ne 0 ]
  [[ "$stderr" == *"launch.wait_vm"* ]]
  cmp "$T/base/launch/lab.conf" "$T/first.conf"
}

@test "define: no password, token or credential is in the file" {
  real_tree
  NC define name=lab interface=eth1 storage_machines=52:54:00:aa:00:09 > /dev/null
  run grep -iE 'password|token|secret' "$T/base/launch/lab.conf"
  [ "$status" -ne 0 ]
}

# --- the local client: the verbs by cluster name ---

@test "local launch define: the options of the writer, the file in the launch directory, nothing else" {
  fake_tree
  rm -f "$T/base/launch/lab.conf"
  run "$OPBIN/hps-menu-local" launch define lab --replace --set name=lab --set interface=eth1 --machine 52:54:00:aa:01:01=compute
  [ "$status" -eq 0 ]
  [ "$output" = "tree-launch: --define $T/base/launch/lab.conf --replace --set name=lab --set interface=eth1 --machine 52:54:00:aa:01:01=compute" ]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch define lab --force yes
  [[ "$stderr" == *"is not open here"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch define lab --set 'x;id'
  [[ "$stderr" == *"plain characters"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch define lab --set
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch define 'a b'
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch define ../lab
}

@test "local launch: start is the sequencer in the background, restart discards the record, status reads, check by name is the plain launch of the file" {
  fake_tree
  run "$OPBIN/hps-menu-local" launch start lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --detach" ]
  run "$OPBIN/hps-menu-local" launch restart lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --detach --restart" ]
  run "$OPBIN/hps-menu-local" launch status lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --status" ]
  run "$OPBIN/hps-menu-local" launch dry-run lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --dry-run" ]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch start lab extra
  [[ "$stderr" == *"takes no argument after the name"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch start missing
  [[ "$stderr" == *"Define the cluster first"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" launch start ../lab
}

@test "local launch: the exit status of the sequencer is passed on (3: refused, as when a launch already runs)" {
  fake_tree
  echo 3 > "$T/tree/bin/exit-code"
  run "$OPBIN/hps-menu-local" launch start lab
  [ "$status" -eq 3 ]
}

# --- the launch items of the Console ---

@test "run-check, run-start, run-progress: the local client's verb on the cluster's file" {
  fake_tree
  run NC run-check --name=lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --dry-run" ]
  run NC run-start --name=lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --detach" ]
  run NC run-progress --name=lab
  [ "$output" = "tree-launch: $T/base/launch/lab.conf --status" ]
}

@test "run-start: a launch that is already running is the sequencer's refusal, passed on with its exit status" {
  fake_tree
  echo 3 > "$T/tree/bin/exit-code"
  run NC run-start --name=lab
  [ "$status" -eq 3 ]
}

@test "run-restart: without the word, nothing is run; with it, the sequencer runs with --restart" {
  fake_tree
  run NC run-restart --name=lab
  [ "$status" -eq 3 ]
  [[ "$output" == *"Type the word restart"* ]]
  [[ "$output" != *"tree-launch"* ]]
  run NC run-restart --name=lab --confirm=yes
  [ "$status" -eq 3 ]
  [[ "$output" != *"tree-launch"* ]]
  run NC run-restart --name=lab --confirm=restart
  [ "$status" -eq 0 ]
  [[ "$output" == *"tree-launch: $T/base/launch/lab.conf --detach --restart"* ]]
}

@test "run-*: a name that is not a cluster name is refused, a cluster with no file is told to be defined" {
  fake_tree
  run -1 --separate-stderr NC run-start --name='lab;id'
  [[ "$stderr" == *"not a cluster name"* ]]
  run -1 --separate-stderr NC run-start
  [[ "$stderr" == *"name the cluster"* ]]
  run -2 --separate-stderr NC run-start --name=nofile
  [[ "$stderr" == *"Define the cluster first"* ]]
}

@test "run-show prints the file and says to edit it by hand; run-where lists the files" {
  fake_tree
  run NC run-show --name=lab
  [ "$status" -eq 0 ]
  [[ "$output" == "$T/base/launch/lab.conf"$'\n\nname = lab'* ]]
  [[ "$output" == *"Edit the file with any editor"* ]]
  run NC run-where
  [ "$status" -eq 0 ]
  [[ "$output" == *"Definition files are in $T/base/launch"* ]]
  [[ "$output" == *"$T/base/launch/lab.conf"* ]]
  [[ "$output" == *"Edit one with any editor"* ]]
  rm -f "$T/base/launch/lab.conf"
  run NC run-where
  [[ "$output" == *"No file there yet"* ]]
}

@test "name-init: the one file there is names the cluster" {
  fake_tree
  run NC name-init
  [ "$output" = "name=lab" ]
}

@test "the usage line of the helper lists the new verbs" {
  run -2 --separate-stderr NC frobnicate
  [[ "$stderr" == *"define-init"* ]]
  [[ "$stderr" == *"run-progress"* ]]
}
