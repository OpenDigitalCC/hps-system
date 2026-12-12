#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# Warm readiness of the floating boot server (docs/adr/0013-the-boot-server-floats.md, piece 4), the parts that are scripts and wiring:
# bootstrap-ips-load (the image of bootstrap.conf into the container store of the state volume, recorded in image-loaded), the record
# bootstrap-ips-resources leaves when a delivery completes, and the program hps-ips-warm in the supervisor configuration, the stand-down, the
# log rules, the allowlist and the cluster key. The loop itself is t/592-float-warm.t and the readiness t/591-float-ready.t. podman and systemctl
# are shims.

load bsl2_helpers

setup() {
  bsl2_setup
  L="$ROOT/bootstrap/scripts/bootstrap-ips-load"
  STATE="$TEST_DIR/state"
  mkdir -p "$STATE" "$TEST_DIR/run"
  export HPS_IPS_DIR="$STATE" HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_STORAGE_CONF="$TEST_DIR/run/storage.conf" HPS_IPS_RUNROOT="$TEST_DIR/run/containers"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl"
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  SHA=$(sha256sum "$TEST_DIR/persist/ips-image.tar" | cut -d' ' -f1)
  printf '%s\n' 'IPS_IMAGE=hps-ips:1' 'IPS_IMAGE_ARCHIVE=/hps-persist/ips-image.tar' "IPS_IMAGE_SHA256=$SHA" > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/podman" << 'EOF'
#!/bin/bash
echo "podman $* | CSC=${CONTAINERS_STORAGE_CONF:-unset}" >> "$TEST_DIR/calls"
case $1 in
  image)
    if [[ $2 == inspect ]]; then echo "1f0e1d2c3b4a5968778695a4b3c2d1e0f1f0e1d2c3b4a5968778695a4b3c2d1e0"; exit 0; fi
    [[ -f "$TEST_DIR/loaded" ]]; exit $? ;;
  load)
    if [[ -n ${FAKE_LOAD_FAIL:-} ]]; then
      echo "fake-podman: first line, the real cause (no chroot)" >&2
      for i in $(seq 2 60); do echo "fake-podman: line $i" >&2; done
      exit 125
    fi
    echo "Loaded image: hps-ips:1"
    touch "$TEST_DIR/loaded" ;;
esac
EOF
  # systemd-run: records its arguments, applies the --setenv pairs, runs the command after `--` (as the unit would), passes its status on
  cat > "$TEST_DIR/bin/systemd-run" << 'EOF'
#!/bin/bash
echo "systemd-run $*" >> "$TEST_DIR/calls"
while (($#)); do
  case $1 in
    --setenv) export "$2"; shift 2 ;;
    --) shift; break ;;
    *) shift ;;
  esac
done
exec "$@"
EOF
  cat > "$TEST_DIR/bin/logger" << 'EOF'
#!/bin/bash
echo "logger $*" >> "$TEST_DIR/calls"
EOF
  chmod +x "$TEST_DIR/bin/systemd-run" "$TEST_DIR/bin/logger"
  export HPS_IPSCMD_SYSTEMD_RUN="$TEST_DIR/bin/systemd-run" HPS_IPSLOAD_TMP="$TEST_DIR/run"
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
echo "systemctl $*" >> "$TEST_DIR/calls"
if [[ $1 == is-active ]]; then [[ -f $TEST_DIR/unitstate ]] && [[ $(cat "$TEST_DIR/unitstate") == active ]]; exit $?; fi
exit 0
EOF
  chmod +x "$TEST_DIR/bin/podman" "$TEST_DIR/bin/systemctl"
  : > "$TEST_DIR/calls"
}

teardown() { bsl2_teardown; }

@test "bootstrap-ips-load is executable, in the allowlist and syntactically sound; the layer carries HPS::Float::Ready" {
  [ -x "$L" ]
  bash -n "$L"
  grep -qx 'bootstrap-ips-load profile=bootstrap' "$ROOT/bootstrap/allowlist"
  grep -qx 'HPS::Float::Ready' "$ROOT/bootstrap/perl-modules"
  [ "$(grep -E '^use HPS::' "$ROOT/lib/perl/HPS/Float/Ready.pm" | wc -l)" -eq 0 ]
}

