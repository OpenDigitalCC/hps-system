#!/usr/bin/env bats
#
# vm-resources-set: the memory balloon and the CPU count of a running guest, within the maximums it was defined with, READ BACK.
# Stateful virsh shim: $STATE/dom.<vm> holds "max_kib used_kib balloon_kib vcpu_max vcpu_now"; FAKE_BALLOON_STUCK keeps the balloon
# where it is after setmem (a guest that gives nothing back), FAKE_BALLOON_HALF moves it half way.

bats_require_minimum_version 1.5.0
load p2_30_helpers

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-526.XXXXXX")"
  export TEST_DIR
  export HPS_VM_STEP=0.01
  p2_setup_dirs
  SCRIPT="$S/vm-resources-set"
  echo running > "$STATE/domstate.g1"
  echo "4194304 1048576 1048576 4 1" > "$STATE/res.g1"
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
echo "virsh $*" >> "$SHIM_LOG"
shift 2  # -c qemu:///system
read -r maxk usedk balk vmax vnow < "$STATE/res.$2" 2> /dev/null || true
case "$1" in
  domstate) cat "$STATE/domstate.$2" 2> /dev/null || { echo "error: no domain" >&2; exit 1; } ;;
  dominfo) printf 'Max memory:     %s KiB\nUsed memory:    %s KiB\nCPU(s):         %s\n' "$maxk" "$usedk" "$vnow" ;;
  dommemstat) [[ -z "${FAKE_NO_STAT:-}" ]] || exit 1; printf 'actual %s\nrss 1000\n' "$balk" ;;
  vcpucount)
    case "$3 $4" in
      "--maximum --live" | "--maximum --config") echo "$vmax" ;;
      "--current --live" | "--current --config") echo "$vnow" ;;
    esac ;;
  setmem)
    [[ -n "${FAKE_SETMEM_RC:-}" ]] && exit "$FAKE_SETMEM_RC"
    new=$3
    [[ -z "${FAKE_BALLOON_STUCK:-}" ]] || new=$balk
    [[ -z "${FAKE_BALLOON_HALF:-}" ]] || new=$(( (balk + new) / 2 ))
    echo "$maxk $3 $new $vmax $vnow" > "$STATE/res.$2" ;;
  setvcpus)
    [[ -n "${FAKE_SETVCPUS_RC:-}" ]] && exit "$FAKE_SETVCPUS_RC"
    n=$3
    [[ -z "${FAKE_VCPU_STUCK:-}" ]] || n=$vnow
    echo "$maxk $usedk $balk $vmax $n" > "$STATE/res.$2" ;;
