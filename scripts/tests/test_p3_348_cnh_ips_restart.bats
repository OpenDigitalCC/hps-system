#!/usr/bin/env bats
#
# Carrying new code to an inner boot server: the run arguments cnh-ips-run records
# (ips-run.args), cnh-ips-show (read-only report) and cnh-ips-restart (stop and start
# with the record, then ask the new container which tree it sees). The record is
# data: nothing in it is ever executed.

bats_require_minimum_version 1.5.0
load p2_30_helpers
load p3_171_helpers

IMG=localhost/hps-container:latest
H1=1111111111111111111111111111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222222222222222222222222222

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-348.XXXXXX")"
  export TEST_DIR
  p3_171_setup
  I="$HPS_CNH_ROOT/var/lib/hps-ips"
  p3_171_mount "$I" "$HPS_CNH_ROOT/var/lib/containers/hps-ips"
  mkdir -p "$I/srv" "$I/hps-system/scripts" "$I/bootstrap"
  : > "$I/hps-system/scripts/run-hps.sh"
  echo "$H1" > "$I/hps-system/.hps-cnh-tarball-sha256"
  echo "$H2" > "$I/bootstrap/applied"
  echo "$IMG" > "$STATE/images"
  echo "$H1" > "$STATE/ctree"
  p3_171_nic ens3 aa:bb:cc:dd:ee:ff
  p3_171_nic ens4 52:54:00:11:00:01
  p3_171_nic ens3.110 aa:bb:cc:dd:ee:ff vlan
}

teardown() {
  rm -rf "$TEST_DIR"
}

# record <image> <iface> <address>: a record as cnh-ips-run writes it.
record() {
  printf '# test\nIMAGE=%s\nIFACE=%s\nADDRESS=%s\n' "$1" "$2" "$3" > "$I/ips-run.args"
}

# --- cnh-ips-run records ------------------------------------------------------

@test "cnh-ips-run records image, interface and address in ips-run.args, as plain data lines" {
  run bash "$S/cnh-ips-run" "$IMG" ens4 10.11.0.1/24
  [ "$status" -eq 0 ]
  [ "$(grep -v '^#' "$I/ips-run.args")" = "$(printf 'IMAGE=%s\nIFACE=ens4\nADDRESS=10.11.0.1/24' "$IMG")" ]
  [ ! -e "$I/ips-run.args.tmp" ]
}

@test "the recorded address is the one resolved from the interface when none was given" {
  echo '[{"ifname":"ens4","addr_info":[{"family":"inet","local":"10.11.0.1","prefixlen":24}]}]' > "$STATE/ipaddr.ens4"
  run bash "$S/cnh-ips-run" "$IMG" ens4
  [ "$status" -eq 0 ]
  grep -qx 'ADDRESS=10.11.0.1/24' "$I/ips-run.args"
}

@test "a refused cnh-ips-run leaves an earlier record as it was; cnh-ips-stop leaves it alone" {
  record "$IMG" ens4 10.11.0.1/24
  run bash "$S/cnh-ips-run" "$IMG" ens3 10.12.0.1/24
  [ "$status" -eq 3 ]
  grep -qx 'IFACE=ens4' "$I/ips-run.args"
  run bash "$S/cnh-ips-run" "$IMG" ens4 10.12.0.1/24
  [ "$status" -eq 0 ]
  grep -qx 'ADDRESS=10.12.0.1/24' "$I/ips-run.args"
  run bash "$S/cnh-ips-stop"
  [ "$status" -eq 0 ]
  grep -qx 'ADDRESS=10.12.0.1/24' "$I/ips-run.args"
  [ ! -e "$I/ips.env" ]
}

# --- cnh-ips-show -----------------------------------------------------------------

@test "show: absent, recorded and invalid records; the tree and the applied manifest" {
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS-STATE run=absent image=- iface=- address=- tree=$H1 applied=$H2 ctrl_exec=-" ]
  record "$IMG" ens4 10.11.0.1/24
  run bash "$S/cnh-ips-show"
  [ "${lines[-1]}" = "IPS-STATE run=recorded image=$IMG iface=ens4 address=10.11.0.1/24 tree=$H1 applied=$H2 ctrl_exec=-" ]
  printf 'IMAGE=%s\nIFACE=ens4\nADDRESS=nonsense\n' "$IMG" > "$I/ips-run.args"
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS-STATE run=invalid image=- iface=- address=- tree=$H1 applied=$H2 ctrl_exec=-" ]
}

