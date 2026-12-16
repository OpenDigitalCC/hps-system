#!/usr/bin/env bats
#
# Step 13 (the bootstrap layer): bootstrap/scripts/ips-op, the node script behind `hps-bootstrap ips-op HOST VERB [ARG ...]`. It runs one
# operator verb in the boot server container through `podman exec` of the gate of the operator API (ips-admin/ips-admin-exec), as the fixed
# caller `layer-host`, and returns the output and the exit code. Also the policy it applies (IPS_OP of bootstrap.conf, the new_cluster
# line of ips-seed.meta), the line ips-status prints about it, and `bootstrap-ips-net --allow-op | --deny-op`. podman and systemctl are
# shims that record their argv; each refusal is shown to have run nothing.

load bsl2_helpers
bats_require_minimum_version 1.5.0

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/ips-op"
  I="$ROOT/bootstrap/scripts/ips-op-input"
  STATE="$TEST_DIR/state"
  mkdir -p "$STATE"
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' 'IPS_ADDRESS=192.0.2.5' > "$TEST_DIR/persist/bootstrap.conf"
  printf 'new_cluster=lab2\nseeded=2026-12-09T08:00:00Z\n' > "$STATE/ips-seed.meta"
  : > "$TEST_DIR/storage.conf"
  : > "$TEST_DIR/ips-store-used"
  echo running > "$TEST_DIR/cstate"
  printf 'one\ntwo\n' > "$TEST_DIR/exec.out"
  : > "$TEST_DIR/exec.err"
  echo 0 > "$TEST_DIR/exec.rc"
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
# a shim: every call is recorded one argument per field, joined by |, with the storage configuration it was given
{ printf '%s' "podman"; for a in "$@"; do printf '|%s' "$a"; done; printf ' CSC=%s\n' "${CONTAINERS_STORAGE_CONF:-unset}"; } >> "$TEST_DIR/calls"
case $1 in
  inspect) cat "$TEST_DIR/cstate"; [[ $(cat "$TEST_DIR/cstate") != none ]] || exit 125 ;;
  exec)
    env | cut -d= -f1 | sort > "$TEST_DIR/execenv"
    # with -i the runtime reads its standard input: keep it byte for byte, and what the private work directory looked like meanwhile
    if [[ $2 == -i ]]; then
      cat > "$TEST_DIR/stdin.got"
      stat -c '%a %n' "$TEST_DIR"/ips-op-input.*/in "$TEST_DIR"/ips-op-input.* > "$TEST_DIR/workstat" 2>&1 || true
    fi
    if [[ -n ${SHIM_EXEC_SLEEP:-} ]]; then exec sleep "$SHIM_EXEC_SLEEP"; fi
    if [[ -n ${SHIM_EXEC_BIG:-} ]]; then
      if [[ $SHIM_EXEC_BIG == lines ]]; then seq 1 3000; else for i in $(seq 1 700); do printf '%01000d\n' "$i"; done; fi
    else
      cat "$TEST_DIR/exec.out"
    fi
    cat "$TEST_DIR/exec.err" >&2
    exit "$(cat "$TEST_DIR/exec.rc")"
    ;;
esac
exit 0
EOF
  chmod +x "$TEST_DIR/bin/podman"
  # a systemd-run shim: records its argv, then runs the command after `--` in an empty environment holding only the --setenv pairs it was
  # given (what a transient unit has), plus the test's own plumbing (TEST_DIR, SHIM_*), which the unit's record below does not count
  cat > "$TEST_DIR/bin/systemd-run" << 'EOF'
