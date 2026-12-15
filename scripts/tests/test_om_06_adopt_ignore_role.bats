#!/usr/bin/env bats
#
# Adopt or ignore, audit, then role in the HPS Console TUI (docs/OPERATOR-MENU.md, "New machines, adopt, ignore and
# the role"): the Hosts items and forms, the pick-lists, the offered and roles screens, the override of the audit's
# eligibility, the two New cluster answers, and the way the local client admits the new verbs. The product is a fake
# operator client (scripts/tests/data/operator-menu/fake-hps-op) that answers the verbs of docs/OPERATOR.md "Adopt,
# audit, role" from fixtures: nothing reaches a cluster. The gate tests are t/601-operator-menu-gate.t and
# t/602-operator-menu-adopt-gate.t.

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
  printf '#!/bin/bash\ncase "$*" in\n  *"dev eth1"*) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\n  *) echo "3: eth1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eth1" ;;\nesac\n' > "$T/bin/ip"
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
  export HPS_MENU_HOSTS_OP="$FAKE"
  export HPS_MENU_PICK_OP="$FAKE"
  unset HPS_MENU_OP HPS_MENU_CRED SUDO_USER FAKE_OP_MODE FAKE_OP_NONE
}

HOSTS() { "$OPBIN/hps-menu-hosts" "$@"; }
PICK() { "$OPBIN/hps-menu-pick" "$@"; }
NC() { "$OPBIN/hps-menu-newcluster" "$@"; }
argv() { sed -n "${1:-1}p" "$T/log/argv.jsonl"; }

# --- the menu and the forms ---

