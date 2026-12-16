#!/usr/bin/env bats
#
# Management actions in the HPS Console TUI (docs/OPERATOR-MENU.md, "Management actions"): the menus that lead to the
# forms, the pick-lists (tenants, logins, scopes, defined workloads), the helper hps-menu-manage (the first line that
# names a target, a definition file sent as the input of the call, the allocation of a tenant, the login that is shown
# once), and the local client admitting every verb form. The product is a fake operator client
# (scripts/tests/data/operator-menu/fake-hps-op): nothing reaches a cluster. The command line of every form and the
# gate's answer to each verb are in t/603-operator-menu-manage-gate.t.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  TREE="$ROOT/operator-menu/hps"
  FAKE="$ROOT/scripts/tests/data/operator-menu/fake-hps-op"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/home" "$T/log" "$T/base/config/system.db" "$T/base/sys/bin" "$T/base/hps-config" "$T/bin"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s\n' "$T/base/sys" "$T/base/config" > "$T/base/hps.conf"
  export HOME="$T/home"
  export HPS_MENU_LOCAL="$OPBIN/hps-menu-local"
  export HPS_MENU_LOCAL_SUDO=no
  export HPS_MENU_LOCAL_CONF="$T/none.conf"
  export HPS_BASE="$T/base"
  export HPS_MENU_CONF="$T/none.conf"
  export FAKE_OP_LOG="$T/log"
  export HPS_MENU_MANAGE_OP="$FAKE"
  export HPS_MENU_PICK_OP="$FAKE"
  unset HPS_MENU_OP HPS_MENU_CRED SUDO_USER FAKE_OP_MODE FAKE_OP_NONE FAKE_OP_EXIT
}

MANAGE() { "$OPBIN/hps-menu-manage" "$@"; }
PICK() { "$OPBIN/hps-menu-pick" "$@"; }
argv() { sed -n "${1:-1}p" "$T/log/argv.jsonl"; }

# a gate with stub tools: each prints its name and arguments; the tenant login tool also prints a marker
gate_setup() {
  local t
  for t in hps-bmc hps-node hps-storage hps-workload hps-maintenance hps-tenant-admin hps-bootstrap; do
    printf '#!/bin/bash\necho "tool=${0##*/} args=$*"\nif [ "${1:-}" = login-issue ]; then echo "cred = SECRET-LOGIN-MARKER-0002"; fi\nif [ "${1:-}" = define ]; then cat > "%s/define.in"; fi\n' "$T" > "$T/base/sys/bin/$t"
    chmod 0755 "$T/base/sys/bin/$t"
  done
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/logger.log"\nexit 0\n' "$T" > "$T/bin/logger"
  chmod 0755 "$T/bin/logger"
  export HPS_MENU_OP=local HPS_MENU_LOCAL_TREE="$ROOT" HPS_MENU_LOCAL_PATH="$T/bin:/usr/bin:/bin"
  unset HPS_MENU_MANAGE_OP
}

# --- the menus ---