#!/bin/bash
{ printf '%s' "systemd-run"; for a in "$@"; do printf '|%s' "$a"; done; printf '\n'; } >> "$TEST_DIR/calls"
envs=()
while (($#)); do
  case $1 in
    --setenv) envs+=("$2"); shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
printf '%s\n' "${envs[@]}" > "$TEST_DIR/unitenv"
plumb=("TEST_DIR=$TEST_DIR")
for v in SHIM_EXEC_SLEEP SHIM_EXEC_BIG; do [[ -z ${!v:-} ]] || plumb+=("$v=${!v}"); done
exec env -i "${envs[@]}" "${plumb[@]}" "$@"
EOF
  chmod +x "$TEST_DIR/bin/systemd-run"
  export HPS_IPSOP_SYSTEMD_RUN="$TEST_DIR/bin/systemd-run"
  export HPS_IPS_DIR="$STATE" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/storage.conf" HPS_IPSOP_PODMAN="$TEST_DIR/bin/podman"
  export HPS_IPSOP_TMP="$TEST_DIR"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

# nothing was run: no podman call at all
nothing_run() { [ ! -s "$TEST_DIR/calls" ]; }
# no verb reached the container: no exec call
never() { if grep -q "$@"; then return 1; fi; }
no_exec() { never '^podman|exec|' "$TEST_DIR/calls" && never '^systemd-run' "$TEST_DIR/calls"; }

@test "an operator verb runs as podman exec of the gate, as the caller layer-host, and nothing else is run in the container" {
  run bash "$S" hps-onboard list --json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"one"* && "$output" == *"two"* ]]
  # the exact program: the gate of the operator API, the fixed identity, the verb and its arguments, through the unit's storage setting
  grep -qxF "podman|inspect|--format|{{.State.Status}}|hps-ips CSC=$TEST_DIR/storage.conf" "$TEST_DIR/calls"
  # the one exec is run by systemd-run as a transient unit, the time limit inside the unit, the storage setting and PATH given by --setenv
  grep -qxF "systemd-run|--wait|--collect|--quiet|--pipe|--expand-environment=no|--setenv|PATH=$PATH|--setenv|CONTAINERS_STORAGE_CONF=$TEST_DIR/storage.conf|--|timeout|--kill-after=5|300|$TEST_DIR/bin/podman|exec|--user|root|--env|ENVEXEC_CALLER_NAME=layer-host|--|hps-ips|/srv/hps-system/ips-admin/ips-admin-exec|hps-onboard|list|--json" "$TEST_DIR/calls"
  grep -qxF "podman|exec|--user|root|--env|ENVEXEC_CALLER_NAME=layer-host|--|hps-ips|/srv/hps-system/ips-admin/ips-admin-exec|hps-onboard|list|--json CSC=$TEST_DIR/storage.conf" "$TEST_DIR/calls"
  [ "$(wc -l < "$TEST_DIR/calls")" -eq 3 ]
  # the order: the read, the unit, the exec
  [ "$(cut -d'|' -f1,2 "$TEST_DIR/calls" | tr '\n' ' ')" = "podman|inspect systemd-run|--wait podman|exec " ]
}

@test "only PATH and CONTAINERS_STORAGE_CONF cross into the unit: nothing else of the caller's environment reaches the container's runtime" {
  LEAKED_SECRET=x ENVEXEC_CALLER_NAME=someone HPS_IPSOP_X=y run bash "$S" hps-onboard list
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/unitenv")" = "PATH=$PATH
CONTAINERS_STORAGE_CONF=$TEST_DIR/storage.conf" ]
  # what the runtime saw, less the test's own plumbing and the shell's: those two names and no more
  [ "$(grep -vxE 'TEST_DIR|PWD|SHLVL|_|OLDPWD|SHIM_.*' "$TEST_DIR/execenv" | tr '\n' ' ')" = "CONTAINERS_STORAGE_CONF PATH " ]
}

@test "the runtime ending with 126 or 125 is the named failure exit 5: the container could not be entered, not the verb's own code" {
  local rc
  for rc in 126 125; do
    echo "$rc" > "$TEST_DIR/exec.rc"
    echo 'Error: crun: setns `mnt`: Operation not permitted: OCI permission denied' > "$TEST_DIR/exec.err"
    : > "$TEST_DIR/exec.out"
    run bash "$S" hps-onboard list
    [ "$status" -eq 5 ] || { echo "$rc -> $status: $output"; return 1; }
    [[ "$output" == *"the container could not be entered: podman exec ended with $rc"* ]]
    [[ "$output" == *"OCI permission denied"* ]]
  done
  # 127 and 1 are the verb's or the shell's own and pass through
  echo 127 > "$TEST_DIR/exec.rc"
  run -127 bash "$S" hps-onboard list
  [[ "$output" != *"could not be entered"* ]]
}

