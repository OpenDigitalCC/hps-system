#!/usr/bin/env bats
#
# Resource isolation, host side: host-reserve-apply (machine.slice limits and
# the ZFS ARC cap from the cluster keys, defaults when they are absent) and the
# read-only host-resources; their allowlist entries and the boot unit.

bats_require_minimum_version 1.5.0
load p2_30_helpers

ROOT="${BATS_TEST_DIRNAME}/../.."

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-251.XXXXXX")"
  export TEST_DIR
  p2_setup_dirs
  export HPS_RUN_DIR="$TEST_DIR/run"
  export HPS_ROLES_FILE="$TEST_DIR/roles"
  export HPS_MEMINFO="$TEST_DIR/meminfo"
  export HPS_CPU_ONLINE="$TEST_DIR/cpu-online"
  export HPS_ZFS_PARAMS="$TEST_DIR/zfs-params"
  export HPS_MODPROBE_DIR="$TEST_DIR/modprobe.d"
  export HPS_CGROUP_ROOT="$TEST_DIR/cgroup"
  export HPS_ARCSTATS="$TEST_DIR/arcstats"
  export HPS_BOOTSTRAP_CONF="$TEST_DIR/bootstrap.conf"
  echo "SCH,TCH" > "$HPS_ROLES_FILE"
  mem 65536
  echo "0-31" > "$HPS_CPU_ONLINE"
  mkdir -p "$HPS_ZFS_PARAMS"
  echo 0 > "$HPS_ZFS_PARAMS/zfs_arc_max"
  # curl: cmd=cluster_variable&name=<k> answers $STATE/key.<k>, cmd=host_variable&name=<k>
  # $STATE/hostkey.<k> (the registry TYPE), else HTTP 404 (exit 22).
  cat > "$TEST_DIR/bin/curl" <<'SHIM'
#!/usr/bin/env bash
echo "curl $*" >> "$SHIM_LOG"
[[ "${FAKE_CURL_RC:-0}" -ne 0 ]] && exit "$FAKE_CURL_RC"
url=${*: -1}
k=${url##*name=}
case "$url" in *cmd=host_variable*) f="$STATE/hostkey.$k" ;; *) f="$STATE/key.$k" ;; esac
[[ -e "$f" ]] || exit 22
cat "$f"
SHIM
  cat > "$TEST_DIR/bin/systemctl" <<'SHIM'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SHIM_LOG"
