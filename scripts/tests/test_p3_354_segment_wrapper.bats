#!/usr/bin/env bats
#
# Segment verbs through the operator API (docs/TENANTS.md "Segments"): the ips-admin wrapper hps-segment
# is allowlisted like the other tools (not raw input, not confidential output), is a two-line wrapper over
# ips-admin-exec, passes plain tokens and refuses everything else; the auth hook lets a tenant credential
# run `hps-tenant <its tenant> segment ...` (the existing confinement to hps-tenant with its own tenant as
# the first argument) and denies it hps-segment, for any arguments. A full operator runs both. The tools
# are shims in a fake HPS tree named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-354.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-segment hps-tenant; do
    cat > "$TEST_DIR/sys/bin/$t" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
EOT
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-segment\n' > "$TEST_DIR/conf/hps-operator.conf"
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

@test "hps-segment is allowlisted, a wrapper, not raw and not confidential, and named by hps-op" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-segment "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-segment "* ]]
  [[ " ${IPS_ADMIN_CONFIDENTIAL_SCRIPTS[*]} " != *" hps-segment "* ]]
  [ -x "$ROOT/ips-admin/hps-segment" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-segment "$@"' "$ROOT/ips-admin/hps-segment"
  [ "$(wc -l < "$ROOT/ips-admin/hps-segment")" -eq 3 ]
  grep -q 'hps-segment, hps-dns-upstream, hps-monitor' "$ROOT/bin/hps-op"
  grep -q '^  hps-segment)$' "$ROOT/ips-admin/ips-admin-exec"
  # every wrapper in ips-admin/ is in the allowlist, and the reverse
  for f in "$ROOT"/ips-admin/hps-* "$ROOT"/ips-admin/ips-syslog-forward; do
    [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" ${f##*/} "* ]] || { echo "not allowlisted: $f"; false; }
  done
}

@test "the wrapper runs hps-segment with the verb and plain tokens, and logs the tool and arguments" {
  local a
  for a in "create lan" "create lan --tenant acme --over transit --json" "remove acme-lan" "list --tenant acme --json" "show lan --json"; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-segment" $a
    [ "$status" -eq 0 ] || { echo "refused: [$a] $output"; false; }
    [[ "$output" == *"tool=hps-segment args=$a"* ]]
  done
  grep -q 'ips-admin.*run tool=hps-segment args=create lan --tenant acme --over transit --json' "$TEST_DIR/syslog"
  grep -q 'ips-admin.*end tool=hps-segment exit=0' "$TEST_DIR/syslog"
}

@test "the wrapper refuses an argument that is not a plain token (exit 2), and runs nothing" {
  local a
  for a in 'create;id' 'create$(id)' 'create `id`' 'create a/b' 'create ../x' 'create "a b"' 'create a|b' 'create a&b' $'create a\nb'; do
    run "$W/hps-segment" "${a%% *}" "${a#* }"
    [ "$status" -eq 2 ] || { echo "accepted: [$a] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-segment" create ''
  [ "$status" -eq 2 ]
  run "$W/hps-segment" create "$(printf 'x%.0s' {1..257})"
  [ "$status" -eq 2 ]
}

@test "the auth hook: a tenant credential runs hps-tenant <its tenant> segment create, remove and list" {
  local j
  for j in '["acme","segment","create","lan"]' '["acme","segment","remove","lan"]' '["acme","segment","remove","acme-lan"]' '["acme","segment","list"]' '["acme","segment","list","--json"]' '["acme","segment","create","lan","--json"]'; do
    run treq "$TENT" hps-tenant "$j"
    [ "$status" -eq 0 ] || { echo "denied: $j ($output)"; false; }
  done
  grep -q 'OPERATOR run operator=tina tenant=acme .* script=hps-tenant args=\["acme","segment","create","lan"\]' "$TEST_DIR/syslog"
}

@test "the auth hook: a tenant credential names no other tenant for a segment verb" {
  local j
  for j in '["beta","segment","create","lan"]' '["beta","segment","list"]' '["segment","create","lan"]' '["acme-evil","segment","remove","lan"]' '["Acme","segment","list"]' '[["acme"],"segment","list"]' '[]'; do
    run treq "$TENT" hps-tenant "$j"
    [ "$status" -eq 3 ] || { echo "not denied: $j"; false; }
  done
}

@test "the auth hook: a tenant credential is denied hps-segment, whatever the arguments" {
  local j
  for j in '["create","lan"]' '["create","acme-lan","--tenant","acme"]' '["acme","create","lan"]' '["acme","segment","create","lan"]' '["list"]' '["remove","lan"]' '[]'; do
    run treq "$TENT" hps-segment "$j"
    [ "$status" -eq 3 ] || { echo "not denied: $j"; false; }
  done
  grep -q "DENY action=run script=hps-segment .*operator=tina tenant=acme" "$TEST_DIR/syslog"
}

@test "the auth hook: a full operator runs hps-segment and hps-tenant segment for any tenant" {
  run treq "$FULL" hps-segment '["create","lan","--tenant","acme"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-segment '["list"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-tenant '["beta","segment","list"]'
  [ "$status" -eq 0 ]
}