@test "the exit code of the verb is passed through, with its stderr: the gate's own refusal is exit 2 and its text" {
  echo 2 > "$TEST_DIR/exec.rc"
  echo "ips-admin: unknown tool 'hps-nothing'" > "$TEST_DIR/exec.err"
  : > "$TEST_DIR/exec.out"
  run bash "$S" hps-nothing list
  [ "$status" -eq 2 ]
  [[ "$output" == *"ips-admin: unknown tool 'hps-nothing'"* ]]
  grep -q '^podman|exec|.*|hps-nothing|list ' "$TEST_DIR/calls"
  echo 7 > "$TEST_DIR/exec.rc"
  run bash "$S" hps-node show aa
  [ "$status" -eq 7 ]
}

@test "the policy: a cluster made by --new-cluster is allowed; with no record, a seed from a replica, IPS_OP=no or a bad IPS_OP it is refused, and nothing is run" {
  rm -f "$STATE/ips-seed.meta"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"operator verbs are not allowed on this host"* && "$output" == *"--new-cluster"* ]]
  nothing_run
  printf 'generation=7\nboot_server_generation=7\nseeded=2026-12-09T08:00:00Z\n' > "$STATE/ips-seed.meta"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  nothing_run
  # IPS_OP=yes allows a cluster seeded from a replica
  printf 'IPS_OP=yes\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" hps-onboard list
  [ "$status" -eq 0 ]
  grep -q '^podman|exec|' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  # IPS_OP=no refuses a cluster made by --new-cluster
  printf 'new_cluster=lab2\n' > "$STATE/ips-seed.meta"
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' 'IPS_OP=no' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPS_OP=no"* ]]
  nothing_run
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' 'IPS_OP=perhaps' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  nothing_run
}

@test "a container store that root has not used since the boot is not opened: refused with podman not called" {
  rm -f "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\nexit 3\n' > "$TEST_DIR/bin/unit-inactive"
  chmod +x "$TEST_DIR/bin/unit-inactive"
  : > "$TEST_DIR/calls"
  HPS_IPS_SYSTEMCTL="$TEST_DIR/bin/unit-inactive" run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"the container store has not been used since the boot"* ]]
  [ ! -s "$TEST_DIR/calls" ]
}

@test "no mark but hps-ips.service active (a unit started by an older prepare): ips-op does not refuse for the store, and the mark is written" {
  rm -f "$TEST_DIR/ips-store-used"
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/unit-active"
  chmod +x "$TEST_DIR/bin/unit-active"
  HPS_IPS_SYSTEMCTL="$TEST_DIR/bin/unit-active" run bash "$S" hps-onboard list
  [[ "$output" != *"the container store has not been used since the boot"* ]]
  [ -f "$TEST_DIR/ips-store-used" ]
}

@test "a state volume that is not mounted, no storage configuration, and a container that is not running are refused" {
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"not mounted"* ]]
  nothing_run
  HPS_IPS_STORAGE_CONF="$TEST_DIR/none.conf" run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"no storage configuration"* ]]
  nothing_run
  echo exited > "$TEST_DIR/cstate"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"not running (container: exited)"* ]]
  no_exec
  echo none > "$TEST_DIR/cstate"
  : > "$TEST_DIR/calls"
  run bash "$S" hps-onboard list
  [ "$status" -eq 3 ]
  [[ "$output" == *"container: none"* ]]
  no_exec
}