esac
SHIM
  chmod +x "$TEST_DIR"/bin/*
}

teardown() { rm -rf "$TEST_DIR"; }

@test "is executable, env shebang, set -euo pipefail, shellcheck clean" {
  [ -x "$SCRIPT" ]
  [ "$(head -1 "$SCRIPT")" = "#!/usr/bin/env bash" ]
  grep -q '^set -euo pipefail' "$SCRIPT"
  shellcheck -S warning "$SCRIPT"
}

@test "memory raised within the maximum: setmem --live --config, the balloon read back, the marked line" {
  run --separate-stderr bash "$SCRIPT" g1 memory 2048 --wait 3
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 memory raised asked=2048 actual=2048" ]
  run grep "setmem" "$SHIM_LOG"
  [[ "${lines[0]}" == "virsh -c qemu:///system setmem g1 2097152 --live --config" || "${lines[0]}" == *"setmem g1 2097152 --live --config" ]]
}

@test "memory raised to the figure it has: unchanged, nothing called" {
  run --separate-stderr bash "$SCRIPT" g1 memory 1024
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 memory unchanged asked=1024 actual=1024" ]
  run ! grep "setmem" "$SHIM_LOG"
}

@test "memory above the maximum, below the floor, or on a guest that is not running: refused, nothing changed" {
  run --separate-stderr bash "$SCRIPT" g1 memory 4097
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"above the maximum the guest was defined with (4096 MiB)"* ]]
  run --separate-stderr bash "$SCRIPT" g1 memory 128
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"below the floor of 256 MiB"* ]]
  echo "shut off" > "$STATE/domstate.g1"
  run --separate-stderr bash "$SCRIPT" g1 memory 2048
  [ "$status" -eq 3 ]
  run ! grep "setmem" "$SHIM_LOG"
}

@test "a raise that does not arrive within the wait: exit 1 with the marked failure line" {
  FAKE_BALLOON_STUCK=1 run --separate-stderr bash "$SCRIPT" g1 memory 2048 --wait 1
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"VM-RES-FAILED g1 memory the balloon is at 1024 MiB after 1 s, asked 2048 MiB"* ]]
  [ -z "$output" ]
}

@test "a lower the guest gives back in full: lowered; the guest gives back part: requested, exit 0, never forced" {
  echo "4194304 3145728 3145728 4 1" > "$STATE/res.g1"
  run --separate-stderr bash "$SCRIPT" g1 memory 2048 --wait 2
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 memory lowered asked=2048 actual=2048" ]
  echo "4194304 3145728 3145728 4 1" > "$STATE/res.g1"
  FAKE_BALLOON_HALF=1 run --separate-stderr bash "$SCRIPT" g1 memory 1024 --wait 1
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 memory requested asked=1024 actual=2048" ]
  [[ "$stderr" == *"not forced"* ]]
  echo "4194304 3145728 3145728 4 1" > "$STATE/res.g1"
  FAKE_BALLOON_STUCK=1 run --separate-stderr bash "$SCRIPT" g1 memory 1024 --wait 1
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 memory requested asked=1024 actual=3072" ]
}

@test "libvirt refuses setmem: exit 5, not applied" {
  FAKE_SETMEM_RC=1 run --separate-stderr bash "$SCRIPT" g1 memory 2048
  [ "$status" -eq 5 ]
  [[ "$stderr" == *"not applied, nothing changed"* ]]
}

@test "a node that gives no balloon figure: the failure is said, not guessed" {
  FAKE_NO_STAT=1 run --separate-stderr bash "$SCRIPT" g1 memory 2048 --wait 1
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"VM-RES-FAILED g1 memory"* ]]
}

@test "vcpus raised: setvcpus --live --config, the count read back, the guest must online them" {
  run --separate-stderr bash "$SCRIPT" g1 vcpus 3
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES g1 vcpus raised asked=3 actual=3" ]
  [[ "$stderr" == *"VM-RES-NOTE g1 vcpus"*"must bring the added ones online"* ]]
  [[ "$stderr" == *"of which the guest has online: not known to HPS"* ]]
  run grep "setvcpus" "$SHIM_LOG"
  [[ "${lines[0]}" == *"setvcpus g1 3 --live --config" ]]
}

@test "vcpus above the maximum, and a decrease: refused, nothing changed" {
  run --separate-stderr bash "$SCRIPT" g1 vcpus 5
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"above the maximum the guest was defined with (4)"* ]]
  echo "4194304 1048576 1048576 4 3" > "$STATE/res.g1"
  run --separate-stderr bash "$SCRIPT" g1 vcpus 2
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"not done live"* ]]
  run ! grep "setvcpus" "$SHIM_LOG"
  run --separate-stderr bash "$SCRIPT" g1 vcpus 3
  [ "$output" = "VM-RES g1 vcpus unchanged asked=3 actual=3" ]
}

@test "the hypervisor reports no new count: exit 1 with the marked failure line" {
  FAKE_VCPU_STUCK=1 run --separate-stderr bash "$SCRIPT" g1 vcpus 3
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"VM-RES-FAILED g1 vcpus the hypervisor reports 1 CPUs after"* ]]
}

@test "--probe changes nothing and says the state, the maximums and the figures now" {
  run --separate-stderr bash "$SCRIPT" --probe g1
  [ "$status" -eq 0 ]
  [ "$output" = "VM-RES-PROBE g1 running memory-max=4096 memory-now=1024 vcpus-max=4 vcpus-now=1 floor=256" ]
  run ! grep -E "setmem|setvcpus" "$SHIM_LOG"
  run bash "$SCRIPT" --probe nope
  [ "$status" -eq 4 ]
}

@test "a guest that is not defined: exit 4; bad arguments: usage" {
  run bash "$SCRIPT" nope memory 2048
  [ "$status" -eq 4 ]
  run bash "$SCRIPT" g1 memory x
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" g1 disk 2
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" g1 vcpus 2 --wait 5
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" 'Bad Name' memory 2048
  [ "$status" -eq 2 ]
}
