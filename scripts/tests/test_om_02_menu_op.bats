#!/usr/bin/env bats
#
# operator-menu/bin/hps-menu-op, the one wrapper every item of the HPS operator menu calls, and hps-menu-pick, the
# pick-list helper beside it. The operator client is a fake that records its arguments, its standard input and one
# variable of its environment (scripts/tests/data/operator-menu/fake-hps-op); nothing reaches a network.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  FAKE="$ROOT/scripts/tests/data/operator-menu/fake-hps-op"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/home" "$T/log"
  export HOME="$T/home"
  export HPS_MENU_CONF="$T/none.conf"
  export FAKE_OP_LOG="$T/log"
  unset HPS_MENU_OP HPS_MENU_CRED HPS_MENU_API HPS_MENU_TIMEOUT HPS_MENU_HPS_OP
}

argv() { sed -n "${1:-1}p" "$T/log/argv.jsonl"; }

@test "the helpers are executable Perl and compile" {
  for f in hps-menu-op hps-menu-pick hps-menu-settings hps-menu-gen-settings hps-menu-local hps-menu-newcluster hps-menu-hosts hps-menu-manage; do
    [ -x "$OPBIN/$f" ]
    head -n 1 "$OPBIN/$f" | grep -q perl
    run perl -c "$OPBIN/$f"
    [ "$status" -eq 0 ]
  done
}

@test "no cluster configured: one clear line on standard error, exit 78, no client run" {
  run -78 --separate-stderr "$OPBIN/hps-menu-op" hps-log attention
  [ -z "$output" ]
  [ "${#stderr_lines[@]}" -eq 1 ]
  [[ "$stderr" == *"no cluster is configured"* ]]
  [[ "$stderr" == *"HPS_MENU_OP"* ]]
  [[ "$stderr" == *"cluster.conf"* ]]
  [ ! -e "$T/log/argv.jsonl" ]
}

@test "a client path that is relative or not an executable is named in the error" {
  HPS_MENU_OP=fake run -78 --separate-stderr "$OPBIN/hps-menu-op" hps-log attention
  [[ "$stderr" == *"full path"* ]]
  HPS_MENU_OP="$T/missing" run -78 --separate-stderr "$OPBIN/hps-menu-op" hps-log attention
  [[ "$stderr" == *"not an executable file"* ]]
}

@test "the tool and its arguments are passed as a list, with a timeout, and nothing is run through a shell" {
  export HPS_MENU_OP="$FAKE"
  run "$OPBIN/hps-menu-op" hps-onboard show 'a b' 'x;touch '"$T/pwned" '$(touch '"$T/pwned2"')' '`id`' "it's" '' '--json' '*'
  [ "$status" -eq 0 ]
  [ ! -e "$T/pwned" ]
  [ ! -e "$T/pwned2" ]
  [ "$(argv 1)" = '["--timeout","120","hps-onboard","show","a b","x;touch '"$T"'/pwned","$(touch '"$T"'/pwned2)","`id`","it'"'"'s","","--json","*"]' ]
}

@test "the timeout: 120 by default, HPS_MENU_TIMEOUT, then --timeout" {
  export HPS_MENU_OP="$FAKE"
  "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 1)" = '["--timeout","120","hps-log","attention"]' ]
  HPS_MENU_TIMEOUT=45 "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 2)" = '["--timeout","45","hps-log","attention"]' ]
  HPS_MENU_TIMEOUT=45 "$OPBIN/hps-menu-op" --timeout 300 hps-log attention
  [ "$(argv 3)" = '["--timeout","300","hps-log","attention"]' ]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" --timeout 0 hps-log attention
  [[ "$stderr" == *"timeout"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op" --timeout soon hps-log attention
}

@test "a --timeout after the tool belongs to the tool" {
  export HPS_MENU_OP="$FAKE"
  "$OPBIN/hps-menu-op" hps-log events --timeout 5
  [ "$(argv 1)" = '["--timeout","120","hps-log","events","--timeout","5"]' ]
}

@test "the client and the timeout come from a key = value file; the environment wins" {
  printf '# the cluster\nHPS_MENU_OP = %s\nHPS_MENU_TIMEOUT = 33\nunknown_key = x\n' "$FAKE" > "$T/cluster.conf"
  HPS_MENU_CONF="$T/cluster.conf" "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 1)" = '["--timeout","33","hps-log","attention"]' ]
  HPS_MENU_CONF="$T/cluster.conf" HPS_MENU_TIMEOUT=9 "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 2)" = '["--timeout","9","hps-log","attention"]' ]
}

@test "the per-account file ~/.config/hps-menu/cluster.conf is read" {
  mkdir -p "$HOME/.config/hps-menu"
  printf 'HPS_MENU_OP = %s\n' "$FAKE" > "$HOME/.config/hps-menu/cluster.conf"
  unset HPS_MENU_CONF
  run "$OPBIN/hps-menu-op" hps-log attention
  [ "$status" -eq 0 ]
  [[ "$output" == *"fake-op: hps-log attention"* ]]
}

@test "hps-op is built from HPS_MENU_CRED and HPS_MENU_API; the credential is named, never read or printed" {
  printf 'name = op\ntoken = hpsop_SECRETTOKENVALUE\n' > "$T/cred"
  chmod 0600 "$T/cred"
  export HPS_MENU_CRED="$T/cred" HPS_MENU_API="https://10.0.0.1:7445" HPS_MENU_HPS_OP="$FAKE"
  run "$OPBIN/hps-menu-op" hps-log attention
  [ "$status" -eq 0 ]
  [ "$(argv 1)" = '["--cred","'"$T"'/cred","--ips","https://10.0.0.1:7445","--timeout","120","hps-log","attention"]' ]
  [[ "$output" != *SECRETTOKENVALUE* ]]
  ! grep -rq SECRETTOKENVALUE "$T/log"
  unset HPS_MENU_API
  "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 2)" = '["--cred","'"$T"'/cred","--timeout","120","hps-log","attention"]' ]
}