@test "the verbs that take a confidential input or print a confidential result are refused, one line each, and nothing is run" {
  local v
  for v in hps-bmc-credential hps-cluster-config-apply hps-workload-define hps-issues-input hps-tenant-define hps-tenant-login-issue hps-bootstrap-ips-op-input hps-console-password-reset; do
    run bash "$S" "$v" x
    [ "$status" -eq 3 ]
    [[ "$output" == *"refused: $v takes a confidential input or prints a confidential result"* ]]
    [ "$(echo "$output" | wc -l)" -eq 1 ]
    nothing_run
  done
}

@test "the verbs refused here are those the gate takes as input=raw or output=confidential" {
  local l v list
  list=""
  for l in IPS_ADMIN_RAW_SCRIPTS IPS_ADMIN_CONFIDENTIAL_SCRIPTS; do
    list="$list $(sed -n "s/^$l=(\(.*\))\$/\1/p" "$ROOT/lib/functions.d/ips-admin-functions.sh")"
  done
  [ -n "$(echo $list)" ]
  for v in $list; do
    run bash "$S" "$v"
    [ "$status" -eq 3 ] || { echo "$v: $output"; return 1; }
    nothing_run
  done
}

@test "a hostile verb or argument is refused with exit 2 and nothing is run" {
  local a
  for a in 'a;b' 'a b' '$(id)' '`id`' '/etc/passwd' 'a/b' '../x' 'a..b' 'a|b' 'a&b' "a'b" 'a"b' 'a>b' '' "$(printf 'a\nb')" "$(printf '%0300d' 1)"; do
    run bash "$S" hps-onboard list "$a"
    [ "$status" -eq 2 ] || { echo "[$a] -> $status: $output"; return 1; }
    nothing_run
  done
  for a in 'hps-onboard;ls' '../hps-onboard' '/bin/sh' 'HPS-ONBOARD' 'hps onboard' '-x' '$(id)' ''; do
    run bash "$S" "$a" list
    [ "$status" -eq 2 ] || { echo "verb [$a] -> $status: $output"; return 1; }
    nothing_run
  done
  run bash "$S"
  [ "$status" -eq 2 ]
  nothing_run
  # 65 arguments
  run bash "$S" hps-onboard $(seq 1 65)
  [ "$status" -eq 2 ]
  nothing_run
  # a token with every character of the rule passes
  run bash "$S" hps-node show aa:bb_cc.dd,ee=ff@gg+hh-ii
  [ "$status" -eq 0 ]
  grep -q '|hps-node|show|aa:bb_cc.dd,ee=ff@gg+hh-ii ' "$TEST_DIR/calls"
}

@test "an IPv4 CIDR is the one '/' that passes, as the operator gate takes it, and nothing else with a '/' does" {
  local a
  for a in 10.0.0.1/24 192.0.2.5/8 1.2.3.4/32; do
    : > "$TEST_DIR/calls"
    run bash "$S" hps-cluster-config set network_dhcp_cidr "$a"
    [ "$status" -eq 0 ] || { echo "[$a] -> $status: $output"; return 1; }
    grep -q "|hps-cluster-config|set|network_dhcp_cidr|$a " "$TEST_DIR/calls"
  done
  for a in 10.0.0.1/24/x 10.0.0.1/ 10.0.0.1/245 10.0.0/24 a.b.c.d/24 /24 10.0.0.1/2x 10.0.0.1/24,10.0.1.1/24 http://10.0.0.1:7501 pool/enc 10..0.1/24 ../24; do
    : > "$TEST_DIR/calls"
    run bash "$S" hps-cluster-config set x "$a"
    [ "$status" -eq 2 ] || { echo "[$a] -> $status: $output"; return 1; }
    nothing_run
  done
  # the same rule as the gate: the gate's own CIDR_RE is the one here
  [ "$(sed -n "s/^CIDR_RE='\(.*\)'\$/\1/p" "$S")" = "$(sed -n "s/^CIDR_RE='\(.*\)'\$/\1/p" "$ROOT/ips-admin/ips-admin-exec")" ]
  [ "$(sed -n "s/^CIDR_RE='\(.*\)'\$/\1/p" "$I")" = "$(sed -n "s/^CIDR_RE='\(.*\)'\$/\1/p" "$ROOT/ips-admin/ips-admin-exec")" ]
}

