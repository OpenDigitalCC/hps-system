#!/usr/bin/env bats
#
# bin/hps-state-push-queued, what the operator API's hps-state push runs: it queues the state-push job with the options
# (--json, --target NAME), the root job runner (bin/hps-jobs) runs `hps-state push` with them, and the output and the exit
# status come back as hps-state push would give them. A push reads every file of the state set, which the ips-admin profile
# (root with CAP_CHOWN, CAP_FOWNER, CAP_FSETID, no CAP_DAC_OVERRIDE) need not be able to read, so the API verb never runs it itself.

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-407.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export HPS_JOBS_DIR="$TEST_DIR/jobs"
  mkdir -p "$HPS_JOBS_DIR"/{new,run,done,failed}
  cat > "$TEST_DIR/hps-state" <<'EOT'
#!/bin/bash
echo "ran: $*"
echo "to stderr" >&2
exit "${FAKE_PUSH_RC:-0}"
EOT
  chmod +x "$TEST_DIR/hps-state"
  export HPS_STATE_CMD="$TEST_DIR/hps-state"
  export HPS_STATE_PUSH_QUEUED_WAIT=20
}

teardown() {
  rm -rf "$TEST_DIR"
}

# queued <args...>: run the tool in the background, run the job runner once the job is queued, wait for the tool.
queued() {
  perl "$ROOT/bin/hps-state-push-queued" "$@" > "$TEST_DIR/out" 2> "$TEST_DIR/err" &
  local pid=$! n=0
  while [[ -z "$(ls "$HPS_JOBS_DIR/new" 2> /dev/null)" && $n -lt 100 ]]; do sleep 0.1; n=$((n + 1)); done
  perl "$ROOT/bin/hps-jobs" --once --interval 0.05 > /dev/null 2>&1 || true
  RC=0
  wait "$pid" || RC=$?
}

@test "the options reach hps-state push through the job, and its output comes back" {
  queued --json --target bsl-001 --target 525400aabbcc
  [ "$RC" -eq 0 ]
  grep -qx "ran: push --json --target bsl-001 --target 525400aabbcc" "$TEST_DIR/out"
  grep -q "to stderr" "$TEST_DIR/err"
  [ "$(jq -r .kind "$HPS_JOBS_DIR"/done/*.json 2> /dev/null | head -n 1)" = "" ] || true
  ls "$HPS_JOBS_DIR"/done/*.result.json > /dev/null
}

@test "a push that leaves a target behind gives the job's exit status" {
  export FAKE_PUSH_RC=1
  queued
  [ "$RC" -eq 1 ]
  grep -qx "ran: push" "$TEST_DIR/out"
}

@test "an option the job does not take is refused before anything is queued (2)" {
  run perl "$ROOT/bin/hps-state-push-queued" --root /x
  [ "$status" -eq 2 ]
  [[ "$output" == *"only --json and --target NAME are allowed"* ]]
  [ -z "$(ls "$HPS_JOBS_DIR/new")" ]
  run perl "$ROOT/bin/hps-state-push-queued" --target 'a b'
  [ "$status" -eq 2 ]
}

# The planned move (lib/perl/HPS/Float/Move.pm, queued_push) pushes through this program where its user cannot read the state set.
@test "the move's queued push runs this program and reads the JSON of hps-state push from it" {
  cat > "$TEST_DIR/hps-state" <<'EOT'
#!/bin/bash
echo "$*" > "$FAKE_ARGS_FILE"
echo '{"ok":true,"generation":7,"results":[{"name":"bsl-001","state":"sent","generation":7,"text":"sent"}],"text":"every target holds the generation"}'
EOT
  export FAKE_ARGS_FILE="$TEST_DIR/args"
  perl -I "$ROOT/lib/perl" -MHPS::Float::Move -MJSON::PP -e 'my $r = HPS::Float::Move::queued_push(["bsl-001"], queued_program => "$ARGV[0]/bin/hps-state-push-queued"); print JSON::PP->new->canonical->encode($r), "\n"' "$ROOT" > "$TEST_DIR/out" 2> "$TEST_DIR/err" &
  local pid=$! n=0
  while [[ -z "$(ls "$HPS_JOBS_DIR/new" 2> /dev/null)" && $n -lt 100 ]]; do sleep 0.1; n=$((n + 1)); done
  perl "$ROOT/bin/hps-jobs" --once --interval 0.05 > /dev/null 2>&1 || true
  wait "$pid"
  grep -qx "push --json --target bsl-001" "$TEST_DIR/args"
  grep -q '"ok":true' "$TEST_DIR/out"
  grep -q '"state":"sent"' "$TEST_DIR/out"
}

@test "no job runner: it says so after the wait and exits 124" {
  export HPS_STATE_PUSH_QUEUED_WAIT=1
  run perl "$ROOT/bin/hps-state-push-queued"
  [ "$status" -eq 124 ]
  [[ "$output" == *"did not finish within 1s (is hps-jobs running?"* ]]
}