@test "Hosts leads to Power and Drain; Manage and status leads to Maintenance and Tenants" {
  grep -q '^  action = menu:hps-power$' "$TREE/hps-hosts.menu/80-power.item"
  grep -q '^  action = menu:hps-drain$' "$TREE/hps-hosts.menu/85-drain.item"
  grep -q '^  action = menu:hps-maint$' "$TREE/hps-manage.menu/45-maintenance.item"
  grep -q '^  action = menu:hps-tenants$' "$TREE/hps-manage.menu/46-tenants.item"
  run grep -h '^  descr' "$TREE"/hps-manage.menu/*.item
  [ "${lines[0]}" = "  descr  = Status" ]
  [ "${lines[1]}" = "  descr  = Hosts" ]
  [ "${lines[2]}" = "  descr  = Storage" ]
  [ "${lines[3]}" = "  descr  = Workloads" ]
  [ "${lines[4]}" = "  descr  = Maintenance" ]
  [ "${lines[5]}" = "  descr  = Tenants" ]
  [ "${lines[6]}" = "  descr  = Issues and logs" ]
}

@test "the Manage and status text says that items which change the cluster say so and ask first" {
  run grep -c "asks before it acts" "$TREE/hps-manage.menu/definition"
  [ "$output" = "1" ]
  run grep -c "change nothing" "$TREE/hps-manage.menu/definition"
  [ "$output" = "1" ]
}

@test "Power: state, on, off, force off, host VMs; the text says what is closed to the operator role" {
  run grep -h '^  descr' "$TREE"/hps-power.menu/*.item
  [ "${lines[0]}" = "  descr  = Power state of a host" ]
  [ "${lines[1]}" = "  descr  = Power on a host" ]
  [ "${lines[2]}" = "  descr  = Power off a host cleanly" ]
  [ "${lines[3]}" = "  descr  = Force a host off through its BMC" ]
  [ "${#lines[@]}" -eq 5 ]
  run grep -c "off, reset, pxe-once and identify are closed to the" "$TREE/hps-power.menu/definition"
  [ "$output" = "1" ]
  run grep -c "power it off, then power it on" "$TREE/hps-power.menu/definition"
  [ "$output" = "1" ]
}

@test "every start, stop and resume of a host VM, every drain and every storage change has a check item beside it" {
  local f
  for f in drain undrain wl-start wl-stop wl-restart wl-create wl-destroy wl-define st-up st-down st-legout st-legback; do
    [ -f "$TREE/hps.d/manage-$f-check.form" ]
    [ -f "$TREE/hps.d/manage-$f.form" ]
    run grep -c -- '^action .* --dry-run }$' "$TREE/hps.d/manage-$f-check.form"
    [ "$output" = "1" ]
  done
  # a host VM verb is a dry run unless --apply: its check form has none, the form has it
  for f in hostvm-start hostvm-stop hostvm-resume; do
    [ -f "$TREE/hps.d/manage-$f-check.form" ]
    run grep -c -- '--apply' "$TREE/hps.d/manage-$f-check.form"
    [ "$output" = "0" ]
    run grep -c -- '^action .* --apply }$' "$TREE/hps.d/manage-$f.form"
    [ "$output" = "1" ]
  done
  # the verbs that have no dry run have no check form
  for f in power-on power-off power-forceoff maint-open maint-close tenant-set tenant-unset tenant-revoke tenant-issue; do
    [ ! -e "$TREE/hps.d/manage-$f-check.form" ]
  done
}

@test "no dry run: the form says so in its text" {
  local f
  for f in power-on power-off power-forceoff maint-open tenant-set tenant-unset tenant-revoke; do
    grep -q 'no dry run\|NO DRY RUN' "$TREE/hps.d/manage-$f.form"
  done
}

@test "every form asks first when it writes; a check and a read do not; the login form writes no command log" {
  local f
  for f in "$TREE"/hps.d/manage-*.form; do
    case "$f" in
      *-check.form | *-status.form | *-list.form | *-volumes.form | *-show.form | *-logins.form)
        run grep -q 'confirm' "$f"
        [ "$status" -eq 1 ] ;;
      *-issue.form) grep -q '^action { run(argv,confirm):hps-menu-manage login-issue ' "$f" ;;
      *) grep -q '^action { run(argv,confirm,log):' "$f" ;;
    esac
  done
}

@test "the destroy form says the disks are destroyed, and Forget defaults to no" {
  local f="$TREE/hps.d/manage-wl-destroy.form"
  grep -q 'THE MACHINES AND THEIR DISKS ARE DESTROYED' "$f"
  run awk '/id       = FORGET/{f=1} f&&/type/{print} /^}/{f=0}' "$f"
  [ "$output" = "  type     = BOOLEAN" ]
  run awk '/id       = FORGET/{f=1} f&&/default/{print} /^}/{f=0}' "$f"
  [ -z "$output" ]
}

@test "no flavour verb exists in the product, so the menu defines a workload from a file and says so" {
  grep -q 'No flavour is rendered here' "$TREE/hps.d/manage-wl-define.form"
  run grep -rl "hps-flavour" "$TREE" "$OPBIN"
  [ "$status" -eq 1 ]
}

# --- the pick-lists ---

@test "hps-menu-pick: tenants, with what each may use" {
  run PICK tenants
  [ "$status" -eq 0 ]
  [ "$output" = '[{"descr":"5 workloads, 16384 MiB memory, 8 vcpus, 200 GiB disk","value":"acme"},{"descr":"2 workloads, 4096 MiB memory, 2 vcpus, 40 GiB disk","value":"zeta"}]' ]
  [ "$(argv 1)" = '["hps-tenant-admin","list","--json"]' ]
}

@test "hps-menu-pick: logins of every tenant, of the tenant given and of the tenant chosen in the form" {
  run PICK logins
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '[.[].value] | join(",")')" = "ci,dev" ]
  [ "$(printf '%s' "$output" | jq -r '.[0].descr')" = "tenant acme, issued 2025-12-15T12:00:00Z" ]
  [ "$(argv 1)" = '["hps-tenant-admin","login-list","--json"]' ]
  run PICK logins acme
  [ "$(argv 2)" = '["hps-tenant-admin","login-list","acme","--json"]' ]
  [ "$(printf '%s' "$output" | jq -r '[.[].value] | join(",")')" = "ci" ]
  CCFE_FIELD_TENANT="'acme'" run PICK logins
  [ "$(argv 3)" = '["hps-tenant-admin","login-list","acme","--json"]' ]
  run -2 --separate-stderr PICK logins 'x;y'
  [[ "$stderr" == *"not a tenant name"* ]]
}

@test "hps-menu-pick: scopes put all first, then the hosts; defined lists the stored definitions with their state" {
  run PICK scopes
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.[0] | .value + ":" + .descr')" = "all:the whole cluster" ]
  [ "$(printf '%s' "$output" | jq -r '[.[].value] | join(",")')" = "all,sch-001,52:54:00:aa:00:02,tch-001" ]
  run PICK defined
  [ "$(printf '%s' "$output" | jq -r '[.[].value] | join(",")')" = "web-1,db-1,batch-7" ]
  [ "$(printf '%s' "$output" | jq -r '.[2].descr')" = "defined demo" ]
  [ "$(argv 2)" = '["hps-workload","list","--defined","--json"]' ]
}

@test "hps-menu-pick: a failed call is passed on with its status" {
  FAKE_OP_EXIT=4 run --separate-stderr PICK tenants
  [ "$status" -eq 4 ]
  [[ "$stderr" == *"ended with status 4"* ]]
}

# --- hps-menu-manage: the first line, naming the target ---

@test "the first line names the target of each verb that stops, destroys, removes or revokes" {
  run MANAGE hps-node power-off sch-001
  [[ "${lines[0]}" == "Powering off sch-001 cleanly: its machines are stopped, its storage is"* ]]
  [ "$(argv 1)" = '["--timeout","2000","hps-node","power-off","sch-001"]' ]
  run MANAGE hps-node power-off sch-001 --restart
  [[ "${lines[0]}" == "Restarting sch-001 cleanly: "* ]]
  [ "$(argv 2)" = '["--timeout","2000","hps-node","power-off","sch-001","--restart"]' ]
  local flat
  run MANAGE hps-workload destroy web-1
  [[ "${lines[0]}" == "Destroying workload web-1. Its machines and their disks are destroyed"* ]]
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == *"Its stored definition is kept, so create can make it again."* ]]
  run MANAGE hps-workload destroy web-1 --forget
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == *"the host records of its machines are removed too."* ]]
  run MANAGE hps-workload stop web-1
  [ "${lines[0]}" = "Stopping workload web-1: its machines are shut down cleanly." ]
  run MANAGE hps-workload stop web-1 --force
  [[ "${lines[0]}" == "Forcing off workload web-1: its machines are powered off without a clean"* ]]
  run MANAGE hps-tenant-admin login-revoke acme ci
  [ "${lines[0]}" = "Revoking login ci of tenant acme. The login stops working at once." ]
  run MANAGE hps-maintenance close
  [ "${lines[0]}" = "Closing the open maintenance window." ]
}

@test "the lines are at most 78 columns, and a refusal of the product is passed on with its status" {
  run MANAGE hps-storage sch-001 pool-detach c1 ata-SSD_B
  local l
  while IFS= read -r l; do
    [ "${#l}" -le 78 ] || [[ "$l" == fake-op:* ]]
  done <<< "$output"
  FAKE_OP_EXIT=3 run MANAGE hps-workload drain tch-001
  [ "$status" -eq 3 ]
  [[ "${lines[0]}" == "Draining tch-001. The host is marked not placeable"* ]]
}

@test "a value that is not a plain token, and a name that is not an operator tool, are refused before any call" {
  run -2 --separate-stderr MANAGE hps-workload destroy 'web 1'
  [[ "$stderr" == *"not a plain value"* ]]
  run -2 --separate-stderr MANAGE hps-workload destroy 'web;id'
  run -2 --separate-stderr MANAGE 'rm' web-1
  run -2 --separate-stderr MANAGE
  [ ! -e "$T/log/argv.jsonl" ]
}

# --- define a workload from a file ---

@test "define: the file is read here and is the input of hps-workload-define; nothing of it is in an argument" {
  printf '{"name": "batch-7", "project": "demo", "vms": [], "seed": "MARKER-IN-FILE"}\n' > "$T/w.json"
  run MANAGE define batch-7 "$T/w.json"
  [ "$status" -eq 0 ]
  local flat
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == "Defining workload batch-7 from $T/w.json ("*" bytes). An existing definition is kept and the call is refused. "* ]]
  [ "$(argv 1)" = '["--input","hps-workload-define","batch-7"]' ]
  [ "$(cat "$T/log/stdin.1")" = '{"name": "batch-7", "project": "demo", "vms": [], "seed": "MARKER-IN-FILE"}' ]
  run grep -c MARKER-IN-FILE "$T/log/argv.jsonl"
  [ "$output" = "0" ]
}

@test "define: Check is --dry-run, Replace is --replace, and the input reaches the tool through the real gate" {
  printf '{"name": "batch-7"}\n' > "$T/w.json"
  run MANAGE define batch-7 "$T/w.json" --replace --dry-run
  local flat
  flat="$(printf '%s' "$output" | tr -s ' \n' '  ')"
  [[ "$flat" == "Checking the definition of workload batch-7 from $T/w.json (20 bytes). Nothing is written. "* ]]
  [ "$(argv 1)" = '["--input","hps-workload-define","batch-7","--replace","--dry-run"]' ]
  gate_setup
  run MANAGE define batch-7 "$T/w.json" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-workload args=define batch-7 --dry-run"* ]]
  [ "$(cat "$T/define.in")" = '{"name": "batch-7"}' ]
}

@test "define: a file that is missing, empty or too large, a bad name and a bad flag are refused before any call" {
  run -2 --separate-stderr MANAGE define batch-7 "$T/none.json"
  [[ "$stderr" == *"not a readable file on this machine"* ]]
  : > "$T/empty.json"
  run -2 --separate-stderr MANAGE define batch-7 "$T/empty.json"
  [[ "$stderr" == *"is empty"* ]]
  head -c 262145 /dev/zero > "$T/big.json"
  run -2 --separate-stderr MANAGE define batch-7 "$T/big.json"
  [[ "$stderr" == *"larger than 256 KiB"* ]]
  printf '{}\n' > "$T/w.json"
  run -2 --separate-stderr MANAGE define 'Batch 7' "$T/w.json"
  [[ "$stderr" == *"1 to 32 of a-z"* ]]
  run -2 --separate-stderr MANAGE define batch-7 "$T/w.json" --json
  [[ "$stderr" == *"takes only --replace and --dry-run"* ]]
  [ ! -e "$T/log/argv.jsonl" ]
}

# --- a login: shown once, never an argument, never a log ---

@test "login-issue: the notice comes first, then the login; the login is in no argument" {
  run MANAGE login-issue acme ci
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Issuing login ci for tenant acme." ]
  [[ "${lines[1]}" == "The login below is confidential. It is shown once, here."* ]]
  [[ "$output" == *"SECRET-LOGIN-MARKER-0001"* ]]
  [ "$(argv 1)" = '["hps-tenant-login-issue","acme","ci"]' ]
  run grep -c SECRET-LOGIN-MARKER "$T/log/argv.jsonl"
  [ "$output" = "0" ]
}

@test "login-issue: no file written by the menu holds the login, and no log of the menu names it" {
  run MANAGE login-issue acme ci
  [[ "$output" == *"SECRET-LOGIN-MARKER-0001"* ]]
  run grep -rl SECRET-LOGIN-MARKER "$T/home" "$T/log"
  [ "$status" -eq 1 ]
  # the wrapper and the helper keep no file and call no logger
  run grep -nE "syslog|logger|open *\( *my \\$[a-z]+, *'>>?'" "$OPBIN/hps-menu-op" "$OPBIN/hps-menu-manage"
  [ "$status" -eq 1 ]
}

@test "login-issue: the form asks first and has no log option; the instance logs no output" {
  local f="$TREE/hps.d/manage-tenant-issue.form"
  run grep '^action' "$f"
  [ "$output" = "action { run(argv,confirm):hps-menu-manage login-issue %{TENANT} %{NAME} }" ]
  # ccfe writes the output of every action when bit 64 of log_level is set; the instance sets log_level = 1
  run sed -n 's/^  log_level = \([0-9]*\)$/\1/p' "$TREE/hps.conf"
  [ "$output" = "1" ]
  [ $(( output & 64 )) -eq 0 ]
  grep -q 'THE LOGIN IS CONFIDENTIAL' "$f"
  grep -q 'writes no command log' "$f"
}

@test "login-issue through the local client and the real gate: the syslog line carries the tool and the names, not the login" {
  gate_setup
  run MANAGE login-issue acme ci
  [ "$status" -eq 0 ]
  [[ "$output" == *"SECRET-LOGIN-MARKER-0002"* ]]
  grep -q 'run tool=hps-tenant-login-issue args=acme ci' "$T/logger.log"
  grep -q 'end tool=hps-tenant-login-issue exit=0' "$T/logger.log"
  run grep -c SECRET-LOGIN-MARKER "$T/logger.log"
  [ "$output" = "0" ]
  # the stub tools of the test carry the marker in their own text; no state of the cluster or of the account does
  run grep -rl SECRET-LOGIN-MARKER "$T/home" "$T/base/config" "$T/base/hps-config" "$T/log"
  [ "$status" -eq 1 ]
}

# --- the allocation of a tenant ---

@test "tenant-set: each comma list is a repeated option, and the first line names the tenant" {
  run MANAGE tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --nets mgmt,prov --hosts tch-001 --disk-hosts sch-001,sch-002 --labels gpu
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "Setting the allocation of tenant acme. This replaces the whole allocation"* ]]
  [ "$(argv 1)" = '["hps-tenant-admin","set","acme","--mem-mib","4096","--vcpus","2","--disk-gib","40","--workloads","3","--net","mgmt","--net","prov","--host","tch-001","--disk-host","sch-001","--disk-host","sch-002","--label","gpu"]' ]
}

@test "tenant-set: the refusals are before any call" {
  run -2 --separate-stderr MANAGE tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3
  [[ "$stderr" == *"--nets is needed"* ]]
  run -2 --separate-stderr MANAGE tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --nets a
  [[ "$stderr" == *"--workloads is needed"* ]]
  run -2 --separate-stderr MANAGE tenant-set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --nets a --force yes
  [[ "$stderr" == *"tenant-set takes"* ]]
  [ ! -e "$T/log/argv.jsonl" ]
}

# --- the local client and the gate ---

@test "the local client admits every verb form of the management forms" {
  gate_setup
  printf '{"name": "batch-7"}\n' > "$T/w.json"
  local v
  for v in "hps-bmc status sch-001" "hps-bmc on sch-001" "hps-bmc force-off sch-001" "hps-node power-off sch-001 --force-after 300" \
           "hps-bootstrap host-vm-list sch-001" "hps-bootstrap host-vm-start sch-001 vm-1" "hps-bootstrap host-vm-start sch-001 vm-1 --apply" \
           "hps-bootstrap host-vm-stop sch-001 vm-1 --apply" "hps-bootstrap host-vm-resume sch-001 vm-1 --any-reason --apply" \
           "hps-workload drain tch-001 --include-nodes --migrate --dry-run" "hps-workload undrain tch-001" \
           "hps-maintenance open --reason dl360-move --scope all" "hps-maintenance close --id 20261214-001" "hps-maintenance show" \
           "hps-workload start web-1 --vm web-1-app" "hps-workload stop web-1 --force" "hps-workload restart web-1" "hps-workload create web-1 --dry-run" \
           "hps-workload destroy web-1 --forget" "hps-storage sch-001 up --dry-run" "hps-storage sch-001 down" "hps-storage sch-001 pool-detach c1 ata-SSD_B" \
           "hps-storage sch-001 pool-attach c1 ata-SSD_B --wipe" "hps-storage sch-001 zvol-list" "hps-tenant-admin list" "hps-tenant-admin show acme" \
           "hps-tenant-admin set acme --mem-mib 4096 --vcpus 2 --disk-gib 40 --workloads 3 --net mgmt --single-copy" "hps-tenant-admin unset acme" \
           "hps-tenant-admin login-list acme" "hps-tenant-admin login-revoke acme ci" "hps-tenant-login-issue acme ci"; do
    # shellcheck disable=SC2086
    run "$OPBIN/hps-menu-op" ${v%% *} ${v#* }
    [ "$status" -eq 0 ] || { echo "not admitted: $v ($output)"; false; }
  done
  run "$OPBIN/hps-menu-op" --input hps-workload-define batch-7 --dry-run < "$T/w.json"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/define.in")" = '{"name": "batch-7"}' ]
}

@test "the local client refuses what the operator role does not have: BMC off and reset, a login by the plain verb, a path" {
  gate_setup
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-bmc off sch-001
  [[ "$stderr" == *"only status, sensors, storage, list, set, select, on, console and force-off are open"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-bmc reset sch-001
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-tenant-admin login-issue acme ci
  [[ "$stderr" == *"a login is issued with hps-tenant-login-issue"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" hps-bootstrap host-vm-start sch-001 vm-1 --debs /x
  [[ "$stderr" == *"names a path on the boot server"* ]]
}

@test "frozen: the reads stay open and every write is refused with the gate's own message" {
  gate_setup
  : > "$T/base/hps-config/FREEZE"
  : > "$T/base/config/FREEZE"
  local v
  for v in "hps-bmc status sch-001" "hps-bootstrap host-vm-list sch-001" "hps-bootstrap host-vm-start sch-001 vm-1" "hps-maintenance show" "hps-storage sch-001 zvol-list" "hps-workload list --defined --json"; do
    # shellcheck disable=SC2086
    run "$OPBIN/hps-menu-op" ${v%% *} ${v#* }
    [ "$status" -eq 0 ] || { echo "frozen read refused: $v ($output)"; false; }
  done
  for v in "hps-bmc on sch-001" "hps-bmc force-off sch-001" "hps-node power-off sch-001" "hps-bootstrap host-vm-start sch-001 vm-1 --apply" \
           "hps-workload drain tch-001 --dry-run" "hps-workload start web-1" "hps-workload destroy web-1" "hps-maintenance open --reason x" "hps-maintenance close" \
           "hps-storage sch-001 up" "hps-storage sch-001 down --dry-run" "hps-tenant-admin set acme --net a" "hps-tenant-admin unset acme" "hps-tenant-login-issue acme ci"; do
    # shellcheck disable=SC2086
    run --separate-stderr "$OPBIN/hps-menu-op" ${v%% *} ${v#* }
    [ "$status" -eq 2 ] || { echo "frozen write admitted: $v"; false; }
    [[ "$stderr" == *"refused: the state is frozen"* ]]
    [[ "$output" != tool=* ]]
  done
}