@test "ips-op-input takes an IPv4 CIDR too and no other '/'" {
  make_input
  run bash "$I" hps-workload-define w1 10.0.0.1/24 < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '|hps-workload-define|w1|10.0.0.1/24 ' "$TEST_DIR/calls"
  : > "$TEST_DIR/calls"
  run bash "$I" hps-workload-define w1 10.0.0.1/24/x < "$TEST_DIR/in"
  [ "$status" -eq 2 ]
  nothing_run
}

@test "the output is bounded in lines and in bytes, and a cut is said" {
  SHIM_EXEC_BIG=lines run bash "$S" hps-log events
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | grep -c '^[0-9]')" -eq 2000 ]
  [[ "$output" == *"[ips-op: output cut at 2000 lines or 512 KiB; it was 3000 lines"* ]]
  SHIM_EXEC_BIG=bytes run bash "$S" hps-log events
  [ "$status" -eq 0 ]
  [ "${#output}" -le 530000 ]
  [[ "$output" == *"[ips-op: output cut at"* ]]
}

@test "a character that is not printable ASCII is printed as ?" {
  printf 'ok \001\033[31m \303\251\n' > "$TEST_DIR/exec.out"
  run bash "$S" hps-log events
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok ??[31m ??" ]]
}

@test "a call that does not end is stopped after the limit: exit 124 and a line that says the verb may still run" {
  SHIM_EXEC_SLEEP=20 HPS_IPSOP_TIMEOUT=1 run bash "$S" hps-onboard list
  [ "$status" -eq 124 ]
  [[ "$output" == *"no end after 1s"* && "$output" == *"may still be running"* ]]
}

@test "ips-op is allowlisted with the bootstrap profile and no input, and is the one script besides prepare, status and log that runs podman" {
  grep -qx 'ips-op profile=bootstrap' "$ROOT/bootstrap/allowlist"
  [ -x "$S" ]
  # one podman exec in the script, with the fixed gate and no shell
  [ "$(grep -c 'exec --user root' "$S")" -eq 1 ]
  # and it is run by systemd-run: the one call, with `--` before the command
  [ "$(grep -c '^timeout .*"\$SYSTEMD_RUN" --wait --collect --quiet --pipe' "$S")" -eq 1 ]
  grep -q -- '--setenv "PATH=\$PATH" --setenv "CONTAINERS_STORAGE_CONF=\$conf" -- \\$' "$S"
  grep -q '^GATE=/srv/hps-system/ips-admin/ips-admin-exec$' "$S"
  grep -q '^CALLER=layer-host$' "$S"
}

# ---- ips-op-input: the input form, for hps-workload-define and hps-issues-input ---------------------------------------------------

MARK=SECRETMARK-4711

# an input with every kind of byte, a NUL and no final newline, holding the marker
make_input() {
  { printf '{"name":"w1","note":"%s"}\n\000\377\001 tail' "$MARK"; } > "$TEST_DIR/in"
}
# the marker is nowhere a leak could be: the calls (argv), the unit's and the runtime's environment, the output
no_leak() {
  never "$MARK" "$TEST_DIR/calls" && never "$MARK" "$TEST_DIR/unitenv" && never "$MARK" "$TEST_DIR/execenv" && [[ "$output" != *"$MARK"* ]]
}
# the private work directory is gone
work_gone() { [ -z "$(ls -d "$TEST_DIR"/ips-op-input.* 2> /dev/null)" ]; }

@test "ips-op-input: the one podman exec has -i, the input reaches its standard input byte for byte, and the gate is given the verb as an input run is" {
  make_input
  run bash "$I" hps-workload-define w1 --dry-run < "$TEST_DIR/in"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"one"* && "$output" == *"two"* ]]
  grep -qxF "systemd-run|--wait|--collect|--quiet|--pipe|--expand-environment=no|--setenv|PATH=$PATH|--setenv|CONTAINERS_STORAGE_CONF=$TEST_DIR/storage.conf|--|timeout|--kill-after=5|300|$TEST_DIR/bin/podman|exec|-i|--user|root|--env|ENVEXEC_CALLER_NAME=layer-host|--|hps-ips|/srv/hps-system/ips-admin/ips-admin-exec|hps-workload-define|w1|--dry-run" "$TEST_DIR/calls"
  grep -qxF "podman|exec|-i|--user|root|--env|ENVEXEC_CALLER_NAME=layer-host|--|hps-ips|/srv/hps-system/ips-admin/ips-admin-exec|hps-workload-define|w1|--dry-run CSC=$TEST_DIR/storage.conf" "$TEST_DIR/calls"
  [ "$(wc -l < "$TEST_DIR/calls")" -eq 3 ]
  [ "$(cut -d'|' -f1,2 "$TEST_DIR/calls" | tr '\n' ' ')" = "podman|inspect systemd-run|--wait podman|exec " ]
  cmp "$TEST_DIR/in" "$TEST_DIR/stdin.got"
  # while it ran: the directory 0700 and the input file 0600
  grep -q "^600 $TEST_DIR/ips-op-input\.[0-9]*/in\$" "$TEST_DIR/workstat"
  grep -q "^700 $TEST_DIR/ips-op-input\.[0-9]*\$" "$TEST_DIR/workstat"
  # the line logged: the verb, the arguments and the byte count
  [[ "$output" == *"[ips-op-input] run tool=hps-workload-define args=w1 --dry-run bytes=$(stat -c %s "$TEST_DIR/in") caller=layer-host"* ]]
  work_gone
  no_leak
  [ "$(cat "$TEST_DIR/unitenv")" = "PATH=$PATH
CONTAINERS_STORAGE_CONF=$TEST_DIR/storage.conf" ]
}