@test "hps-op not found for a credential is a configuration error" {
  export HPS_MENU_CRED="$T/cred"
  PATH="/usr/bin:/bin" run -78 --separate-stderr "$OPBIN/hps-menu-op" hps-log attention
  [[ "$stderr" == *"hps-op was not found"* ]]
}

@test "a secret is read from a named variable, sent as the client's input, and is in no argument and not in the client's environment" {
  export HPS_MENU_OP="$FAKE"
  export FAKE_OP_ENV=MENU_SECRET
  MENU_SECRET=$'s3cret pass\nline two' run "$OPBIN/hps-menu-op" --input-env MENU_SECRET hps-bmc-credential tch-003
  [ "$status" -eq 0 ]
  [ "$(argv 1)" = '["--timeout","120","--input","hps-bmc-credential","tch-003"]' ]
  [ "$(cat "$T/log/stdin.1")" = $'s3cret pass\nline two' ]
  ! grep -q 's3cret' "$T/log/argv.jsonl"
  [[ "$output" != *s3cret* ]]
  [ "$(cat "$T/log/env.jsonl")" = '{"MENU_SECRET":"unset"}' ]
}

@test "--input-env needs the variable to be set, and a variable name" {
  export HPS_MENU_OP="$FAKE"
  run -2 --separate-stderr "$OPBIN/hps-menu-op" --input-env NOT_SET_HERE hps-bmc-credential tch-003
  [[ "$stderr" == *"not set"* ]]
  X=1 run -2 --separate-stderr "$OPBIN/hps-menu-op" --input-env 'X;id' hps-bmc-credential tch-003
  [ ! -e "$T/log/argv.jsonl" ]
}

@test "--input hands the caller's standard input to the client; without it the client's input is empty" {
  export HPS_MENU_OP="$FAKE"
  printf 'KEY = value\n' | "$OPBIN/hps-menu-op" --input hps-cluster-config-apply --dry-run
  [ "$(argv 1)" = '["--timeout","120","--input","hps-cluster-config-apply","--dry-run"]' ]
  [ "$(cat "$T/log/stdin.1")" = 'KEY = value' ]
  printf 'not for the client\n' | "$OPBIN/hps-menu-op" hps-log attention
  [ "$(argv 2)" = '["--timeout","120","hps-log","attention"]' ]
}

@test "the client's exit status is the wrapper's" {
  export HPS_MENU_OP="$FAKE"
  FAKE_OP_EXIT=10 run "$OPBIN/hps-menu-op" hps-log attention
  [ "$status" -eq 10 ]
  FAKE_OP_EXIT=3 MENU_SECRET=x run "$OPBIN/hps-menu-op" --input-env MENU_SECRET hps-bmc-credential tch-003
  [ "$status" -eq 3 ]
}

@test "a tool name that is not an ips-admin tool, and no tool, are usage errors" {
  export HPS_MENU_OP="$FAKE"
  run -2 --separate-stderr "$OPBIN/hps-menu-op" 'hps-log;id' attention
  [[ "$stderr" == *"not an ips-admin tool name"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-op"
  [[ "$stderr" == *"no tool named"* ]]
  [ ! -e "$T/log/argv.jsonl" ]
}

@test "hps-menu-pick: hosts by name (the MAC when there is none), through the wrapper, with the call's exit 1 tolerated" {
  export HPS_MENU_OP="$FAKE"
  FAKE_OP_RESERVATIONS_EXIT=1 run "$OPBIN/hps-menu-pick" hosts
  [ "$status" -eq 0 ]
  [ "$output" = '[{"descr":"10.0.0.11 52:54:00:aa:00:01","value":"sch-001"},{"descr":"52:54:00:aa:00:02","value":"52:54:00:aa:00:02"},{"descr":"10.0.0.21 52:54:00:aa:00:03","value":"tch-001"}]' ]
  [ "$(argv 1)" = '["--timeout","120","hps-onboard","reservations","--json"]' ]
}

@test "hps-menu-pick: workloads and issues" {
  export HPS_MENU_OP="$FAKE"
  run "$OPBIN/hps-menu-pick" workloads
  [ "$output" = '[{"descr":"running demo","value":"web-1"},{"descr":"stopped","value":"db-1"}]' ]
  run "$OPBIN/hps-menu-pick" issues
  [ "$output" = '[{"descr":"warning a pool is slow","value":"20261215-001"}]' ]
}

@test "hps-menu-pick: a failing call passes its exit status and says so; no cluster is the wrapper's one line" {
  export HPS_MENU_OP="$FAKE"
  FAKE_OP_EXIT=4 run --separate-stderr "$OPBIN/hps-menu-pick" workloads
  [ "$status" -eq 4 ]
  [ -z "$output" ]
  [[ "$stderr" == *"ended with status 4"* ]]
  unset HPS_MENU_OP
  run -78 --separate-stderr "$OPBIN/hps-menu-pick" hosts
  [[ "$stderr" == *"no cluster is configured"* ]]
  run -2 --separate-stderr "$OPBIN/hps-menu-pick" nothing
}
