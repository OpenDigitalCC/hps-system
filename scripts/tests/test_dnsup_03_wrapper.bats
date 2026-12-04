#!/usr/bin/env bats
#
# hps-dns-upstream through the operator API (docs/NETWORKING-DNS.md): the ips-admin wrapper is
# allowlisted like the other tools (not raw input, not confidential output), is a two-line wrapper
# over ips-admin-exec, passes plain tokens and refuses everything else; the auth hook denies it to a
# tenant credential, for any arguments, and lets a full operator run it. The tool is a shim in a fake
# HPS tree named by hps.conf; logger is a shim.

bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/dnsup-03.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  cat > "$TEST_DIR/sys/bin/hps-dns-upstream" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
EOT
  chmod +x "$TEST_DIR/sys/bin/hps-dns-upstream"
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
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-dns-upstream\n' > "$TEST_DIR/conf/hps-operator.conf"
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

@test "hps-dns-upstream is allowlisted, a wrapper, not raw and not confidential, and named by hps-op" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-dns-upstream "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-dns-upstream "* ]]
  [[ " ${IPS_ADMIN_CONFIDENTIAL_SCRIPTS[*]} " != *" hps-dns-upstream "* ]]
  [ -x "$ROOT/ips-admin/hps-dns-upstream" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-dns-upstream "$@"' "$ROOT/ips-admin/hps-dns-upstream"
  [ "$(wc -l < "$ROOT/ips-admin/hps-dns-upstream")" -eq 3 ]
  grep -q 'hps-segment, hps-dns-upstream, hps-monitor' "$ROOT/bin/hps-op"
  grep -q '^  hps-dns-upstream)$' "$ROOT/ips-admin/ips-admin-exec"
}

@test "the wrapper runs hps-dns-upstream with the verb and plain tokens, and logs them" {
  local a
  for a in "show" "show --json" "show --cluster lab" "generate --dry-run" "generate --cluster lab --json"; do
    # shellcheck disable=SC2086  # word splitting of the argument list is the point
    run "$W/hps-dns-upstream" $a
    [ "$status" -eq 0 ] || { echo "refused: [$a] $output"; false; }
    [[ "$output" == *"tool=hps-dns-upstream args=$a"* ]]
  done
  grep -q 'ips-admin.*run tool=hps-dns-upstream args=generate --cluster lab --json' "$TEST_DIR/syslog"
}

@test "the wrapper refuses an argument that is not a plain token (exit 2), and runs nothing" {
  local a
  for a in 'show;id' 'show$(id)' 'show a/b' 'show ../x' 'show a|b'; do
    run "$W/hps-dns-upstream" "${a%% *}" "${a#* }"
    [ "$status" -eq 2 ] || { echo "accepted: [$a] $status $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
}

@test "the auth hook: a tenant credential is denied hps-dns-upstream, whatever the arguments" {
  local j
  for j in '["show"]' '["generate"]' '["acme","show"]' '[]'; do
    run treq "$TENT" hps-dns-upstream "$j"
    [ "$status" -eq 3 ] || { echo "not denied: $j"; false; }
  done
}

@test "the auth hook: a full operator runs hps-dns-upstream" {
  run treq "$FULL" hps-dns-upstream '["show"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-dns-upstream '["generate","--dry-run"]'
  [ "$status" -eq 0 ]
}