@test "ips-op-input: hps-issues-input takes its text the same way" {
  printf '%s\n' "a sentence $MARK" > "$TEST_DIR/in"
  run bash "$I" hps-issues-input resolve 20261112-001 --by - < "$TEST_DIR/in"
  [ "$status" -eq 0 ]
  grep -q '^podman|exec|-i|.*|hps-issues-input|resolve|20261112-001|--by|-' "$TEST_DIR/calls"
  cmp "$TEST_DIR/in" "$TEST_DIR/stdin.got"
  work_gone
  no_leak
}

@test "ips-op-input: the input file and its directory are removed on a failure of the verb, a refused container and a time-out" {
  make_input
  echo 7 > "$TEST_DIR/exec.rc"
  echo "hps-workload: bad definition" > "$TEST_DIR/exec.err"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 7 ]
  [[ "$output" == *"bad definition"* ]]
  cmp "$TEST_DIR/in" "$TEST_DIR/stdin.got"
  work_gone
  no_leak
  echo 126 > "$TEST_DIR/exec.rc"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 5 ]
  work_gone
  no_leak
  echo 0 > "$TEST_DIR/exec.rc"
  : > "$TEST_DIR/exec.err"
  SHIM_EXEC_SLEEP=20 HPS_IPSOP_TIMEOUT=1 run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 124 ]
  [[ "$output" == *"no end after 1s"* ]]
  work_gone
  no_leak
}

@test "ips-op-input: a verb other than the two is refused, exit 3, one line, and nothing is run" {
  make_input
  local v
  for v in hps-bmc-credential hps-tenant-define hps-tenant-login-issue hps-onboard hps-nothing; do
    run bash "$I" "$v" x < "$TEST_DIR/in"
    [ "$status" -eq 3 ] || { echo "$v -> $status: $output"; return 1; }
    [[ "$output" == *"refused: $v does not take an input through ips-op-input"* ]]
    [ "$(echo "$output" | wc -l)" -eq 1 ]
    nothing_run
    work_gone
  done
}

