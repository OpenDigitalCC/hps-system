#!/usr/bin/env bats
#
# ce_cert_lifetimes_apply (called by ce_api_bring_up): the optional cluster keys
# ctrl_exec_cert_days, ctrl_exec_cert_renewal_days and ctrl_exec_cert_overlap_days
# become cert_days, cert_renewal_days and cert_overlap_days in ctrl-exec.conf,
# after a "# HPS: cluster key <name>" mark. Unset writes nothing and removes an
# earlier HPS line; a hand-written line is left alone with a warning; an invalid
# value writes nothing. dpkg, usermod and the cluster registry are shims.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/cert-keys.XXXXXX")"
  export TEST_DIR
  : > "$TEST_DIR/hps.log"
  hps_log() { echo "$*" >> "$TEST_DIR/hps.log"; }
  export -f hps_log
  hps_get_config() { echo lab; }
  export -f hps_get_config
  # The cluster registry reads "key=value" lines from $TEST_DIR/cluster.
  cluster_registry() {
    local line
    line=$(grep "^$3=" "$TEST_DIR/cluster") || return 1
    printf '%s\n' "${line#*=}"
  }
  export -f cluster_registry
  : > "$TEST_DIR/cluster"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/etc"

  export CTRL_EXEC_DISPATCHER_CONF="$TEST_DIR/etc/ctrl-exec.conf"
  export CTRL_EXEC_API_SOCKET="$TEST_DIR/run/api.sock"
  export CTRL_EXEC_API_PLUGINS_DEB="$TEST_DIR/none.deb"
  export CTRL_EXEC_CLI_INSTALLED="$TEST_DIR/usr/ctrl-exec-cli"
  export CTRL_EXEC_CLI_LINK="$TEST_DIR/bin/ctrl-exec-cli"
  export PATH="$TEST_DIR/bin:$PATH"
  printf 'port = 7443\nauth_hook = /etc/hook\n' > "$CTRL_EXEC_DISPATCHER_CONF"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/usermod"
  chmod +x "$TEST_DIR/bin/usermod"

  source "${BATS_TEST_DIRNAME}/../../lib/functions.d/ctrl-exec-functions.sh"
}

teardown() {
  rm -rf "$TEST_DIR"
}

# count of "cert_days = ..." style lines (anchored key, one of the three)
n() { grep -c "^$1 = " "$CTRL_EXEC_DISPATCHER_CONF" || true; }

@test "unset keys write nothing" {
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'cert_' "$CTRL_EXEC_DISPATCHER_CONF"
  run ! grep -q 'ce_cert_lifetimes' "$TEST_DIR/hps.log"
}

@test "a set key is written once, marked, with its value" {
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_renewal_days="60"' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_overlap_days=14' >> "$TEST_DIR/cluster"
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  [ "$(n cert_days)" -eq 1 ]
  [ "$(n cert_renewal_days)" -eq 1 ]
  [ "$(n cert_overlap_days)" -eq 1 ]
  grep -qx 'cert_days = 180' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'cert_renewal_days = 60' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'cert_overlap_days = 14' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx '# HPS: cluster key ctrl_exec_cert_days' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'port = 7443' "$CTRL_EXEC_DISPATCHER_CONF"
}

@test "a changed value replaces the earlier one" {
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  : > "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_days=365' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  [ "$(n cert_days)" -eq 1 ]
  grep -qx 'cert_days = 365' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -c '^# HPS: cluster key ctrl_exec_cert_days$' "$CTRL_EXEC_DISPATCHER_CONF")" -eq 1 ]
}

@test "unsetting a key removes the line HPS wrote and its mark" {
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_overlap_days=14' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  : > "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_overlap_days=14' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  [ "$(n cert_days)" -eq 0 ]
  run ! grep -q 'cluster key ctrl_exec_cert_days' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'cert_overlap_days = 14' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'port = 7443' "$CTRL_EXEC_DISPATCHER_CONF"
}

@test "a key set to the empty string counts as unset" {
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  : > "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_days=' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  [ "$(n cert_days)" -eq 0 ]
}

@test "a hand-written line is left alone and one warning is logged" {
  printf 'cert_days = 90\n' >> "$CTRL_EXEC_DISPATCHER_CONF"
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  [ "$(n cert_days)" -eq 1 ]
  grep -qx 'cert_days = 90' "$CTRL_EXEC_DISPATCHER_CONF"
  run ! grep -q 'cluster key ctrl_exec_cert_days' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -c 'cert_days is set by hand' "$TEST_DIR/hps.log")" -eq 1 ]
  grep -q 'ctrl_exec_cert_days not applied' "$TEST_DIR/hps.log"
}

@test "a hand-written line is also left alone when the key is unset" {
  printf 'cert_days = 90\n' >> "$CTRL_EXEC_DISPATCHER_CONF"
  ce_api_bring_up
  grep -qx 'cert_days = 90' "$CTRL_EXEC_DISPATCHER_CONF"
  run ! grep -q 'set by hand' "$TEST_DIR/hps.log"
}

@test "an invalid value writes nothing and warns naming the key" {
  echo 'ctrl_exec_cert_days=0' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_renewal_days=3651' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_overlap_days=ten' >> "$TEST_DIR/cluster"
  run ce_api_bring_up
  [ "$status" -eq 0 ]
  run ! grep -q 'cert_' "$CTRL_EXEC_DISPATCHER_CONF"
  [ "$(grep -c 'ctrl_exec_cert_days=' "$TEST_DIR/hps.log")" -eq 1 ]
  [ "$(grep -c 'ctrl_exec_cert_renewal_days=' "$TEST_DIR/hps.log")" -eq 1 ]
  [ "$(grep -c 'ctrl_exec_cert_overlap_days=' "$TEST_DIR/hps.log")" -eq 1 ]
}

@test "the bounds 1 and 3650 are accepted" {
  echo 'ctrl_exec_cert_days=1' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_renewal_days=3650' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  grep -qx 'cert_days = 1' "$CTRL_EXEC_DISPATCHER_CONF"
  grep -qx 'cert_renewal_days = 3650' "$CTRL_EXEC_DISPATCHER_CONF"
}

@test "a second bring-up leaves the file unchanged" {
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  echo 'ctrl_exec_cert_renewal_days=60' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  cp "$CTRL_EXEC_DISPATCHER_CONF" "$TEST_DIR/after-first"
  ce_api_bring_up
  ce_api_bring_up
  cmp "$CTRL_EXEC_DISPATCHER_CONF" "$TEST_DIR/after-first"
}

@test "owner mode and inode of ctrl-exec.conf are kept" {
  chmod 640 "$CTRL_EXEC_DISPATCHER_CONF"
  echo 'ctrl_exec_cert_days=180' >> "$TEST_DIR/cluster"
  ce_api_bring_up
  before="$(stat -c '%a %U %G %i' "$CTRL_EXEC_DISPATCHER_CONF")"
  : > "$TEST_DIR/cluster"
  ce_api_bring_up
  after="$(stat -c '%a %U %G %i' "$CTRL_EXEC_DISPATCHER_CONF")"
  [ "$before" = "$after" ]
  [ "${before%% *}" = 640 ]
}
