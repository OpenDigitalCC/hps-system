#!/usr/bin/env bats
#
# Shutdown order on a compute host (incident 2026-11-12): vm-start records a
# guest's priority and role, hps-shutdown-storage (the poweroff/reboot path,
# node-poweroff included) stops guests priority 5 first and 1 last, and at one
# priority the storage consumers before the providers.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_20_helpers

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-212.XXXXXX")"
  export TEST_DIR
  export HPS_GUEST_ORDER_DIR="$TEST_DIR/guests"
}

teardown() {
  rm -rf "$TEST_DIR"
}

@test "1: vm-start records <priority> <provides storage> once the guest runs" {
  p3_20_setup
  p3_20_fake_dom vm1 "shut off"
  echo '<domain/>' > "$STATE/xml.vm1"
  run bash "$S/vm-start" vm1 --priority 1 --provides-storage
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_GUEST_ORDER_DIR/vm1")" = "1 1" ]
  run bash "$S/vm-start" vm1
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_GUEST_ORDER_DIR/vm1")" = "3 0" ]
}

@test "2: vm-start refuses a bad --priority or an unknown option (2), and records nothing" {
  p3_20_setup
  p3_20_fake_dom vm1 "shut off"
  run bash "$S/vm-start" vm1 --priority 7
  [ "$status" -eq 2 ]
  run bash "$S/vm-start" vm1 --bogus
  [ "$status" -eq 2 ]
  [ ! -e "$HPS_GUEST_ORDER_DIR/vm1" ]
}