@test "ips-op-input: the three verbs of the gate that stay refused are the gate's list less the three it takes" {
  make_input
  local l v list
  list=""
  for l in IPS_ADMIN_RAW_SCRIPTS IPS_ADMIN_CONFIDENTIAL_SCRIPTS; do
    list="$list $(sed -n "s/^$l=(\(.*\))\$/\1/p" "$ROOT/lib/functions.d/ips-admin-functions.sh")"
  done
  [ "$(echo $list | wc -w)" -eq 8 ]
  for v in $list; do
    run bash "$I" "$v" x < "$TEST_DIR/in"
    case $v in
      hps-workload-define | hps-issues-input | hps-cluster-config-apply) [ "$status" -eq 0 ] || { echo "$v: $output"; return 1; } ;;
      *) [ "$status" -eq 3 ] || { echo "$v: $output"; return 1; } ;;
    esac
  done
}

@test "ips-op-input: no input, an empty input and an input over 256 KiB are refused; 256 KiB exactly goes through" {
  run bash "$I" hps-workload-define w1 < /dev/null
  [ "$status" -eq 3 ]
  [[ "$output" == *"the input is empty"* ]]
  nothing_run
  work_gone
  head -c 262145 /dev/zero | tr '\0' 'x' > "$TEST_DIR/big"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/big"
  [ "$status" -eq 3 ]
  [[ "$output" == *"over 262144 bytes"* ]]
  nothing_run
  work_gone
  head -c 262144 /dev/zero | tr '\0' 'x' > "$TEST_DIR/big"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/big"
  [ "$status" -eq 0 ]
  cmp "$TEST_DIR/big" "$TEST_DIR/stdin.got"
  grep -q 'bytes=262144 ' <<< "$output"
  work_gone
}

@test "ips-op-input: the policy, the state volume and the container are checked as for ips-op, and a refusal runs nothing" {
  make_input
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' 'IPS_OP=no' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 3 ]
  [[ "$output" == *"IPS_OP=no"* ]]
  nothing_run
  printf '%s\n' 'STATE_MOUNT=/var/lib/hps-ips' > "$TEST_DIR/persist/bootstrap.conf"
  rm -f "$STATE/ips-seed.meta"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 3 ]
  nothing_run
  printf 'new_cluster=lab2\n' > "$STATE/ips-seed.meta"
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 3 ]
  nothing_run
  HPS_IPS_STORAGE_CONF="$TEST_DIR/none.conf" run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 3 ]
  nothing_run
  echo exited > "$TEST_DIR/cstate"
  run bash "$I" hps-workload-define w1 < "$TEST_DIR/in"
  [ "$status" -eq 3 ]
  no_exec
  work_gone
  no_leak
}

@test "ips-op-input: a hostile argument is exit 2 and nothing is run; a bad verb name too" {
  make_input
  local a
  for a in 'a;b' 'a b' '$(id)' '/etc/passwd' 'a..b' "a'b" '' ; do
    run bash "$I" hps-workload-define "$a" < "$TEST_DIR/in"
    [ "$status" -eq 2 ] || { echo "[$a] -> $status: $output"; return 1; }
    nothing_run
  done
  run bash "$I" 'HPS-X' w1 < "$TEST_DIR/in"
  [ "$status" -eq 2 ]
  run bash "$I" < "$TEST_DIR/in"
  [ "$status" -eq 2 ]
  nothing_run
}

@test "ips-op-input: allowlisted with the bootstrap profile and input=raw, one podman exec with -i, the input only from a file of the private directory" {
  grep -qx 'ips-op-input profile=bootstrap input=raw' "$ROOT/bootstrap/allowlist"
  [ -x "$I" ]
  [ "$(grep -c 'exec -i --user root' "$I")" -eq 1 ]
  [ "$(grep -c '^timeout .*"\$SYSTEMD_RUN" --wait --collect --quiet --pipe' "$I")" -eq 1 ]
  grep -q '< "\$work/in" > "\$work/out" 2> "\$work/err"' "$I"
  grep -q '^GATE=/srv/hps-system/ips-admin/ips-admin-exec$' "$I"
  grep -q '^CALLER=layer-host$' "$I"
  grep -q '^trap cleanup EXIT$' "$I"
  # the input is never put in a variable, an argument or the environment: the only reader of standard input is the one head into the file
  [ "$(grep -c 'head -c "\$((IN_MAX + 1))" > "\$work/in"' "$I")" -eq 1 ]
  never -E 'cat|read |mapfile|\$\(<' <(grep -v '^ *#' "$I" | grep -E '/in\b|stdin|input')
}