@test "show: ctrl_exec is the version the running container reports, read as data" {
  printf 'ctrl-exec-dispatcher 0.14.10\n' > "$STATE/cever"
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS-STATE run=absent image=- iface=- address=- tree=$H1 applied=$H2 ctrl_exec=0.14.10" ]
  # the question goes through the same podman exec path as the tree hash
  grep -q 'podman exec hps-ips ctrl-exec-dispatcher --version' "$SHIM_LOG"
  # read-only: nothing is stopped, started, written or moved
  run ! grep -E '^(systemctl|mv) ' "$SHIM_LOG"
}

@test "show: a reply that is not exactly 'ctrl-exec-dispatcher X.Y.Z' is -, and none of its text is passed on" {
  local bad
  for bad in '0.14.10' 'ctrl-exec-dispatcher 0.14.10 extra' 'ctrl-exec-dispatcher 0.14.10;touch /tmp/pwned' 'ctrl-exec-dispatcher $(touch /tmp/pwned)' 'ctrl-exec-dispatcher 0.14' 'ctrl-exec-dispatcher 0.14.10-rc1' ''; do
    printf '%s\n' "$bad" > "$STATE/cever"
    run bash "$S/cnh-ips-show"
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "IPS-STATE run=absent image=- iface=- address=- tree=$H1 applied=$H2 ctrl_exec=-" ]
    [[ "${lines[-1]}" != *pwned* ]]
  done
  [ ! -e /tmp/pwned ]
  # a container that does not answer at all
  rm -f "$STATE/cever"
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS-STATE run=absent image=- iface=- address=- tree=$H1 applied=$H2 ctrl_exec=-" ]
}

@test "show: no tree marker and no applied manifest read as -; nothing is written; refused (3) when the disk is not mounted" {
  rm -f "$I/hps-system/.hps-cnh-tarball-sha256" "$I/bootstrap/applied"
  run bash "$S/cnh-ips-show"
  [ "${lines[-1]}" = "IPS-STATE run=absent image=- iface=- address=- tree=- applied=- ctrl_exec=-" ]
  # nothing is stopped, started, written or moved: the one container question is a read
  run ! grep -E '^(systemctl|mv) ' "$SHIM_LOG"
  run ! grep -E '^podman (stop|start|run|rm|load)' "$SHIM_LOG"
  rm -f "$STATE/mounts"
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 3 ]
  run bash "$S/cnh-ips-show" extra
  [ "$status" -eq 2 ]
}

@test "show reads a hostile record as data and reports it invalid" {
  printf 'IMAGE=$(touch %s/pwned)\nIFACE=ens4\nADDRESS=10.11.0.1/24\n' "$TEST_DIR" > "$I/ips-run.args"
  run bash "$S/cnh-ips-show"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "IPS-STATE run=invalid "* ]]
  [ ! -e "$TEST_DIR/pwned" ]
}

# --- cnh-ips-restart --------------------------------------------------------------

@test "restart: stop, write ips.env from the record, start, wait, ask the container; one result line" {
  record "$IMG" ens4 10.11.0.1/24
  : > "$I/ips.env.stopped"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS restarted image=$IMG iface=ens4 address=10.11.0.1/24 tree=$H1" ]
  [ "$(grep -v '^#' "$I/ips.env")" = "$(printf 'IMAGE=%s\nIFACE=ens4\nADDRESS=10.11.0.1/24' "$IMG")" ]
  [ ! -e "$I/ips.env.stopped" ]
  # every command is logged on stderr as "+ <command>"
  [[ "$output" == *"+ systemctl stop hps-ips.service"* ]]
  [[ "$output" == *"+ systemctl start hps-ips.service"* ]]
  [[ "$output" == *"+ systemd-run --quiet --wait --pipe --collect -- podman exec hps-ips cat /srv/hps-system/.hps-cnh-tarball-sha256"* ]]
  # order: stop, then start, then the question to the new container
  local a b c
  a=$(grep -n '^systemctl stop hps-ips.service' "$SHIM_LOG" | head -1 | cut -d: -f1)
  b=$(grep -n '^systemctl start hps-ips.service' "$SHIM_LOG" | head -1 | cut -d: -f1)
  c=$(grep -n 'podman exec hps-ips' "$SHIM_LOG" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]
  [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ]
  # the container is started by the unit, never by this script
  run ! grep -q '^podman run' "$SHIM_LOG"
}

@test "restart: no record is refused (3) and nothing is touched" {
  echo "old" > "$I/ips.env"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no run arguments recorded"* ]]
  [[ "$output" == *"cnh-ips-run"* ]]
  [ "$(cat "$I/ips.env")" = old ]
  run ! grep -E '^systemctl (stop|start|restart) ' "$SHIM_LOG"
}