@test "Hosts lists the new items in the order of the plan, then Held machines, the audit facts and the role" {
  run grep -h '^  descr' "$TREE"/hps-hosts.menu/*.item
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "  descr  = List of hosts and their state" ]
  [ "${lines[1]}" = "  descr  = Hosts with their names and addresses" ]
  [ "${lines[2]}" = "  descr  = New machines (offered: adopt or ignore)" ]
  [ "${lines[3]}" = "  descr  = Adopt a machine: what would happen" ]
  [ "${lines[4]}" = "  descr  = Adopt a machine (it is audited next)" ]
  [ "${lines[5]}" = "  descr  = Ignore a machine: what would happen" ]
  [ "${lines[6]}" = "  descr  = Ignore a machine (it boots from its own disk)" ]
  [ "${lines[7]}" = "  descr  = Ignored machines" ]
  [ "${lines[8]}" = "  descr  = Stop ignoring a machine: what would happen" ]
  [ "${lines[9]}" = "  descr  = Stop ignoring a machine (it is offered again)" ]
  [ "${lines[10]}" = "  descr  = Held machines (adopted, audited, waiting for a role)" ]
  [ "${lines[11]}" = "  descr  = Audit facts and possible roles of a machine" ]
  [ "${lines[12]}" = "  descr  = Choose the role of a held machine" ]
}

@test "the items run the helper that renders them, and the forms they open exist" {
  grep -q '^  action = run(argv):hps-menu-hosts offered$' "$TREE/hps-hosts.menu/22-offered.item"
  grep -q '^  action = run(argv):hps-menu-hosts offered --ignored$' "$TREE/hps-hosts.menu/27-ignored.item"
  grep -q '^  action = run(argv):hps-menu-hosts held$' "$TREE/hps-hosts.menu/30-held.item"
  local f
  for f in host-adopt-check host-adopt host-ignore-check host-ignore host-unignore-check host-unignore host-facts host-role; do
    [ -f "$TREE/hps.d/$f.form" ]
  done
}

@test "the command line of each form, as the form builds it" {
  grep -q '^action { run(argv):hps-menu-op hps-onboard adopt %{TARGET} --dry-run }$' "$TREE/hps.d/host-adopt-check.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-hosts adopt %{TARGET} }$' "$TREE/hps.d/host-adopt.form"
  grep -q '^action { run(argv):hps-menu-op hps-onboard ignore %{HOST} --dry-run }$' "$TREE/hps.d/host-ignore-check.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-op hps-onboard ignore %{HOST} }$' "$TREE/hps.d/host-ignore.form"
  grep -q '^action { run(argv):hps-menu-op hps-onboard unignore %{HOST} --dry-run }$' "$TREE/hps.d/host-unignore-check.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-op hps-onboard unignore %{HOST} }$' "$TREE/hps.d/host-unignore.form"
  grep -q '^action { run(argv):hps-menu-hosts roles %{MAC} }$' "$TREE/hps.d/host-facts.form"
  grep -q '^action { run(argv,confirm,log):hps-menu-hosts assign %{MAC}%{TYPE}%{PROFILE}%{OS}%{PIN}%{OVERRIDE} }$' "$TREE/hps.d/host-role.form"
}

@test "the pick-lists the forms use: offered and all, offered and held, ignored, held" {
  grep -q 'hps-menu-pick adoptable$' "$TREE/hps.d/host-adopt.form"
  grep -q 'hps-menu-pick adoptable$' "$TREE/hps.d/host-adopt-check.form"
  grep -q 'hps-menu-pick ignorable$' "$TREE/hps.d/host-ignore.form"
  grep -q 'hps-menu-pick ignorable$' "$TREE/hps.d/host-ignore-check.form"
  grep -q 'hps-menu-pick ignored$' "$TREE/hps.d/host-unignore.form"
  grep -q 'hps-menu-pick ignored$' "$TREE/hps.d/host-unignore-check.form"
  grep -q 'hps-menu-pick held$' "$TREE/hps.d/host-facts.form"
}

@test "the Ignore form says in the owner's words what ignore means" {
  run grep -c "later boot attempts from this server" "$TREE/hps.d/host-ignore.form"
  [ "$output" = "1" ]
  run grep -c "machine's own disk" "$TREE/hps.d/host-ignore.form"
  [ "$output" = "1" ]
}

@test "the role form: the roles and the profiles depend on the fields above them, and Override eligibility defaults to no" {
  local f="$TREE/hps.d/host-role.form"
  # the two pick-lists read the machine and the role from the form (CCFE_FIELD_MAC, CCFE_FIELD_TYPE), the way the
  # ccfe_form(5) manual gives for a list that depends on a field above it
  run grep -E 'list_cmd = json.*hps-menu-pick (roles|profiles)$' "$f"
  [ "${#lines[@]}" -eq 2 ]
  run awk '/id       = OVERRIDE/{f=1} f&&/default/{print} /^}/{f=0}' "$f"
  [ "$output" = "  default  = const:no" ]
}

# --- the pick-lists ---

@test "hps-menu-pick: offered machines with address, what the request said and when first seen" {
  run PICK offered
  [ "$status" -eq 0 ]
  [ "$output" = '[{"descr":"192.0.2.55 Dell Inc. PowerEdge R640 ABC1234 first seen 2026-12-15 10:01:00 UTC","value":"52:54:00:aa:01:01"},{"descr":"192.0.2.56 first seen 2026-12-15 10:03:00 UTC","value":"52:54:00:aa:01:02"}]' ]
  [ "$(argv 1)" = '["hps-onboard","offered","--json"]' ]
}

@test "hps-menu-pick: adoptable puts all first, and is empty when nothing is offered" {
  run PICK adoptable
  [[ "$output" == '[{"descr":"every offered machine","value":"all"},{"descr":"192.0.2.55'* ]]
  FAKE_OP_NONE=1 run PICK adoptable
  [ "$output" = '[]' ]
}

@test "hps-menu-pick: ignored machines" {
  run PICK ignored
  [ "$output" = '[{"descr":"192.0.2.77 ignored 2026-12-14 08:30:00 UTC","value":"52:54:00:aa:02:01"}]' ]
  [ "$(argv 1)" = '["hps-onboard","offered","--ignored","--json"]' ]
}

@test "hps-menu-pick: ignorable is the offered machines, then the held ones" {
  run PICK ignorable
  [ "$status" -eq 0 ]
  [[ "$output" == '[{"descr":"192.0.2.55'*'"value":"52:54:00:aa:01:01"},'*'"value":"52:54:00:aa:01:02"},{"descr":"held, audited 2026-12-15T10:00:00Z","value":"52:54:00:aa:00:09"},{"descr":"held, not audited yet","value":"52:54:00:aa:00:0a"}]' ]]
  [ "$(argv 1)" = '["hps-onboard","offered","--json"]' ]
  [ "$(argv 2)" = '["hps-onboard","list","--json"]' ]
}

@test "hps-menu-pick: roles lists the available ones the assign verb hands out, the ineligible one marked, the unavailable and the BSL left out" {
  run PICK roles 52:54:00:aa:00:09
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '[.[].value] | join(",")')" = "SCH,TCH,BASE,CNH,BLD" ]
  [ "$(printf '%s' "$output" | jq -r '.[] | select(.value=="SCH") | .descr')" = "Storage host eligible: 2 whole disks for a pool (largest 3.7 GiB)" ]
  [[ "$(printf '%s' "$output" | jq -r '.[] | select(.value=="TCH") | .descr')" == "Compute host (KVM) NOT ELIGIBLE: no hardware virtualisation"* ]]
  [[ "$(printf '%s' "$output" | jq -r '.[] | select(.value=="BLD") | .descr')" == "Image builder not checked: "* ]]
  [ "$(printf '%s' "$output" | jq -r '[.[].descr | length] | max')" -le 150 ]
  [ "$(argv 1)" = '["hps-onboard","roles","52:54:00:aa:00:09","--json"]' ]
}

@test "hps-menu-pick: roles takes the machine from the form field, as ccfe passes it" {
  CCFE_FIELD_MAC=52:54:00:aa:00:09 run PICK roles
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r 'length')" = "5" ]
}

@test "hps-menu-pick: profiles are the chosen role's, from the machine and the role fields" {
  CCFE_FIELD_MAC=52:54:00:aa:00:09 CCFE_FIELD_TYPE=CNH run PICK profiles
  [ "$output" = '[{"descr":"profile of the role Container host (podman)","value":"CONTAINER_HOST"}]' ]
  CCFE_FIELD_MAC=52:54:00:aa:00:09 CCFE_FIELD_TYPE=BLD run PICK profiles
  [[ "$output" == *'"value":"BUILDER"'* ]]
  CCFE_FIELD_MAC=52:54:00:aa:00:09 CCFE_FIELD_TYPE=DRH run PICK profiles
  [ "$output" = '[]' ]
}

@test "hps-menu-pick: no machine chosen, no role chosen, and a machine with no audit are said plainly" {
  run -2 --separate-stderr PICK roles
  [[ "$stderr" == *"choose the machine first"* ]]
  CCFE_FIELD_MAC=52:54:00:aa:00:09 run -2 --separate-stderr PICK profiles
  [[ "$stderr" == *"choose the role first"* ]]
  run -2 --separate-stderr PICK roles 'x;y'
  [[ "$stderr" == *"not a machine name or MAC"* ]]
  run -3 --separate-stderr PICK roles 52:54:00:aa:00:0a
  [[ "$stderr" == *"has not been audited"* ]]
}

# --- New machines (offered) ---

@test "New machines (offered): each machine with address, requests, vendor, product, serial, first and last seen" {
  run HOSTS offered
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 machine(s) waiting. Adopt audits a machine; Ignore sends it to its own disk."* ]]
  [[ "$output" == *"52:54:00:aa:01:01  192.0.2.55  4 boot requests"* ]]
  [[ "$output" == *"    Machine     Dell Inc. PowerEdge R640, serial ABC1234"* ]]
  [[ "$output" == *"    First seen  2026-12-15 10:01:00 UTC"* ]]
  [[ "$output" == *"    Last seen   2026-12-15 10:09:30 UTC"* ]]
  [[ "$output" == *"52:54:00:aa:01:02  192.0.2.56  1 boot request"$'\n'* ]]
  [[ "$output" != *"audits new machines at once"* ]]
  [ "$(argv 1)" = '["hps-onboard","offered","--json"]' ]
}

@test "New machines (offered): on a cluster that audits at once, one sentence says so and how to change it" {
  FAKE_OP_MODE=audit FAKE_OP_NONE=1 run HOSTS offered
  [ "$status" -eq 0 ]
  local flat
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == "New machines are audited at once on this cluster (onboard_new_machines is audit), so none wait here. "* ]]
  [[ "$flat" == *"To be asked first, set New machines to offer in Cluster settings, More cluster settings."* ]]
  [[ "$flat" == *"No machines are waiting to be adopted or ignored."* ]]
}

@test "New machines (offered): nothing waiting says so, and an offering cluster says where machines appear" {
  FAKE_OP_NONE=1 run HOSTS offered
  [[ "$output" == "No machines are waiting to be adopted or ignored."$'\n'"A machine that boots from this server and is not known to it appears here." ]]
}

@test "Ignored machines: when each was ignored" {
  run HOSTS offered --ignored
  [ "$status" -eq 0 ]
  [[ "$output" == "1 ignored machine(s). Every boot request of these goes to the machine's own disk."* ]]
  [[ "$output" == *"52:54:00:aa:02:01  192.0.2.77  9 boot requests"* ]]
  [[ "$output" == *"    Ignored     2026-12-14 08:30:00 UTC"* ]]
  [ "$(argv 1)" = '["hps-onboard","offered","--ignored","--json"]' ]
}

@test "a call that fails is shown with its status, not as an empty list" {
  FAKE_OP_EXIT=4 run --separate-stderr HOSTS offered
  [ "$status" -eq 4 ]
  [[ "$stderr" == *"could not be read (exit 4)"* ]]
}

# --- Adopt ---

@test "Adopt: runs hps-onboard adopt, then one line says the machine is audited next and where to watch" {
  run HOSTS adopt 52:54:00:aa:01:01
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "fake-op: hps-onboard adopt 52:54:00:aa:01:01" ]
  [ "${lines[1]}" = "Adopted. Each machine is audited next: watch under Hosts, Held machines." ]
  [ "$(argv 1)" = '["hps-onboard","adopt","52:54:00:aa:01:01"]' ]
  run HOSTS adopt all
  [ "$(argv 2)" = '["hps-onboard","adopt","all"]' ]
}

@test "Adopt: a refusal is passed on and the 'audited next' line is not printed" {
  FAKE_OP_EXIT=3 run HOSTS adopt 52:54:00:aa:01:01
  [ "$status" -eq 3 ]
  [[ "$output" != *"audited next"* ]]
  run -2 --separate-stderr HOSTS adopt 'a b'
  [[ "$stderr" == *"name the machine"* ]]
  run -2 --separate-stderr HOSTS adopt
}

# --- Held machines ---

@test "Held machines: what the list holds, then hps-onboard list, which says for each whether its audit is stored" {
  run HOSTS held
  [ "${lines[0]}" = "A held machine is adopted and audited and waits here for a role. AUDIT says whether its audit is stored;" ]
  [ "${lines[2]}" = "fake-op: hps-onboard list" ]
}

# --- Audit facts and possible roles ---

@test "the roles screen: facts first, then one entry per role, all within 80 columns" {
  run HOSTS roles 52:54:00:aa:00:09
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "Machine 52:54:00:aa:00:09, state HELD" ]]
  [[ "$output" == *"FACTS FROM THE AUDIT"* ]]
  [[ "$output" == *"  Machine         Dell Inc. PowerEdge R640, serial ABC1234"* ]]
  [[ "$output" == *"40 logical"* ]]
  [[ "$output" == *"  Virtualisation  NO (no vmx or svm: no KVM guests)"* ]]
  [[ "$output" == *"  Memory          128.0 GiB"* ]]
  [[ "$output" == *"  Disks           3, 2 usable for a pool"* ]]
  [[ "$output" == *"    sda       447.1 GiB  ssd     INTEL SSDSC2KB48"* ]]
  [[ "$output" == *"    sdb         3.6 TiB  hdd     ST4000NM0035"* ]]
  [[ "$output" == *"not usable for a pool: read-only, removable or on USB"* ]]
  [[ "$output" == *"    eno1     1000 Mb/s"* ]]
  [[ "$output" == *"    eno2     link down or speed unknown"* ]]
  [[ "$output" == *"  GPU             NVIDIA Corporation GP107 [GeForce GTX 1050]"* ]]
  [[ "$output" == *"hw-disks=3 (audit)"* ]]
  [[ "$output" == *"hw-nvme (audit)"* ]]
  [[ "$output" == *"rack-7 (set)"* ]]
  [[ "$output" == *"  Storage host (SCH)             AVAILABLE ELIGIBLE"* ]]
  [[ "$output" == *"  Compute host (KVM) (TCH)       AVAILABLE NOT ELIGIBLE"* ]]
  [[ "$output" == *"  Image builder (BLD)            AVAILABLE NOT CHECKED"* ]]
  [[ "$output" == *"  Docker host (TCH)              NOT BUILT -"* ]]
  [[ "$output" == *"  Disaster recovery host (DRH)   NOT BUILT -"* ]]
  [[ "$output" == *"      no hardware virtualisation (neither vmx nor svm in the CPU flags):"* ]]
  [[ "$output" == *"      not designed yet"* ]]
  # the facts come before the roles
  [[ "${output%%ROLES*}" == *"Virtualisation"* ]]
  local l
  while IFS= read -r l; do
    [ "${#l}" -le 80 ]
  done <<< "$output"
  [ "$(argv 1)" = '["hps-onboard","roles","52:54:00:aa:00:09","--json"]' ]
}

@test "the roles screen: a machine with no audit gets the product's refusal and its status" {
  run --separate-stderr HOSTS roles 52:54:00:aa:00:0a
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"has not been audited"* ]]
  [ -z "$output" ]
}

# --- Choose the role: the override ---

@test "assign: override no sends the plain assign, with no --override-eligibility" {
  run HOSTS assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05 --override no
  [ "$status" -eq 0 ]
  [ "$output" = "fake-op: hps-onboard assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05" ]
  [ "$(wc -l < "$T/log/argv.jsonl")" -eq 1 ]
}

@test "assign: a pin is passed on; an ineligible role with override no is left to the product to refuse" {
  run HOSTS assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --pin pin-20261201 --override no
  [ "$output" = "fake-op: hps-onboard assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --pin pin-20261201" ]
  FAKE_OP_EXIT=3 run HOSTS assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --override no
  [ "$status" -eq 3 ]
}

@test "assign: override yes names the failed requirement, then sends --override-eligibility" {
  run HOSTS assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --override yes
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "Override: the audit rules out TCH (Compute host (KVM)): no hardware"* ]]
  local flat
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == *"The role is assigned anyway and the decision is logged."* ]]
  [[ "$output" == *"fake-op: hps-onboard assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --override-eligibility" ]]
}

@test "assign: override yes on a role the audit allows says the override changes nothing" {
  run HOSTS assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05 --override yes
  [[ "${lines[0]}" == "Override: the audit allows the role; the override changes nothing." ]]
}

@test "assign: the default is no, and a value that is not yes or no, or an argument that is not plain, is refused" {
  run HOSTS assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05
  [[ "$output" != *"--override-eligibility"* ]]
  run -2 --separate-stderr HOSTS assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05 --override maybe
  [[ "$stderr" == *"yes or no"* ]]
  run -2 --separate-stderr HOSTS assign 52:54:00:aa:00:09 --type 'SCH;id' --profile STARTER --os x86_64:nixos:26.05
  [[ "$stderr" == *"plain values"* ]]
  run -2 --separate-stderr HOSTS assign 52:54:00:aa:00:09 --profile STARTER --os x86_64:nixos:26.05
  [[ "$stderr" == *"needs --type"* ]]
  run -2 --separate-stderr HOSTS assign 52:54:00:aa:00:09 --type SCH --profile STARTER --os x86_64:nixos:26.05 --force yes
}

# --- Cluster settings ---

@test "More cluster settings holds New machines and Audits at once, with the catalogue's defaults" {
  local f="$TREE/hps.d/settings-more-check.form"
  grep -q 'id       = onboard_new_machines' "$f"
  grep -q 'id       = audit_max_concurrent' "$f"
  grep -q 'list_cmd = const:single-val:"offer","audit"' "$f"
  grep -q 'option   = audit_max_concurrent=' "$f"
  grep -q '%{onboard_new_machines}%{audit_max_concurrent} }$' "$TREE/hps.d/settings-more-apply.form"
  grep -q '%{onboard_new_machines}%{audit_max_concurrent} }$' "$TREE/hps.d/settings-more-save.form"
}

# --- New cluster ---

@test "New cluster: the two answers reach the bootstrap command; the defaults are offer and 5" {
  run NC check name=lab interface=eth1 onboard_new_machines=audit audit_max_concurrent=0
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain cluster.local --storage-network 10.31.0.0/24 --onboard-new-machines audit --audit-max-concurrent 0 --prov-network" ]
  rm "$T/boot.log"
  run NC check name=lab interface=eth1
  [[ "$(cat "$T/boot.log")" == *" --onboard-new-machines offer --audit-max-concurrent 5 --prov-network" ]]
}

@test "New cluster: bad values are refused before the script runs" {
  run -1 --separate-stderr NC check name=lab interface=eth1 onboard_new_machines=sometimes
  [[ "$stderr" == *"offer or audit"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 audit_max_concurrent=1001
  [[ "$stderr" == *"0 to 1000"* ]]
  run -1 --separate-stderr NC check name=lab interface=eth1 audit_max_concurrent=-1
  [[ "$stderr" == *"0 to 1000"* ]]
  [ ! -e "$T/boot.log" ]
}

@test "New cluster: create says where a new machine appears, by the answer" {
  run NC create name=lab interface=eth1
  [[ "$output" == *"waits under Hosts, New machines (offered), to be adopted or ignored."* ]]
  run NC create name=lab interface=eth1 onboard_new_machines=audit
  [[ "$output" == *"is audited at once, and then waits under Hosts, Held machines, for a role."* ]]
}

@test "New cluster: the file round trip carries the two keys" {
  run NC save --file="$T/answers.conf" name=lab interface=eth1 onboard_new_machines=audit audit_max_concurrent=7
  [ "$status" -eq 0 ]
  [ "$(grep -v '^#' "$T/answers.conf")" = $'name = lab\ninterface = eth1\nonboard_new_machines = audit\naudit_max_concurrent = 7' ]
  run NC file-check --file="$T/answers.conf"
  [ "$status" -eq 0 ]
  local from_file
  from_file="$(cat "$T/boot.log")"
  rm "$T/boot.log"
  NC check name=lab interface=eth1 onboard_new_machines=audit audit_max_concurrent=7 > /dev/null
  [ "$from_file" = "$(cat "$T/boot.log")" ]
  [[ "$from_file" == *" --onboard-new-machines audit --audit-max-concurrent 7 --prov-network" ]]
  printf 'name = lab\ninterface = eth1\naudit_max_concurrent = lots\n' > "$T/bad.conf"
  run -1 --separate-stderr NC file-check --file="$T/bad.conf"
  [[ "$stderr" == *"0 to 1000"* ]]
}

@test "New cluster: the forms hold the two fields, with their defaults, and send them" {
  local f
  for f in newcluster-check newcluster-create newcluster-save; do
    grep -q 'id       = onboard_new_machines' "$TREE/hps.d/$f.form"
    grep -q 'id       = audit_max_concurrent' "$TREE/hps.d/$f.form"
    grep -q 'default  = const:offer' "$TREE/hps.d/$f.form"
    grep -q 'default  = const:5' "$TREE/hps.d/$f.form"
    grep -q '%{onboard_new_machines}%{audit_max_concurrent}' "$TREE/hps.d/$f.form"
  done
}

@test "the local client opens the two bootstrap options and nothing else new" {
  export HPS_MENU_OP=local
  run "$OPBIN/hps-menu-local" bootstrap check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --onboard-new-machines offer --audit-max-concurrent 5
  [ "$status" -eq 0 ]
  [ "$(cat "$T/boot.log")" = "--check --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1 --dhcp-range 192.0.2.155-192.0.2.254 --onboard-new-machines offer --audit-max-concurrent 5" ]
  run -2 --separate-stderr "$OPBIN/hps-menu-local" bootstrap check --force yes
  [[ "$stderr" == *"not open here"* ]]
}

# --- the local client and the gate ---

@test "the local client admits every new verb form the menu uses, and keeps the reads open while frozen" {
  mkdir -p "$T/base/sys/bin" "$T/base/hps-config"
  printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\n' > "$T/base/sys/bin/hps-onboard"
  chmod 0755 "$T/base/sys/bin/hps-onboard"
  printf '#!/bin/bash\nexit 0\n' > "$T/bin/logger"
  chmod 0755 "$T/bin/logger"
  export HPS_MENU_OP=local HPS_MENU_LOCAL_TREE="$ROOT" HPS_MENU_LOCAL_PATH="$T/bin:/usr/bin:/bin"
  local v
  for v in "offered --json" "offered --ignored --json" "adopt all" "adopt 52:54:00:aa:01:01 --dry-run" "ignore 52:54:00:aa:01:01" \
           "ignore 52:54:00:aa:01:01 --dry-run" "unignore 52:54:00:aa:02:01" "unignore 52:54:00:aa:02:01 --dry-run" \
           "roles 52:54:00:aa:00:09 --json" "assign 52:54:00:aa:00:09 --type TCH --profile STARTER --os x86_64:nixos:26.05 --override-eligibility"; do
    # shellcheck disable=SC2086
    run "$OPBIN/hps-menu-op" hps-onboard $v
    [ "$status" -eq 0 ] || { echo "not admitted: $v ($output)"; false; }
    [ "$output" = "tool=hps-onboard args=$v" ]
  done
  : > "$T/base/hps-config/FREEZE"
  : > "$T/base/config/FREEZE"
  for v in "offered --json" "roles 52:54:00:aa:00:09 --json" "list --json"; do
    # shellcheck disable=SC2086
    run "$OPBIN/hps-menu-op" hps-onboard $v
    [ "$status" -eq 0 ] || { echo "frozen read refused: $v ($output)"; false; }
  done
  for v in "adopt all" "ignore 52:54:00:aa:01:01" "unignore 52:54:00:aa:02:01"; do
    # shellcheck disable=SC2086
    run "$OPBIN/hps-menu-op" hps-onboard $v
    [ "$status" -ne 0 ] || { echo "frozen write admitted: $v"; false; }
  done
}