# ---- ips-status and ips-net ------------------------------------------------------------------------------------------------------

status_line() {
  printf '#!/bin/bash\nexit 0\n' > "$TEST_DIR/bin/ss"
  printf '#!/bin/bash\necho active\n' > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR/bin/ss" "$TEST_DIR/bin/systemctl"
  HPS_IPSSTATUS_SS="$TEST_DIR/bin/ss" HPS_IPSSTATUS_PODMAN="$TEST_DIR/bin/podman" HPS_IPSSTATUS_SYSTEMCTL="$TEST_DIR/bin/systemctl" \
    HPS_IPSSTATUS_CGROUP="$TEST_DIR/cg" HPS_IPSSTATUS_NET="$TEST_DIR/net" bash "$ROOT/bootstrap/scripts/ips-status" | grep '^operator verbs:'
}

@test "ips-status says whether operator verbs are allowed, and why" {
  run status_line
  [ "$status" -eq 0 ]
  [ "$output" = "operator verbs: allowed (the cluster lab2 was made by ips-seed --new-cluster)" ]
  rm -f "$STATE/ips-seed.meta"
  run status_line
  [[ "$output" == "operator verbs: not allowed (the cluster of the container was not made by ips-seed --new-cluster"* ]]
  printf 'IPS_OP=yes\n' >> "$TEST_DIR/persist/bootstrap.conf"
  run status_line
  [ "$output" = "operator verbs: allowed (IPS_OP=yes in bootstrap.conf)" ]
}

net() {
  HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_IPSCMD_NO_ROOT_CHECK=1 bash "$ROOT/bootstrap/scripts/bootstrap-ips-net" "$@"
}

@test "ips-net --allow-op and --deny-op: a dry run changes nothing, --apply sets IPS_OP, and the container may run" {
  printf '#!/bin/bash\necho "systemctl $*" >> "$TEST_DIR/calls"\n[[ $1 == is-active ]] && exit 0\nexit 0\n' > "$TEST_DIR/bin/systemctl"
  chmod +x "$TEST_DIR/bin/systemctl"
  before=$(sha256sum "$TEST_DIR/persist/bootstrap.conf")
  run net --allow-op
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-NET op=yes was-op=(not set) dry-run"* ]]
  [ "$before" = "$(sha256sum "$TEST_DIR/persist/bootstrap.conf")" ]
  run net --allow-op --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS-NET op=yes was-op=(not set)"* ]]
  grep -qx 'IPS_OP=yes' "$TEST_DIR/persist/bootstrap.conf"
  [ -f "$TEST_DIR/persist/bootstrap.conf.prev" ]
  grep -qx 'IPS_ADDRESS=192.0.2.5' "$TEST_DIR/persist/bootstrap.conf"
  run net --deny-op --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"was-op=yes"* ]]
  grep -qx 'IPS_OP=no' "$TEST_DIR/persist/bootstrap.conf"
  # the unit is not touched
  never -E 'stop|start'"$TEST_DIR/calls"
}

@test "ips-net --allow-op takes no other option, and --allow-op with --deny-op is a usage error" {
  run net --allow-op --deny-op
  [ "$status" -eq 2 ]
  run net --allow-op --bridge br-x --address 10.9.0.5/24
  [ "$status" -eq 2 ]
  run net --allow-op --default
  [ "$status" -eq 2 ]
  run net --deny-op --service-address
  [ "$status" -eq 2 ]
  never IPS_OP "$TEST_DIR/persist/bootstrap.conf"
}
