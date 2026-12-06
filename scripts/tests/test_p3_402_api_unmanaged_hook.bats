#!/usr/bin/env bats
#
# Step 12 batch 3b part B: after a pairing is approved, the api_*_after_pair hooks do
# nothing for a host registered by hand (STATE UNMANAGED, role BSL): not the net or storage
# hooks (no SCH/TCH type) and, by a guard added with this batch,
# not the workload autostart that every netbooted host gets. A netbooted host still gets
# it (test_p3_304 holds that). Same CGI rig as test_p3_304.
bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-302.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  mkdir -p "$TEST_DIR/tree/http/api" "$TEST_DIR/tree/lib" "$TEST_DIR/hosts"
  cp "$ROOT/http/api/api.sh" "$TEST_DIR/tree/http/api/api.sh"
  export HPS_JOBS_DIR="$TEST_DIR/jobs"
  cat > "$TEST_DIR/tree/lib/functions.sh" <<EOT
hps_log() { echo "\$*" >> "$TEST_DIR/hps.log"; }
source "$ROOT/lib/hps-state.sh"
source "$ROOT/lib/functions.d/jobs-functions.sh"
# FAKE_FAIL_KIND: the queue refuses jobs of that kind
eval "\$(declare -f hps_job_submit | sed '1s/hps_job_submit/hps_job_submit_real/')"
hps_job_submit() {
  [[ "\$1" == "\${FAKE_FAIL_KIND:-}" ]] && return 1
  hps_job_submit_real "\$@"
}
hps_origin_tag() { echo "\$FAKE_MAC"; }
host_config_exists() { return 0; }
cgi_resolve_caller_mac() { echo "\$1"; }
ce_approve_pair_request() { return "\${FAKE_APPROVE_RC:-0}"; }
host_registry() {
  local f="$TEST_DIR/hosts/\$1/\$3"
  [[ "\$2" == get && -f "\$f" ]] && cat "\$f"
}
EOT
  export FAKE_MAC="aa:bb:cc:dd:ee:01"
  mkdir -p "$TEST_DIR/hosts/$FAKE_MAC"
  export BODY='{"action":"ctrl_exec_pair_request","reqid":"R1"}'
}

teardown() {
  rm -rf "$TEST_DIR"
}

call_api() {
  REQUEST_METHOD=POST CONTENT_TYPE=application/json CONTENT_LENGTH="${#BODY}" \
    REMOTE_ADDR=10.0.0.9 bash "$TEST_DIR/tree/http/api/api.sh" <<< "$BODY"
}

host() {
  printf '%s' "$2" > "$TEST_DIR/hosts/$FAKE_MAC/$1"
}

# job_of <kind>: the file of the queued job of that kind.
job_of() {
  grep -l "\"kind\":\"$1\"" "$HPS_JOBS_DIR"/new/*.json
}

kinds() {
  local f
  for f in "$HPS_JOBS_DIR"/new/*.json; do
    [[ -e "$f" ]] && jq -r .kind "$f"
  done | sort | paste -sd' ' -
}

@test "a BSL host registered by hand pairs and no job is queued for it" {
  host STATE UNMANAGED
  host TYPE BSL
  run call_api
  [ "$status" -eq 0 ]
  [[ "$output" == *'"paired": true'* ]]
  [ "$(kinds)" = "" ]
  grep -q "autostart hook: .* registered by hand (UNMANAGED)" "$TEST_DIR/hps.log"
  grep -q "net hook: .* is not an SCH or TCH host" "$TEST_DIR/hps.log"
  grep -q "storage hook: .* is not an SCH host" "$TEST_DIR/hps.log"
}

@test "a BSL host with a storage_state key still gets no storage job: the storage hook needs SCH" {
  host STATE UNMANAGED
  host TYPE BSL
  host storage_state up
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "" ]
}

@test "a netbooted host with the same registry shape but STATE NETWORK_BOOT still gets its autostart" {
  host STATE NETWORK_BOOT
  host TYPE BSL
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
}

@test "a BSL,BASE host registered by hand (the layer that carries the base's machines) still gets its autostart" {
  host STATE UNMANAGED
  host TYPE BSL,BASE
  run call_api
  [ "$status" -eq 0 ]
  [ "$(kinds)" = "workload-autostart" ]
  ! grep -q "autostart hook: .* registered by hand (UNMANAGED)" "$TEST_DIR/hps.log"
}