@test "a dry run says what it would load and writes nothing: no podman load, no record" {
  run bash "$L"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-LOAD image=hps-ips:1 mode=load dry-run"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  ! grep -q '^podman load' "$TEST_DIR/calls"
  ! grep -q '^systemd-run.* podman load' "$TEST_DIR/calls"
  # the read of the store runs as a transient unit too, never in the executor: every podman call is the unit's
  grep -q '^systemd-run .* -- podman image exists hps-ips:1$' "$TEST_DIR/calls"
  [ "$(grep -c '^podman ' "$TEST_DIR/calls")" -eq "$(grep -c '^systemd-run ' "$TEST_DIR/calls")" ]
  [ -f "$TEST_DIR/run/ips-store-used" ]
  [ ! -e "$STATE/image-loaded" ]
}

@test "--apply loads the archive with the storage.conf of the state volume and records the archive's sha256 and the image id" {
  run bash "$L" --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-LOAD image=hps-ips:1 id=1f0e1d2c3b4a"*"mode=load done"* ]]
  grep -q "^podman load -i $TEST_DIR/persist/ips-image.tar | CSC=$TEST_DIR/run/storage.conf" "$TEST_DIR/calls"
  grep -qx "archive_sha256=$SHA" "$STATE/image-loaded"
  grep -qx 'image=hps-ips:1' "$STATE/image-loaded"
  grep -q '^image_id=1f0e1d2c3b4a' "$STATE/image-loaded"
  grep -q '^loaded=20' "$STATE/image-loaded"
}

@test "--apply runs the load as a transient unit with the storage setting, and its output comes back" {
  run bash "$L" --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^systemd-run --wait --collect --quiet --pipe --expand-environment=no --setenv PATH=.* --setenv CONTAINERS_STORAGE_CONF=$TEST_DIR/run/storage.conf -- podman load -i $TEST_DIR/persist/ips-image.tar\$" "$TEST_DIR/calls"
  [ "$(grep -c '^systemd-run .* -- podman load ' "$TEST_DIR/calls")" -eq 1 ]
  [ "$(grep -c '^podman ' "$TEST_DIR/calls")" -eq "$(grep -c '^systemd-run ' "$TEST_DIR/calls")" ]
  [ -f "$TEST_DIR/run/ips-store-used" ]
  [[ "$output" == *"IPS-LOAD image=hps-ips:1 id="* ]]
}

@test "a failed load: the first lines of podman's error reach stderr and the journal, exit 1, nothing recorded" {
  FAKE_LOAD_FAIL=1 run bash "$L" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"fake-podman: first line, the real cause (no chroot)"* ]]
  [[ "$output" == *"fake-podman: line 40"* ]]
  [[ "$output" != *"fake-podman: line 41"* ]]
  [[ "$output" == *"podman load of $TEST_DIR/persist/ips-image.tar failed (exit 125)"* ]]
  grep -q '^logger -t bootstrap-ips-load -p daemon.err -f ' "$TEST_DIR/calls"
  [ ! -e "$STATE/image-loaded" ]
}

@test "an image already in the store is not loaded again, and is recorded" {
  touch "$TEST_DIR/loaded"
  run bash "$L" --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"mode=present done"* ]]
  ! grep -q '^podman load' "$TEST_DIR/calls"
  grep -qx "archive_sha256=$SHA" "$STATE/image-loaded"
}

@test "refusals, each before anything is written: an archive with another sha256, a running unit, the volume not mounted, no image named" {
  printf 'other\n' > "$TEST_DIR/persist/ips-image.tar"
  run bash "$L" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"has sha256"*"bootstrap.conf says $SHA"* ]]
  ! grep -q '^podman load' "$TEST_DIR/calls"
  [ ! -e "$STATE/image-loaded" ]
  printf 'image-archive-bytes\n' > "$TEST_DIR/persist/ips-image.tar"
  echo active > "$TEST_DIR/unitstate"
  run bash "$L" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"hps-ips.service is running"* ]]
  rm "$TEST_DIR/unitstate"
  HPS_IPSCMD_STATE_MOUNTED=0 run bash "$L" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"state volume is not mounted"* ]]
  printf 'HOST_NAME=x\n' > "$TEST_DIR/persist/bootstrap.conf"
  run bash "$L" --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"names no boot server image"* ]]
  [ ! -e "$STATE/image-loaded" ]
}

