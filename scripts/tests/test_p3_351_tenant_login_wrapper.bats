#!/usr/bin/env bats
#
# Tenant logins through the operator API (docs/TENANTS.md "Logins for a tenant"): the ips-admin
# wrapper hps-tenant-login-issue prints a login, so it is allowlisted output=confidential and
# takes exactly a tenant and a name; the plain hps-tenant-admin wrapper never runs login-issue
# (its output would be stored); login-list and login-revoke are ordinary. A tenant credential
# is denied by the auth hook for every one of them. The login text reaches no log line. The
# tools are shims in a fake HPS tree named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
LOGIN="hpsop_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-351.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  # The tool shim prints a login-shaped secret, as login-issue does.
  cat > "$TEST_DIR/sys/bin/hps-tenant-admin" <<EOT
#!/bin/bash
echo "tool=\${0##*/} args=\$*"
echo "token = $LOGIN"
EOT
  chmod +x "$TEST_DIR/sys/bin/hps-tenant-admin"
  cat > "$TEST_DIR/bin/logger" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"

  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-tenant-login-issue\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
  } > "$TEST_DIR/conf/hps-operators"
  printf '#!/bin/bash\n"$HOOK"\nrc=$?\nexit "$rc"\n' > "$TEST_DIR/launch/ctrl-exec-api"
  chmod +x "$TEST_DIR/launch/ctrl-exec-api"
  API="$TEST_DIR/launch/ctrl-exec-api"
  unset ENVEXEC_PEER_UID ENVEXEC_TOKEN ENVEXEC_ARGS_JSON ENVEXEC_USERNAME ENVEXEC_CALLER ENVEXEC_LISTENER
}

teardown() {
  rm -rf "$TEST_DIR"
}

treq() {
  env -u ENVEXEC_ARGS_JSON ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION=run ENVEXEC_SCRIPT="$2" \
    ENVEXEC_HOSTS=ips.lab.hps ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$1" ENVEXEC_USERNAME=erin ENVEXEC_ARGS_JSON="$3" "$API"
}

@test "hps-tenant-login-issue is allowlisted, confidential, not raw, a wrapper, and named by hps-op" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-tenant-login-issue "* ]]
  [[ " ${IPS_ADMIN_CONFIDENTIAL_SCRIPTS[*]} " == *" hps-tenant-login-issue "* ]]
  [ "${#IPS_ADMIN_CONFIDENTIAL_SCRIPTS[@]}" -eq 2 ]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-tenant-login-issue "* ]]
  [ -x "$ROOT/ips-admin/hps-tenant-login-issue" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-tenant-login-issue "$@"' "$ROOT/ips-admin/hps-tenant-login-issue"
  grep -q 'hps-tenant-admin, hps-tenant-login-issue, hps-console-password-reset)' "$ROOT/bin/hps-op"
  # login-list and login-revoke stay in the ordinary wrapper: no second confidential script
  [[ " ${IPS_ADMIN_CONFIDENTIAL_SCRIPTS[*]} " != *" hps-tenant-admin "* ]]
}

@test "hps-tenant-login-issue runs hps-tenant-admin login-issue <tenant> <name>; the login is printed and logged nowhere" {
  run "$W/hps-tenant-login-issue" acme tina
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-tenant-admin args=login-issue acme tina"* ]]
  [[ "$output" == *"token = $LOGIN"* ]]
  grep -q 'ips-admin.*run tool=hps-tenant-login-issue args=acme tina' "$TEST_DIR/syslog"
  grep -q 'ips-admin.*end tool=hps-tenant-login-issue exit=0' "$TEST_DIR/syslog"
  run ! grep -q 'hpsop_' "$TEST_DIR/syslog"
  run ! grep -q '0123456789abcdef' "$TEST_DIR/syslog"
  run ! grep -q 'token' "$TEST_DIR/syslog"
}