[[ "$1" == show ]] && printf 'AllowedCPUs=2-31\nCPUWeight=50\nIOWeight=50\nMemoryMax=40265318400\n'
exit "${FAKE_SYSTEMCTL_RC:-0}"
SHIM
  chmod +x "$TEST_DIR"/bin/*
}

teardown() {
  rm -rf "$TEST_DIR"
}

# mem <MiB>: MemTotal in the fake meminfo.
mem() {
  printf 'MemTotal:       %s kB\nMemAvailable:   %s kB\n' "$(($1 * 1024))" "$(($1 * 512))" > "$HPS_MEMINFO"
}

key() { printf '%s\n' "$2" > "$STATE/key.$1"; }
hostkey() { printf '%s\n' "$2" > "$STATE/hostkey.$1"; }

setprop() { grep '^systemctl set-property' "$SHIM_LOG"; }

@test "defaults on a converged 32-CPU 64 GiB host: 2 CPUs and 6553 MiB kept, ARC 25%, the rest to machine.slice" {
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "HOST-RESERVE roles=SCH,TCH roles_from=image cpus=32 host_cpus=0-1 guest_cpus=2-31 mem_total_mib=65536 host_mem_mib=6553 arc_max_mib=16384 guest_mem_max_mib=42599" ]
  [ "$(setprop)" = "systemctl set-property --runtime machine.slice AllowedCPUs=2-31 CPUWeight=50 IOWeight=50 MemoryMax=42599M" ]
  [ "$(cat "$HPS_ZFS_PARAMS/zfs_arc_max")" = "$((16384 * 1048576))" ]
  grep -qx "options zfs zfs_arc_max=$((16384 * 1048576))" "$HPS_MODPROBE_DIR/hps-zfs-arc.conf"
  grep -qx "guest_mem_max_mib=42599" "$HPS_RUN_DIR/host-reserve"
  grep -qx "roles_from=image" "$HPS_RUN_DIR/host-reserve"
  [ "$(grep -c 'cmd=cluster_variable&name=' "$SHIM_LOG")" -eq 4 ]
  [ "$(grep -c 'cmd=host_variable.*name=TYPE' "$SHIM_LOG")" -eq 1 ]
  [[ "$output" == *"no TYPE assigned in the registry: roles from the image (SCH,TCH)"* ]]
}

#--- IPS-34 item 13: the roles are the node's assigned TYPE, read through the boot channel

@test "registry TYPE TCH on the converged image: no ARC cap, the full budget to the guests" {
  hostkey TYPE TCH
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "HOST-RESERVE roles=TCH roles_from=registry cpus=32 host_cpus=0-1 guest_cpus=2-31 mem_total_mib=65536 host_mem_mib=6553 arc_max_mib=- guest_mem_max_mib=58983" ]
  [ "$(cat "$HPS_ZFS_PARAMS/zfs_arc_max")" = 0 ]
  [ ! -e "$HPS_MODPROBE_DIR/hps-zfs-arc.conf" ]
  [ "$(setprop)" = "systemctl set-property --runtime machine.slice AllowedCPUs=2-31 CPUWeight=50 IOWeight=50 MemoryMax=58983M" ]
  grep -qx "roles=TCH" "$HPS_RUN_DIR/host-reserve"
  grep -qx "roles_from=registry" "$HPS_RUN_DIR/host-reserve"
  [[ "$output" != *"roles from the image"* ]]
}

@test "a 6 GiB nested TCH (the s1/s2/s3 case): 2048 kept, 4096 to guests, no ARC taken" {
  echo "0-3" > "$HPS_CPU_ONLINE"
  mem 6144
  hostkey TYPE TCH
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"roles=TCH roles_from=registry cpus=4 host_cpus=0 guest_cpus=1-3 mem_total_mib=6144 host_mem_mib=2048 arc_max_mib=- guest_mem_max_mib=4096" ]]
}

@test "registry TYPE SCH,TCH or SCH: unchanged from the image roles" {
  hostkey TYPE SCH,TCH
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "HOST-RESERVE roles=SCH,TCH roles_from=registry cpus=32 host_cpus=0-1 guest_cpus=2-31 mem_total_mib=65536 host_mem_mib=6553 arc_max_mib=16384 guest_mem_max_mib=42599" ]
  hostkey TYPE SCH
  : > "$SHIM_LOG"
  echo "TCH" > "$HPS_ROLES_FILE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "HOST-RESERVE roles=SCH roles_from=registry "*"arc_max_mib=16384 guest_mem_max_mib=-" ]]
  run ! grep -q '^systemctl' "$SHIM_LOG"
}

@test "a registry TYPE that is not a role list, or the IPS unreachable: the image roles, logged" {
  hostkey TYPE 'tch 4'
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"registry TYPE 'tch4' is not a role list: the image roles used"* ]]
  [[ "${lines[-1]}" == "HOST-RESERVE roles=SCH,TCH roles_from=image "* ]]
  hostkey TYPE TCH
  FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cannot read TYPE from the IPS (curl exit 7): the image roles used"* ]]
  [[ "${lines[-1]}" == "HOST-RESERVE roles=SCH,TCH roles_from=image "* ]]
}

# Cold start of a layer host that runs the boot server itself (base-001, 2026-12-16): the first run came before the boot server answered, said
# "no TYPE assigned" and left no role and no guest limit for 30 minutes.
@test "the boot server did not answer: said as such (not 'no TYPE assigned'), the image roles for now; exit 0, or 75 where the unit asks for a retry" {
  FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the boot server did not answer: roles from the image (SCH,TCH)"* ]]
  [[ "$output" != *"no TYPE assigned"* ]]
  [[ "$output" == *"HOST-RESERVE roles=SCH,TCH roles_from=image "* ]]
  HPS_RESERVE_RETRY_EXIT=75 FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 75 ]
  [[ "$output" == *"HOST-RESERVE roles=SCH,TCH roles_from=image "* ]]
  grep -qx "roles_from=image" "$HPS_RUN_DIR/host-reserve"
  # no mark is left in the run directory
  run ! compgen -G "$HPS_RUN_DIR/.host-reserve-unreachable.*"
}

@test "a TYPE that is absent (HTTP 404) is still 'no TYPE assigned', and asks for no retry" {
  HPS_RESERVE_RETRY_EXIT=75 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no TYPE assigned in the registry: roles from the image (SCH,TCH)"* ]]
  [[ "$output" != *"did not answer"* ]]
}

@test "the boot server did not answer and a record made from the registry exists: it and its limits are kept, nothing is applied" {
  hostkey TYPE TCH
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  grep -qx "roles_from=registry" "$HPS_RUN_DIR/host-reserve"
  cp "$HPS_RUN_DIR/host-reserve" "$TEST_DIR/record.before"
  : > "$SHIM_LOG"
  HPS_RESERVE_RETRY_EXIT=75 FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the boot server did not answer: the record made from the registry (roles=TCH"*"kept"* ]]
  [[ "$output" != *"HOST-RESERVE"* ]]
  cmp "$HPS_RUN_DIR/host-reserve" "$TEST_DIR/record.before"
  run ! setprop
  # a record made from the image is not a good one: it is applied again
  sed -i 's/^roles_from=registry/roles_from=image/' "$HPS_RUN_DIR/host-reserve"
  HPS_RESERVE_RETRY_EXIT=75 FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 75 ]
  grep -qx "roles_from=image" "$HPS_RUN_DIR/host-reserve"
}

@test "the refresh unit asks for a retry on an unanswered run: 45 s apart, bounded, the script's own failures as before" {
  local U="$ROOT/bootstrap/units/hps-reserve-refresh.service"
  grep -qx 'Environment=HPS_RESERVE_RETRY_EXIT=75' "$U"
  grep -qx 'ExecStart=/usr/local/sbin/host-reserve-apply' "$U"
  grep -qx 'SuccessExitStatus=1 2' "$U"
  grep -qx 'Restart=on-failure' "$U"
  grep -qx 'RestartSec=45' "$U"
  grep -qx 'StartLimitBurst=12' "$U"
  grep -qx 'StartLimitIntervalSec=1200' "$U"
  # the timer is as it was: 3 minutes after the boot, then every 30 minutes
  grep -qx 'OnBootSec=3min' "$ROOT/bootstrap/units/hps-reserve-refresh.timer"
  grep -qx 'OnUnitActiveSec=30min' "$ROOT/bootstrap/units/hps-reserve-refresh.timer"
}

@test "the boot unit's script runs after the network, so the registry TYPE is reachable" {
  awk '/systemd.services.hps-host-reserve/,/^  };/' "$ROOT/nix/modules/hps-node.nix" | grep -qF 'wants = [ "network-online.target" ];'
}

@test "small host: 1 CPU of 4, at least 2048 MiB kept, ARC at least 1024 MiB" {
  echo "0-3" > "$HPS_CPU_ONLINE"
  mem 8192
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"host_cpus=0 guest_cpus=1-3 mem_total_mib=8192 host_mem_mib=2048 arc_max_mib=2048 guest_mem_max_mib=4096" ]]
  mem 2048
  : > "$SHIM_LOG"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: RAM 2048 MiB less host 2048 MiB and ARC 1024 MiB leaves -1024 MiB for guests; 512 MiB used"* ]]
  [[ "${lines[-1]}" == *"arc_max_mib=1024 guest_mem_max_mib=512" ]]
}

@test "the cluster keys win over the defaults" {
  key host_reserve_cpus 4
  key host_reserve_mem_mib 8192
  key zfs_arc_max_pct 10
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"host_cpus=0-3 guest_cpus=4-31 mem_total_mib=65536 host_mem_mib=8192 arc_max_mib=6553 guest_mem_max_mib=50791" ]]
  [ "$(setprop)" = "systemctl set-property --runtime machine.slice AllowedCPUs=4-31 CPUWeight=50 IOWeight=50 MemoryMax=50791M" ]
}

@test "host_reserve_cpus 0 keeps none: every CPU to guests" {
  key host_reserve_cpus 0
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"host_cpus=none guest_cpus=0-31 "* ]]
}

@test "a reserve of every CPU leaves one to the guests; a bad value takes the default, logged" {
  echo "0-3" > "$HPS_CPU_ONLINE"
  key host_reserve_cpus 8
  key zfs_arc_max_pct 95
  key host_reserve_mem_mib lots
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"host_reserve_cpus 8 leaves no CPU of 4 to guests: 3 kept"* ]]
  [[ "$output" == *"zfs_arc_max_pct '95' is not 1-90: default used"* ]]
  [[ "$output" == *"host_reserve_mem_mib 'lots' is not 256-16777216: default used"* ]]
  [[ "${lines[-1]}" == *"host_cpus=0-2 guest_cpus=3 mem_total_mib=65536 host_mem_mib=6553 arc_max_mib=16384 "* ]]
}

@test "a sparse online list keeps its gaps: 0-3,8-11 reserves 0, guests 1-3,8-11" {
  echo "0-3,8-11" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"cpus=8 host_cpus=0 guest_cpus=1-3,8-11 "* ]]
}

@test "the IPS unreachable or absent: defaults, still applied" {
  FAKE_CURL_RC=7 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cannot read host_reserve_cpus from the IPS (curl exit 7): default used"* ]]
  [[ "${lines[-1]}" == *"host_cpus=0-1 "* ]]
  echo "BOOT_IMAGE=bzImage" > "$HPS_CMDLINE"
  : > "$SHIM_LOG"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  run ! grep -q '^curl' "$SHIM_LOG"
  setprop
}

@test "storage only (SCH): ARC cap, no machine.slice call; compute only (TCH): machine.slice, no ARC" {
  echo "SCH" > "$HPS_ROLES_FILE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  run ! grep -q '^systemctl' "$SHIM_LOG"
  [ "$(cat "$HPS_ZFS_PARAMS/zfs_arc_max")" -gt 0 ]
  echo "TCH" > "$HPS_ROLES_FILE"
  echo 0 > "$HPS_ZFS_PARAMS/zfs_arc_max"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_ZFS_PARAMS/zfs_arc_max")" = 0 ]
  [[ "${lines[-1]}" == *"arc_max_mib=- guest_mem_max_mib=58983" ]]
}

@test "no roles: nothing set, only the record" {
  rm -f "$HPS_ROLES_FILE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "HOST-RESERVE roles=none roles_from=none "*"guest_cpus=- "*"arc_max_mib=- guest_mem_max_mib=-" ]]
  run ! grep -q '^systemctl' "$SHIM_LOG"
  [ -s "$HPS_RUN_DIR/host-reserve" ]
}

@test "zfs not loaded: the ARC cap waits in modprobe.d" {
  rm -rf "$HPS_ZFS_PARAMS"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"zfs module not loaded"* ]]
  grep -q "options zfs zfs_arc_max=" "$HPS_MODPROBE_DIR/hps-zfs-arc.conf"
}

@test "idempotent: the same run twice sets the same values" {
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  first=${lines[-1]}
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$first" ]
  [ "$(setprop | sort -u | wc -l)" -eq 1 ]
}

@test "systemctl failing is exit 1; an argument is usage 2" {
  FAKE_SYSTEMCTL_RC=1 run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 1 ]
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply" --now
  [ "$status" -eq 2 ]
}

#--- host-resources (read-only)

@test "host-resources: before any apply it says so; after, it shows the record, the slice, the cgroup, ZFS, memory" {
  run bash "$ROOT/node-manager/nixos-26/scripts/host-resources"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESERVE none (host-reserve-apply has not run this boot)"* ]]
  [[ "$output" == *"ZFS none (module not loaded)"* ]]
  [[ "$output" == *"CGROUP machine.slice cpus=- memory_max=- memory_current_mib=-"* ]]
  bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply" > /dev/null 2>&1
  mkdir -p "$HPS_CGROUP_ROOT/machine.slice"
  echo "2-31" > "$HPS_CGROUP_ROOT/machine.slice/cpuset.cpus.effective"
  echo "$((42599 * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.max"
  echo "$((1024 * 1048576))" > "$HPS_CGROUP_ROOT/machine.slice/memory.current"
  printf 'c_max 4 %s\nsize 4 %s\n' "$((16384 * 1048576))" "$((100 * 1048576))" > "$HPS_ARCSTATS"
  : > "$SHIM_LOG"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-resources"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESERVE roles=SCH,TCH roles_from=image cpus=32 host_cpus=0-1 guest_cpus=2-31 "* ]]
  [[ "$output" == *"SLICE machine.slice AllowedCPUs=2-31 CPUWeight=50 IOWeight=50 MemoryMax=40265318400"* ]]
  [[ "$output" == *"CGROUP machine.slice cpus=2-31 memory_max=$((42599 * 1048576)) memory_current_mib=1024"* ]]
  [[ "$output" == *"ZFS arc_max_mib=16384 arc_size_mib=100"* ]]
  [[ "$output" == *"MEM total_mib=65536 available_mib=32768"* ]]
  run ! grep -q 'set-property' "$SHIM_LOG"
}

@test "host-resources: running guests and their memory when virsh is there" {
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
[[ "$1" == "-c" ]] && shift 2
case "$1" in
  list) printf 'g1\ng2\n\n' ;;
  dominfo) printf 'Name: %s\nMax memory:     2097152 KiB\n' "$2" ;;
esac
SHIM
  chmod +x "$TEST_DIR/bin/virsh"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-resources"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GUESTS running=2 memory_mib=4096"* ]]
}

#--- wiring

@test "both scripts are allowlisted under profile node, executable, shellcheck clean, no library sourcing" {
  local s nix="$ROOT/nix/modules/hps-ctrl-exec.nix" sd="$ROOT/node-manager/nixos-26/scripts"
  for s in host-reserve-apply host-resources; do
    grep -qF "$s.source = mkScript \"$s\" (scriptsDir + \"/$s\");" "$nix"
    grep -qF "$s.options.profile = \"node\";" "$nix"
    [ -x "$sd/$s" ]
    [ "$(head -1 "$sd/$s")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$sd/$s"
    shellcheck -S warning "$sd/$s"
    run ! bash -c "grep -v '^[[:space:]]*#' '$sd/$s' | grep -E '^[[:space:]]*(source|\\.)[[:space:]]'"
  done
}

@test "the boot unit runs the allowlisted script, after the network, before pairing" {
  local nix="$ROOT/nix/modules/hps-node.nix"
  grep -q 'systemd.services.hps-host-reserve' "$nix"
  grep -qF 'ExecStart = "${pkgs.bash}/bin/bash /opt/ctrl-exec-scripts/host-reserve-apply";' "$nix"
  awk '/systemd.services.hps-host-reserve/,/^  };/' "$nix" | grep -qF 'before = [ "hps-node-init.service" ];'
  awk '/systemd.services.hps-host-reserve/,/^  };/' "$nix" | grep -qF '"network-online.target"'
}

@test "host-resources: without systemd libvirt's guests are under /machine, and that group is what it shows" {
  mkdir -p "$HPS_CGROUP_ROOT/machine"
  echo "1" > "$HPS_CGROUP_ROOT/machine/cpuset.cpus.effective"
  echo "4063232000" > "$HPS_CGROUP_ROOT/machine/memory.max"
  echo "536870912" > "$HPS_CGROUP_ROOT/machine/memory.current"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-resources"
  [[ "$output" == *"CGROUP machine.slice cpus=1 memory_max=4063232000 memory_current_mib=512"* ]]
}

# Rebuild R1, L3: the base (TYPE BASE) keeps 2 CPUs and 8 GiB for itself and gives everything else to its machines; no ARC cap, no min_free.
@test "base: a 48-thread 250 GiB host keeps 2 CPUs and 8192 MiB, the rest to machine.slice, no ARC cap" {
  echo "BASE" > "$HPS_ROLES_FILE"
  mem 257708
  echo "0-47" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "HOST-RESERVE roles=BASE roles_from=image cpus=48 host_cpus=0-1 guest_cpus=2-47 mem_total_mib=257708 host_mem_mib=8192 arc_max_mib=- guest_mem_max_mib=249516" ]
  [ "$(setprop)" = "systemctl set-property --runtime machine.slice AllowedCPUs=2-47 CPUWeight=50 IOWeight=50 MemoryMax=249516M" ]
  [ ! -e "$HPS_MODPROBE_DIR/hps-zfs-arc.conf" ]
  grep -qx 'min_free_mib=-' "$HPS_RUN_DIR/host-reserve"
}

@test "base: the cluster keys, when set, still decide; a host with fewer than 3 CPUs keeps one" {
  echo "BASE" > "$HPS_ROLES_FILE"
  key host_reserve_mem_mib 4096
  key host_reserve_cpus 4
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == *"host_cpus=0-3"*"host_mem_mib=4096"* ]]
  rm -f "$STATE/key.host_reserve_mem_mib" "$STATE/key.host_reserve_cpus"
  echo "0-1" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [[ "${lines[-1]}" == *"host_cpus=0 "*"guest_cpus=1 "* ]]
}

# A bootstrap layer host booted from its disk has no hps.ips= on its kernel line; the boot server is IPS_ADDRESS of bootstrap.conf. Without it
# the host's TYPE (BSL,BASE) is not read, the roles are the image's (BSL) and the record has no guest limit (hps-workload capacity: base-001).
@test "layer host: no hps.ips= on the kernel line, IPS_ADDRESS of bootstrap.conf: the registry TYPE BSL,BASE gives a guest limit" {
  echo "BSL" > "$HPS_ROLES_FILE"
  echo "BOOT_IMAGE=vmlinuz root=/dev/sda2" > "$HPS_CMDLINE"
  printf 'KVM_NESTED=yes\nIPS_ADDRESS="10.9.8.7"\n' > "$HPS_BOOTSTRAP_CONF"
  hostkey TYPE BSL,BASE
  mem 257708
  echo "0-47" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "HOST-RESERVE roles=BSL,BASE roles_from=registry cpus=48 host_cpus=0-1 guest_cpus=2-47 mem_total_mib=257708 host_mem_mib=8192 arc_max_mib=- guest_mem_max_mib=249516" ]
  grep -q 'curl .*http://10.9.8.7/cgi-bin/boot_manager.sh?cmd=host_variable&name=TYPE' "$SHIM_LOG"
}

# base-001 runs the boot server in a container on itself: the request arrives from an address the server does not know as the host's, so the
# host names itself (hps.mac= of the kernel line, else BOOT_NIC_MAC of bootstrap.conf) for the read of TYPE, and for no other key.
@test "layer host: TYPE is read with mac= from hps.mac= of the kernel line, other keys without it" {
  echo "BSL" > "$HPS_ROLES_FILE"
  echo "BOOT_IMAGE=vmlinuz hps.mac=38:EA:A7:36:03:D8 hps.ips=10.100.1.1 hps.bundle=kept" > "$HPS_CMDLINE"
  hostkey TYPE BSL,BASE
  mem 257797
  echo "0-47" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  grep -q 'curl .*http://10.100.1.1/cgi-bin/boot_manager.sh?cmd=host_variable&mac=38eaa73603d8&name=TYPE' "$SHIM_LOG"
  [[ "${lines[-1]}" == *"roles=BSL,BASE roles_from=registry "*"guest_cpus=2-47 "* ]]
  run ! grep -q 'cluster_variable&mac=' "$SHIM_LOG"
}

@test "layer host: without hps.mac= the MAC is BOOT_NIC_MAC of bootstrap.conf; no MAC, no mac=" {
  echo "BOOT_IMAGE=vmlinuz hps.ips=10.100.1.1" > "$HPS_CMDLINE"
  printf 'BOOT_NIC_MAC=52:54:00:bc:03:4f\n' > "$HPS_BOOTSTRAP_CONF"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  grep -q 'host_variable&mac=525400bc034f&name=TYPE' "$SHIM_LOG"
  : > "$SHIM_LOG"
  rm -f "$HPS_BOOTSTRAP_CONF"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  grep -q 'cmd=host_variable&name=TYPE' "$SHIM_LOG"
}

@test "boot_manager: mac= names the host for the read of TYPE only, only when the address named no registered host, and writes stay refused" {
  local cgi="$ROOT/http/cgi-bin/boot_manager.sh"
  grep -qF '"$var_name" == "TYPE" ]] && cgi_param exists mac && ! host_registry "$mac" exists' "$cgi"
  # the refusal of a write comes before the mac= rule
  [ "$(grep -n 'host_variable is read-only over CGI' "$cgi" | head -n 1 | cut -d: -f1)" -lt "$(grep -n 'cgi_param exists mac' "$cgi" | head -n 1 | cut -d: -f1)" ]
}

@test "layer host: neither hps.ips= nor IPS_ADDRESS: the image roles, no curl, said" {
  echo "BSL" > "$HPS_ROLES_FILE"
  echo "BOOT_IMAGE=vmlinuz" > "$HPS_CMDLINE"
  printf 'KVM_NESTED=yes\n' > "$HPS_BOOTSTRAP_CONF"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no IPS_ADDRESS in bootstrap.conf"* ]]
  [[ "${lines[-1]}" == *"roles=BSL roles_from=image "*"guest_mem_max_mib=-" ]]
  run ! grep -q '^curl' "$SHIM_LOG"
}

@test "base: a TCH host is as before (the base's defaults are for BASE only)" {
  echo "TCH" > "$HPS_ROLES_FILE"
  mem 257708
  echo "0-47" > "$HPS_CPU_ONLINE"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-reserve-apply"
  [[ "${lines[-1]}" == *"host_mem_mib=25770"* ]]
}

@test "host-resources: GUESTS memory_mib is the memory the guests have now (Used memory), memory_max_mib the memory they can be given (Max memory)" {
  cat > "$TEST_DIR/bin/virsh" <<'SHIM'
#!/usr/bin/env bash
[[ "$1" == "-c" ]] && shift 2
case "$1" in
  list) printf 'g1\ng2\n\n' ;;
  dominfo) printf 'Name: %s\nMax memory:     4194304 KiB\nUsed memory:    1048576 KiB\n' "$2" ;;
esac
SHIM
  chmod +x "$TEST_DIR/bin/virsh"
  run bash "$ROOT/node-manager/nixos-26/scripts/host-resources"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GUESTS running=2 memory_mib=2048 memory_max_mib=8192"* ]]
}