shutdown_rig() {
  SCRIPT="$ROOT/node-manager/nixos-26/boot/hps-shutdown-storage.sh"
  export SHIM_LOG="$TEST_DIR/shim.log"
  : > "$SHIM_LOG"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/scripts" "$TEST_DIR/mirrors" "$TEST_DIR/iscsi" "$HPS_GUEST_ORDER_DIR"
  export PATH="$TEST_DIR/bin:$PATH"
  export HPS_SCRIPTS_DIR="$TEST_DIR/scripts" HPS_MIRROR_DIR="$TEST_DIR/mirrors" HPS_CONFIGFS_ISCSI="$TEST_DIR/iscsi"
  export HPS_SHUTDOWN_STEP_TIMEOUT=2 HPS_SHUTDOWN_GUEST_TIMEOUT=1
  for n in vm-stop mirror-stop iscsi-unexport; do
    printf '#!/usr/bin/env bash\necho "$(basename "$0") $*" >> "$SHIM_LOG"\n' > "$TEST_DIR/scripts/$n"
  done
  # virsh lists the providers first (alphabetical): the incident's order
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s\n' "$*" > "$TEST_DIR/bin/virsh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/zpool"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_DIR/bin/iscsiadm"
  chmod +x "$TEST_DIR"/bin/* "$TEST_DIR"/scripts/*
}

stops() {
  grep '^vm-stop ' "$SHIM_LOG" | cut -d' ' -f2 | paste -sd' ' -
}

@test "3: at one priority the consumers stop before the providers (s1: TCH before SCH)" {
  shutdown_rig s1-ips s1-sch-001 s1-sch-002 s1-tch-001 s1-tch-002
  for g in s1-ips s1-sch-001 s1-sch-002; do echo "4 1" > "$HPS_GUEST_ORDER_DIR/$g"; done
  for g in s1-tch-001 s1-tch-002; do echo "4 0" > "$HPS_GUEST_ORDER_DIR/$g"; done
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  # the members of one group stop at the same time: their order in the log is theirs to choose,
  # the consumers' group is wholly before the providers'
  [ "$(stops | cut -d' ' -f1-2 | tr ' ' '\n' | sort | paste -sd' ' -)" = "s1-tch-001 s1-tch-002" ]
  [ "$(stops | cut -d' ' -f3- | tr ' ' '\n' | sort | paste -sd' ' -)" = "s1-ips s1-sch-001 s1-sch-002" ]
  [[ "$output" == *"guest stop order: s1-tch-001 s1-tch-002 s1-ips s1-sch-001 s1-sch-002"* ]]
}

@test "4: priority decides first: 5 stops first, 1 last; a guest without a record counts as 3, a consumer" {
  shutdown_rig a-one b-five c-none d-three-provider
  echo "1 0" > "$HPS_GUEST_ORDER_DIR/a-one"
  echo "5 1" > "$HPS_GUEST_ORDER_DIR/b-five"
  echo "3 1" > "$HPS_GUEST_ORDER_DIR/d-three-provider"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(stops)" = "b-five c-none d-three-provider a-one" ]
}

@test "5: an unreadable or malformed record falls back to 3 / consumer" {
  shutdown_rig x y
  echo "nine yes" > "$HPS_GUEST_ORDER_DIR/x"
  echo "2 1" > "$HPS_GUEST_ORDER_DIR/y"
  run bash "$SCRIPT"
  [ "$(stops)" = "x y" ]
}

@test "6: node-poweroff goes through this ordering (systemctl poweroff runs hps-shutdown-storage)" {
  grep -q 'systemctl poweroff' "$ROOT/node-manager/nixos-26/scripts/node-poweroff"
  grep -q 'hps-shutdown-storage' "$ROOT/nix/modules/hps-common.nix"
}

# The guests of one group (same priority, same storage role) stop at the same time, the groups one
# after the other (lab 2026-12-02: five machines one by one outlasted the IPS wait of 120 s).
# The fake vm-stop logs "begin <vm>", waits until the peers named in $TEST_DIR/peers/<vm> have
# logged their own begin (the wait is bounded: at most 300 checks of the log, 10 ms apart), then logs "end <vm>".
# A vm-stop that runs one guest at a time never sees its peer begin, so it is cut off by the
# budget and the order below does not come out.
group_rig() {
  shutdown_rig "$@"
  mkdir -p "$TEST_DIR/peers"
  mkdir -p "$TEST_DIR/iscsi/iqn.2026-12.hps.lab:a"
  touch "$TEST_DIR/mirrors/m0.json"
  cat > "$TEST_DIR/scripts/vm-stop" <<'SHIM'
#!/usr/bin/env bash
vm=$1
echo "begin $vm" >> "$SHIM_LOG"
if [[ -r "$TEST_DIR/peers/$vm" ]]; then
  for peer in $(cat "$TEST_DIR/peers/$vm"); do
    n=0
    until grep -q "^begin $peer\$" "$SHIM_LOG"; do
      n=$((n + 1))
      [[ "$n" -lt 300 ]] || break
      sleep 0.01
    done
  done
fi
echo "end $vm" >> "$SHIM_LOG"
[[ "$vm" != "${FAKE_FAIL_VM:-}" ]] || exit 1
exit 0
SHIM
  chmod +x "$TEST_DIR/scripts/vm-stop"
  # a1 a2: priority 5 consumers; b1 b2: priority 3 consumers; c1: priority 3 provider
  for g in a1 a2; do echo "5 0" > "$HPS_GUEST_ORDER_DIR/$g"; done
  for g in b1 b2; do echo "3 0" > "$HPS_GUEST_ORDER_DIR/$g"; done
  echo "3 1" > "$HPS_GUEST_ORDER_DIR/c1"
  echo "a2" > "$TEST_DIR/peers/a1"
  echo "a1" > "$TEST_DIR/peers/a2"
  echo "b2" > "$TEST_DIR/peers/b1"
  echo "b1" > "$TEST_DIR/peers/b2"
}

# the begin/end lines n..m of the log, sorted (the members of a group may log in either order)
phase() {
  sed -n "$1,$2p" "$SHIM_LOG" | sort | paste -sd, -
}

@test "7: a group's members are all started before any is waited for; the groups run strictly in order" {
  group_rig a1 a2 b1 b2 c1
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(phase 1 2)" = "begin a1,begin a2" ]
  [ "$(phase 3 4)" = "end a1,end a2" ]
  [ "$(phase 5 6)" = "begin b1,begin b2" ]
  [ "$(phase 7 8)" = "end b1,end b2" ]
  [ "$(phase 9 10)" = "begin c1,end c1" ]
  [[ "$output" == *"stopping 2 guest(s) together (priority 5, storage consumers): a1 a2"* ]]
  [[ "$output" == *"stopping 1 guest(s) together (priority 3, storage providers): c1"* ]]
}

@test "8: a stop that fails in a group is a fault of its own, its sibling is still stopped and the next group still runs" {
  group_rig a1 a2 b1 b2 c1
  FAKE_FAIL_VM=a1 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAULT: guest a1 did not stop (exit 1)"* ]]
  [[ "$output" != *"FAULT: guest a2"* ]]
  grep -qx 'end a2' "$SHIM_LOG"
  [ "$(phase 5 6)" = "begin b1,begin b2" ]
  grep -qx 'end c1' "$SHIM_LOG"
  grep -q -e '^mirror-stop' "$SHIM_LOG"
}

@test "9: the mirrors, the targets and the logout come only after every guest has stopped" {
  group_rig a1 a2 b1 b2 c1
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  last_end=$(grep -n '^end ' "$SHIM_LOG" | tail -1 | cut -d: -f1)
  first_storage=$(grep -n -e '^mirror-stop' -e '^iscsi-unexport' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ "$last_end" -lt "$first_storage" ]
  [ "$(grep -c '^end ' "$SHIM_LOG")" -eq 5 ]
  [ "$(grep -c -e '^mirror-stop' -e '^iscsi-unexport' "$SHIM_LOG")" -eq 2 ]
}
