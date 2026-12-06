#!/usr/bin/env bats
#
# The node script agent-restart: what runs and what is installed, the restart scheduled from a transient timer (the agent
# answers first), the status word that changes nothing, the Alpine request path, and the allowlists that carry it.
# Fakes: systemctl, systemd-run, the agent binary, and a /proc with the running agent's exe.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl3-02.XXXXXX")"
  S=$ROOT/node-manager/nixos-26/scripts/agent-restart
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/proc/4242" "$TEST_DIR/run"
  CALLS=$TEST_DIR/calls.log
  : > "$CALLS"
  printf '#!/bin/sh\necho "ctrl-exec-agent 0.14.8"\n' > "$TEST_DIR/bin/agent-new"
  printf '#!/bin/sh\necho "ctrl-exec-agent 0.14.7"\n' > "$TEST_DIR/proc/4242/exe"
  printf '#!/bin/sh\necho "systemctl $*" >> "%s"\necho 4242\n' "$CALLS" > "$TEST_DIR/bin/systemctl"
  printf '#!/bin/sh\necho "systemd-run $*" >> "%s"\nexit 0\n' "$CALLS" > "$TEST_DIR/bin/systemd-run"
  chmod +x "$TEST_DIR"/bin/* "$TEST_DIR/proc/4242/exe"
  export PATH="$TEST_DIR/bin:$PATH" HPS_RUN_DIR="$TEST_DIR/run" HPS_PROC="$TEST_DIR/proc" HPS_CTRL_EXEC_AGENT="$TEST_DIR/bin/agent-new"
  export ROOT TEST_DIR S CALLS
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "status says the running and the installed version and the main pid, and changes nothing" {
  run bash "$S" status
  [ "$status" -eq 0 ]
  [ "$output" = "AGENT pid=4242 running=0.14.7 installed=0.14.8" ]
  ! grep -q '^systemd-run' "$CALLS"
  grep -q '^systemctl show -p MainPID --value ctrl-exec-agent.service$' "$CALLS"
}

@test "the restart is scheduled from a transient timer, after the call has answered; the first line says what ran" {
  run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | head -n 1)" = "AGENT pid=4242 running=0.14.7 installed=0.14.8" ]
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "restart scheduled" ]
  grep -q '^systemd-run --quiet --no-block --collect --on-active=5 --unit hps-restart-agent-[0-9]* systemctl try-restart ctrl-exec-agent.service$' "$CALLS"
  # nothing restarts the agent inside the call
  ! grep -q '^systemctl try-restart' "$CALLS"
}

@test "a version the node cannot read is said as unknown, never guessed" {
  rm -f "$TEST_DIR/proc/4242/exe"
  printf '#!/bin/sh\necho oops\n' > "$TEST_DIR/bin/agent-new"
  run bash "$S" status
  [ "$output" = "AGENT pid=4242 running=unknown installed=unknown" ]
}

@test "fails (1) and says why when the restart cannot be scheduled" {
  printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/bin/systemd-run"
  run bash "$S"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not schedule the restart"* ]]
  [[ "$output" != *"restart scheduled"* ]]
}

@test "without systemd the node's watch service takes the request file; none taking it fails (1) and takes it back" {
  rm -f "$TEST_DIR/bin/systemd-run" "$TEST_DIR/bin/systemctl"
  export HPS_SYSTEMD_RUN=systemd-run-none-not-there HPS_AGENT_PID=4242 HPS_AGENT_RESTART_WAIT=2
  # a watcher that takes the request: removes the file as soon as it exists
  ( for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$HPS_RUN_DIR/agent-restart.request" ] && rm -f "$HPS_RUN_DIR/agent-restart.request" && break; /bin/sleep 0.2; done ) &
  run bash "$S"
  wait
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "restart scheduled" ]
  # no watcher: the wait runs out
  run bash "$S"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not take the request"* ]]
  [ ! -e "$HPS_RUN_DIR/agent-restart.request" ]
}

@test "any other argument is a usage error (2)" {
  run bash "$S" now
  [ "$status" -eq 2 ]
  run bash "$S" status extra
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
}

@test "the node bundle, the bootstrap layer, the image list and the nix module all carry it with the node profile" {
  grep -qx 'agent-restart profile=node' "$ROOT/node-manager/bundle/allowlist"
  grep -qx 'agent-restart profile=node' "$ROOT/bootstrap/allowlist"
  grep -qx 'agent-restart' "$ROOT/bootstrap-image/node-scripts"
  grep -q 'agent-restart.options.profile = "node"' "$ROOT/nix/modules/hps-ctrl-exec.nix"
  [ -x "$S" ]
}