@test "restart: a record is read as data; hostile values are refused (3) and nothing runs" {
  local bad
  for bad in 'IMAGE=$(touch PWN)' 'IMAGE=`touch PWN`' 'IMAGE=a;touch PWN' 'IMAGE=Bad Image' 'IMAGE=../x' 'IMAGE=-x' \
    'IFACE=ens4;touch PWN' 'IFACE=$(touch PWN)' 'IFACE=../ens4' 'IFACE=ens9' 'IFACE=ens3' \
    'ADDRESS=10.11.0.1/24;touch PWN' 'ADDRESS=$(touch PWN)' 'ADDRESS=10.11.0.256/24' 'ADDRESS=10.11.0.1' 'ADDRESS=10.99.1.1/24' \
    'touch PWN' 'export X=1' 'IMAGE=' 'JUNK=1'; do
    record "$IMG" ens4 10.11.0.1/24
    case "$bad" in
      IMAGE=*) sed -i '/^IMAGE=/d' "$I/ips-run.args" ;;
      IFACE=*) sed -i '/^IFACE=/d' "$I/ips-run.args" ;;
      ADDRESS=*) sed -i '/^ADDRESS=/d' "$I/ips-run.args" ;;
    esac
    printf '%s\n' "${bad//PWN/$TEST_DIR/pwned}" >> "$I/ips-run.args"
    : > "$SHIM_LOG"
    run bash "$S/cnh-ips-restart"
    [ "$status" -eq 3 ] || { echo "not refused: $bad ($status)"; echo "$output"; return 1; }
    [ ! -e "$TEST_DIR/pwned" ]
    [ ! -e "$I/ips.env" ]
    run ! grep -E '^systemctl (stop|start|restart) ' "$SHIM_LOG"
  done
}

@test "restart: a repeated or missing key in the record is refused (3)" {
  record "$IMG" ens4 10.11.0.1/24
  echo 'IFACE=ens4' >> "$I/ips-run.args"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"twice"* ]]
  printf 'IMAGE=%s\nIFACE=ens4\n' "$IMG" > "$I/ips-run.args"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not hold IMAGE, IFACE and ADDRESS"* ]]
}

@test "restart: the checks cnh-ips-run applies still hold (image not loaded, no state, no disk, a VLAN on the boot NIC is allowed)" {
  record localhost/other:1 ens4 10.11.0.1/24
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"cnh-image-load"* ]]
  record "$IMG" ens3.110 10.11.0.1/24
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 0 ]
  rm -rf "$I/hps-system"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"cnh-ips-bootstrap"* ]]
  rm -f "$STATE/mounts"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 3 ]
  [[ "$output" == *"cnh-disk-prepare"* ]]
}

@test "restart: a container that shows another tree than the disk fails (1)" {
  record "$IMG" ens4 10.11.0.1/24
  echo "$H2" > "$STATE/ctree"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the container sees hps-system tree $H2, the disk holds $H1"* ]]
  [[ "$output" != *"IPS restarted"* ]]
}

@test "restart: a container that never answers the question fails (1); a unit that never becomes active fails (1)" {
  record "$IMG" ens4 10.11.0.1/24
  rm -f "$STATE/ctree"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not report its hps-system tree"* ]]
  echo "$H1" > "$STATE/ctree"
  FAKE_ACTIVE_RC=3 run bash "$S/cnh-ips-restart"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not become active"* ]]
}

@test "restart: a tree with no marker is not compared and the line says tree=-" {
  record "$IMG" ens4 10.11.0.1/24
  rm -f "$I/hps-system/.hps-cnh-tarball-sha256"
  run bash "$S/cnh-ips-restart"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "IPS restarted image=$IMG iface=ens4 address=10.11.0.1/24 tree=-" ]
}

@test "restart: usage (2) with arguments" {
  run bash "$S/cnh-ips-restart" x
  [ "$status" -eq 2 ]
}

@test "the two new scripts: executable, env shebang, set -euo pipefail, no sourcing, no direct podman, no curl, no addresses" {
  local s
  for s in cnh-ips-restart cnh-ips-show; do
    [ -x "$S/$s" ]
    [ "$(head -1 "$S/$s")" = "#!/usr/bin/env bash" ]
    grep -q '^set -euo pipefail' "$S/$s"
    shellcheck -s bash -S warning "$S/$s"
    run ! bash -c "grep -v '^[[:space:]]*#' '$S/$s' | grep -E '^[[:space:]]*(source|\\.)[[:space:]]|(^|[ (])curl |eval '"
    run ! bash -c "grep -v '^[[:space:]]*#' '$S/$s' | grep -E '(^[[:space:]]*|run |exec |[(])podman ' | grep -v 'systemd-run'"
  done
}