@test "hps-tenant-login-issue takes exactly a tenant and a name: no option, no extra, no missing, no empty" {
  local a
  for a in "" "acme" "acme tina extra" "--json acme tina" "acme tina --json" "--tenant acme tina" "-x tina" "acme -x" "--tenant= tina" "acme tina -- x"; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-tenant-login-issue" $a
    [ "$status" -eq 2 ] || { echo "accepted: [$a]"; false; }
    [[ "$output" != *"tool="* ]]
    [[ "$output" != *"token"*"$LOGIN"* ]]
  done
  run "$W/hps-tenant-login-issue" "" tina
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-login-issue" acme ""
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-login-issue" 'acme;id' tina
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-login-issue" acme '../tina'
  [ "$status" -eq 2 ]
  run "$W/hps-tenant-login-issue" acme 'ti na'
  [ "$status" -eq 2 ]
}

@test "the plain hps-tenant-admin wrapper never runs login-issue, whatever stands before it" {
  local a
  for a in "login-issue acme tina" "--json login-issue acme tina" "acme login-issue tina" "login-issue" "LOGIN-ISSUE acme tina" ""; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-tenant-admin" $a
    [ "$status" -eq 2 ] || { echo "accepted: [$a]"; false; }
    [[ "$output" != *"tool="* ]]
  done
  [[ "$output" == *"hps-tenant-login-issue"* ]]
}

@test "the plain hps-tenant-admin wrapper still runs its own verbs and login-list and login-revoke" {
  local a
  for a in "set acme --mem-mib 4096" "show acme --json" "list" "unset acme" "login-list" "login-list acme --json" "login-revoke acme tina" "show login-issue"; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-tenant-admin" $a
    [ "$status" -eq 0 ] || { echo "refused: [$a]"; false; }
    [[ "$output" == *"tool=hps-tenant-admin args=$a"* ]]
  done
}

@test "the auth hook: a tenant credential is denied hps-tenant-login-issue and the hps-tenant-admin login verbs, in readable words" {
  local s j
  for s in hps-tenant-login-issue hps-tenant-admin; do
    for j in '["acme","tina"]' '["acme"]' '["login-list","acme"]' '["login-revoke","acme","tina"]' '["login-issue","acme","tina"]' '[]'; do
      run treq "$TENT" "$s" "$j"
      [ "$status" -eq 3 ] || { echo "not denied: $s $j"; false; }
    done
  done
  grep -q "DENY action=run script=hps-tenant-login-issue .*operator=tina tenant=acme" "$TEST_DIR/syslog"
  grep -q 'a tenant operator runs only hps-tenant and hps-tenant-define, not hps-tenant-login-issue' "$TEST_DIR/syslog"
  grep -q 'a tenant operator runs only hps-tenant and hps-tenant-define, not hps-tenant-admin' "$TEST_DIR/syslog"
  run ! grep -qE 'redacted' "$TEST_DIR/syslog"
}

@test "the auth hook: a full operator is allowed hps-tenant-login-issue and the hps-tenant-admin verbs" {
  run treq "$FULL" hps-tenant-login-issue '["acme","tina"]'
  [ "$status" -eq 0 ]
  [[ "$output" == "caller=alice" ]]
  run treq "$FULL" hps-tenant-admin '["login-list"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant-admin '["login-revoke","acme","tina"]'
  [ "$status" -eq 0 ]
  grep -q 'OPERATOR run operator=alice source=10.99.1.50 user=erin agent=ips.lab.hps script=hps-tenant-login-issue args=\["acme","tina"\]' "$TEST_DIR/syslog"
}

@test "a tenant credential is denied a name next to the wrapper's, and a spelling of it" {
  local s
  for s in hps-tenant-login-issue-x Hps-tenant-login-issue 'hps-tenant-login-issue ' hps-tenant-login hps-tenant-login-issue/x; do
    run treq "$TENT" "$s" '["acme","tina"]'
    [ "$status" -eq 3 ] || { echo "not denied: [$s]"; false; }
  done
}