@test "usage: an unknown option is exit 2" {
  run bash "$L" --now
  [ "$status" -eq 2 ]
}

@test "bootstrap-ips-resources writes the record of a complete delivery, and only then" {
  grep -q "complete.new" "$ROOT/bootstrap/scripts/bootstrap-ips-resources"
  # the record is written in the branch of state=complete, not in the branch of a partial or failed run
  run awk '/^if \[\[ \$STATE_TXT == partial \]\]; then/ {f=1} f {print}' "$ROOT/bootstrap/scripts/bootstrap-ips-resources"
  [[ "$output" == *"manifest_sha256="* ]]
  [[ "${output%%else*}" != *"manifest_sha256="* ]]
}

@test "supervisor runs hps-ips-warm loop as root, logging to syslog" {
  source "$ROOT/lib/functions.d/configure-supervisor.sh"
  hps_log() { :; }
  hps_get_config() { echo; }
  get_path_cluster_services_dir() { echo "$TEST_DIR/services"; }
  _get_hps_environment() { echo "HPS_X=1"; }
  HPS_SYSTEM_BASE="$TEST_DIR/sys"
  : > "$TEST_DIR/supervisord.conf"
  grep -q 'program:hps-ips-warm' "$ROOT/lib/functions.d/configure-supervisor.sh"
  run bash -c "sed -n '/\[program:hps-ips-warm\]/,/^environment=/p' '$ROOT/lib/functions.d/configure-supervisor.sh'"
  [[ "$output" == *'command=${HPS_SYSTEM_BASE}/bin/hps-ips-warm loop'* ]]
  [[ "$output" == *"user=root"* ]]
  [[ "$output" == *"autorestart=true"* ]]
  [[ "$output" == *"stopsignal=TERM"* ]]
  [[ "$output" == *"stdout_logfile=syslog"* ]]
  [[ "$output" == *"stderr_logfile=syslog"* ]]
}

@test "the stand-down stops hps-ips-warm with the loops, and rsyslog keeps its log" {
  grep -q '^PROGRAMS=(hps-state-sync hps-ips-warm hps-jobs ' "$ROOT/bin/hps-ips-standdown"
  grep -q '"hps-state-sync", "hps-ips-warm"\]' "$ROOT/lib/functions.d/create-config-rsyslog.sh"
}

@test "hps-ips-warm is an executable tool; usage is exit 2; the cluster key is catalogued with its default and range" {
  [ -x "$ROOT/bin/hps-ips-warm" ]
  run perl "$ROOT/bin/hps-ips-warm"
  [ "$status" -eq 2 ]
  [[ "$output" == *"hps-ips-warm loop"* ]]
  run perl "$ROOT/bin/hps-ips-warm" purge
  [ "$status" -eq 2 ]
  run perl "$ROOT/bin/hps-ips-warm" once --max-ticks 2
  [ "$status" -eq 2 ]
  grep -q "^| \`ips_warm_sync_seconds\` | operator | .* | \`int:30..86400\` | \`300\` | no |\$" "$ROOT/docs/CLUSTER-CONFIG.md"
  grep -q "^| \`ips_warm_sync_seconds\` | \`int\` | hps-cluster-config; " "$ROOT/docs/REGISTRY-KEYS.md"
  run perl -I"$ROOT/lib/perl" -MHPS::ClusterConfig -e 'my $q = HPS::ClusterConfig::question($ARGV[0]); print $q->{default}, " ", $q->{rule}' ips_warm_sync_seconds
  [ "$output" = "300 int:30..86400" ]
}

@test "the issue warm-not-ready is a kind of ISSUES.md and the loop opens it with the host as its key" {
  grep -q '`warm-not-ready`' "$ROOT/docs/ISSUES.md"
  grep -q "ISSUE_KIND  => 'warm-not-ready'" "$ROOT/lib/perl/HPS/Float/Warm.pm"
}
