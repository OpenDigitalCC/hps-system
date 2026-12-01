#!/usr/bin/env bats
#
# Step 12 batch 3b part C: bootstrap/scripts/agent-setup on a Debian host (fake apt-get, curl,
# ctrl-exec-agent, install.sh, systemctl, dpkg-deb and dpkg-query on PATH; HPS_SYSROOT for the files),
# and bin/hps-bootstrap-kit, which carries it with hps-state to a host that has no hps-system tree.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-404.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export HPS_SYSROOT="$TEST_DIR/root"
  export HPS_AGENT_SETUP_NO_ROOT_CHECK=1
  export HPS_PAIR_POLL=1 HPS_PAIR_BACKOFF="1" HPS_PAIR_TIMEOUT=10 HPS_PAIR_GRACE=3 HPS_PAIR_WINDOW=6
  mkdir -p "$HPS_SYSROOT" "$TEST_DIR/fakebin" "$TEST_DIR/www" "$TEST_DIR/inst"
  export CALLS="$TEST_DIR/calls.log"
  : > "$CALLS"
  export WWW="$TEST_DIR/www"
  export API_SEQ="$TEST_DIR/api.seq"
  printf '200 {"paired":true}\n' > "$API_SEQ"

  # --- fakes
  cat > "$TEST_DIR/fakebin/curl" <<'F'
#!/usr/bin/env bash
out="" fmt="" url="" post=0 hdrs=""
while (($#)); do
  case "$1" in
    --output | -o) out=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    -X) post=1; shift 2 ;;
    -H) hdrs+=" [$2]"; shift 2 ;;
    -d) data=$2; shift 2 ;;
    --max-time | --proto | --max-redirs) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
if ((post)); then
  echo "POST $url$hdrs $data" >> "$CALLS"
  line=$(head -n 1 "$API_SEQ")
  [[ $(wc -l < "$API_SEQ") -le 1 ]] || sed -i 1d "$API_SEQ"
  code=${line%% *}
  printf '%s' "${line#* }" > "$out"
  [[ $code != 200 ]] || touch "$TEST_DIR/approved"
  printf '%s' "$code"
  exit 0
fi
echo "GET $url" >> "$CALLS"
path=${url#http://*/}
[[ -f "$WWW/$path" ]] || { echo "curl: (22) 404 $url" >&2; exit 22; }
cp "$WWW/$path" "$out"
F
  cat > "$TEST_DIR/fakebin/apt-get" <<'F'
#!/usr/bin/env bash
echo "apt-get $*" >> "$CALLS"
if [[ " $* " == *" --print-uris "* ]]; then
  [[ -z "${FAKE_URIS:-}" ]] || printf '%s\n' "$FAKE_URIS"
  exit 0
fi
[[ -z "${FAKE_APT_FAIL:-}" ]] || { echo "E: boom" >&2; exit 100; }
for a in "$@"; do
  [[ $a == /* ]] || continue
  pkg=$(sed -n 's/^Package: //p' "$a"); ver=$(sed -n 's/^Version: //p' "$a")
  mkdir -p "$TEST_DIR/installed"; printf '%s' "$ver" > "$TEST_DIR/installed/$pkg"
done
F
  cat > "$TEST_DIR/fakebin/dpkg-deb" <<'F'
#!/usr/bin/env bash
[[ $1 == --field ]] || exit 2
sed -n "s/^$3: //p" "$2"
F
  cat > "$TEST_DIR/fakebin/dpkg-query" <<'F'
#!/usr/bin/env bash
pkg=${@: -1}
[[ -f "$TEST_DIR/installed/$pkg" ]] || exit 1
printf 'ii \t%s\n' "$(cat "$TEST_DIR/installed/$pkg")"
F
  cat > "$TEST_DIR/fakebin/systemctl" <<'F'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
F
  cat > "$TEST_DIR/agent.src" <<'F'
#!/usr/bin/env bash
case "$1" in
  --version) echo "ctrl-exec-agent 0.14.10" ;;
  request-pairing)
    if [[ "$2" == --help ]]; then
      echo "Usage: ctrl-exec-agent request-pairing [--background] [--timeout N] [--dispatcher H] [--name NAME]"
      [[ -z "${FAKE_AGENT_NO_NAME:-}" ]] || echo "(old)" >/dev/null
      exit 0
    fi
    echo "ctrl-exec-agent $*" >> "$CALLS"
    echo abc123def
    for _ in $(seq 1 30); do
      if [[ -f "$TEST_DIR/approved" ]]; then
        mkdir -p "$HPS_SYSROOT/etc/ctrl-exec-agent"
        echo "CERT-SECRET-MARKER" > "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.crt"
        exit 0
      fi
      sleep 1
    done
    exit 1 ;;
esac
F
  chmod +x "$TEST_DIR"/fakebin/* "$TEST_DIR/agent.src"
  # a PATH of its own: the fakes, then the plain tools, so the real ctrl-exec-agent, apt and curl of this
  # machine can never be reached
  ORIG_PATH="$PATH"
  mkdir -p "$TEST_DIR/tools"
  local tool
  for tool in bash env sed grep cat cp mv rm mkdir chmod install cmp sha256sum stat tar gzip jq perl date sleep seq find wc \
    dirname mktemp id head tail tr cut sort touch ls shellcheck kill tee basename readlink awk true false; do
    ln -sf "$(command -v "$tool")" "$TEST_DIR/tools/$tool"
  done
  export PATH="$TEST_DIR/fakebin:$TEST_DIR/inst:$TEST_DIR/tools"

  export HPS_TEST_AGENT_SRC="$TEST_DIR/agent.src"

  # --- the ctrl-exec tarball: its install.sh puts the agent on PATH and writes the config as the real one does
  mkdir -p "$TEST_DIR/ce/ctrl-exec-0.14.10"
  cat > "$TEST_DIR/ce/ctrl-exec-0.14.10/install.sh" <<'F'
#!/bin/bash
echo "install.sh $*" >> "$CALLS"
cp "$HPS_TEST_AGENT_SRC" "$TEST_DIR/inst/ctrl-exec-agent"
mkdir -p "$HPS_SYSROOT/etc/ctrl-exec-agent"
printf 'port = 7443\nexecutor_socket = /run/ctrl-exec-agent/exec.sock\n\n[profile default]\nrun_as = nobody\nno_new_privileges = yes\n' > "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.conf"
chmod 640 "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.conf"
F
  chmod +x "$TEST_DIR/ce/ctrl-exec-0.14.10/install.sh"
  echo 0.14.10 > "$TEST_DIR/ce/ctrl-exec-0.14.10/VERSION"
  mkdir -p "$WWW/packages/ctrl-exec"
  tar -czf "$WWW/packages/ctrl-exec/ctrl-exec-latest.tar.gz" -C "$TEST_DIR/ce" ctrl-exec-0.14.10

  # --- the package set, indexed by the tool that publishes it
  RES="$TEST_DIR/res"
  mkdir -p "$RES/packages/bsl-base/1"
  local p v
  for p in "tang 11-2" "avahi-daemon 0.8-16" "cryptsetup 2:2.7.5-2"; do
    set -- $p
    v=$2
    printf 'Package: %s\nVersion: %s\n' "$1" "$v" > "$RES/packages/bsl-base/1/$1_${v//:/%3a}_amd64.deb"
  done
  perl "$ROOT/bin/hps-cnh-publish" --index packages/bsl-base/1 --resources "$RES" > "$TEST_DIR/index.out"
  cp -r "$RES/packages/bsl-base" "$WWW/packages/"

  # --- the kit, made from a small tree and unpacked as a host would
  TREE="$TEST_DIR/tree"
  mkdir -p "$TREE/bootstrap/scripts" "$TREE/bin" "$TREE/lib/perl/HPS/State"
  cp "$ROOT/bootstrap/scripts/agent-setup" "$TREE/bootstrap/scripts/agent-setup"
  printf '#!/bin/bash\necho state-key\n' > "$TREE/bootstrap/scripts/state-key"
  printf '#!/bin/bash\necho key-server-setup\n' > "$TREE/bootstrap/scripts/key-server-setup"
  printf '# the allowlist\nstate-key profile=bootstrap\nkey-server-setup profile=bootstrap\nscript-from-another-branch profile=bootstrap\n' > "$TREE/bootstrap/allowlist"
  cp "$ROOT/bin/hps-state" "$TREE/bin/hps-state"
  cp "$ROOT/lib/perl/HPS/State/Receive.pm" "$TREE/lib/perl/HPS/State/Receive.pm"
  chmod +x "$TREE/bootstrap/scripts/"* "$TREE/bin/hps-state"
  bash "$ROOT/bin/hps-bootstrap-kit" --tree "$TREE" --resources "$RES" > "$TEST_DIR/kit.out"
  mkdir -p "$TEST_DIR/host"
  tar -xzf "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" -C "$TEST_DIR/host"
  AS="$TEST_DIR/host/hps-bootstrap-kit/bootstrap/scripts/agent-setup"
  URL=http://10.0.0.1/packages/bsl-base/1
  ARGS=(--ips 10.0.0.1 --mac 52:54:00:aa:bb:cc --name bsl-001.lab.hps)
}

teardown() {
  PATH="$ORIG_PATH"
  rm -rf "$TEST_DIR"
}

@test "the kit: tarball and sha256 file, reproducible, the host unpacks bootstrap, hps-state and its receiver" {
  local sum
  sum=$(cut -d' ' -f1 "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz.sha256")
  [ "$(sha256sum "$RES/packages/bootstrap-kit/hps-bootstrap-kit.tar.gz" | cut -d' ' -f1)" = "$sum" ]
  [[ "$(cat "$TEST_DIR/kit.out")" == "KIT $sum packages/bootstrap-kit/hps-bootstrap-kit.tar.gz files="* ]]
  bash "$ROOT/bin/hps-bootstrap-kit" --tree "$TREE" --resources "$RES" | grep -q "^KIT $sum "
  local d="$TEST_DIR/host/hps-bootstrap-kit"
  [ -x "$d/bootstrap/scripts/agent-setup" ]
  [ -f "$d/bootstrap/allowlist" ]
  [ -x "$d/bin/hps-state" ]
  [ -f "$d/lib/perl/HPS/State/Receive.pm" ]
}

@test "the kit tool refuses a tree that lacks a part (exit 4) and a usage error (2)" {
  run bash "$ROOT/bin/hps-bootstrap-kit" --tree "$TEST_DIR/host" --resources "$RES"
  [ "$status" -eq 4 ]
  run bash "$ROOT/bin/hps-bootstrap-kit" --bogus
  [ "$status" -eq 2 ]
}

@test "a full run: verified set, offline apt, agent, config, pairing; exit 0, no secret printed" {
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ]
  [[ "$output" != *CERT-SECRET-MARKER* ]]
  # the set: apt first plans (print-uris), then installs the local files; never --no-download
  local plan inst
  plan=$(grep -n "^apt-get .*--print-uris" "$CALLS" | head -n 1 | cut -d: -f1)
  inst=$(grep -n "^apt-get install -y --no-install-recommends /" "$CALLS" | head -n 1 | cut -d: -f1)
  [ -n "$plan" ] && [ -n "$inst" ] && [ "$plan" -lt "$inst" ]
  ! grep -q -- "--no-download" "$CALLS"
  grep "^apt-get install -y --no-install-recommends /" "$CALLS" | grep -q "$HPS_SYSROOT/var/tmp/hps-debs/tang_11-2_amd64.deb"
  # a clean name for the epoch
  [ -f "$HPS_SYSROOT/var/tmp/hps-debs/cryptsetup_2_2.7.5-2_amd64.deb" ]
  [ "$(stat -c %a "$HPS_SYSROOT/var/tmp/hps-debs")" = 755 ]
  [ "$(stat -c %a "$HPS_SYSROOT/var/tmp/hps-debs/tang_11-2_amd64.deb")" = 644 ]
  grep -q "^systemctl stop tangd.socket" "$CALLS"
  grep -q "^systemctl disable tangd.socket" "$CALLS"
  grep -q "^systemctl stop avahi-daemon.socket" "$CALLS"
  grep -q "^systemctl disable avahi-daemon.service" "$CALLS"
  # the agent
  grep -q "^GET http://10.0.0.1/packages/ctrl-exec/ctrl-exec-latest.tar.gz$" "$CALLS"
  grep -q "^install.sh --agent" "$CALLS"
  # the allowlist: scripts beside agent-setup are installed and listed, the unknown one is left out
  local sc="$HPS_SYSROOT/etc/ctrl-exec-agent/scripts.conf"
  grep -qx "state-key = /usr/local/sbin/state-key profile=bootstrap" "$sc"
  grep -qx "key-server-setup = /usr/local/sbin/key-server-setup profile=bootstrap" "$sc"
  ! grep -q "script-from-another-branch" "$sc"
  [[ "$output" == *"script-from-another-branch but there is no script-from-another-branch beside agent-setup"* ]]
  [ -x "$HPS_SYSROOT/usr/local/sbin/state-key" ]
  [ -x "$HPS_SYSROOT/usr/local/sbin/hps-state" ]
  [ -f "$HPS_SYSROOT/usr/local/lib/perl/HPS/State/Receive.pm" ]
  local conf="$HPS_SYSROOT/etc/ctrl-exec-agent/agent.conf"
  grep -q "^script_path = /usr/local/sbin:.*:/usr/sbin:" "$conf"
  grep -q "^\[profile bootstrap\]" "$conf"
  [ "$(grep -c '^\[profile bootstrap\]' "$conf")" -eq 1 ]
  [ "$(grep -n '^script_path' "$conf" | cut -d: -f1)" -lt "$(grep -n '^\[profile' "$conf" | head -n 1 | cut -d: -f1)" ]
  # pairing, as hps-pair does it
  grep -q "^ctrl-exec-agent request-pairing --background --timeout 10 --dispatcher 10.0.0.1 --name bsl-001.lab.hps" "$CALLS"
  grep -q '^POST http://10.0.0.1/api/api.sh \[Content-Type: application/json\] \[X-HPS-MAC: 52:54:00:aa:bb:cc\] {"action":"ctrl_exec_pair_request","mac":"52:54:00:aa:bb:cc","reqid":"abc123def"}' "$CALLS"
  [ -s "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.crt" ]
  ! grep -q "reboot" "$CALLS"
  # the kernel hostname is not touched
  ! grep -q "hostname" "$CALLS"
}

@test "a second run changes nothing and says so" {
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing changed"* ]]
  ! grep -q "^apt-get" "$CALLS"
  ! grep -q "^POST" "$CALLS"
  ! grep -q "^install.sh" "$CALLS"
  ! grep -q "^systemctl" "$CALLS"
}

@test "a package installed at the same version is skipped; the rest are installed" {
  mkdir -p "$TEST_DIR/installed"
  printf '11-2' > "$TEST_DIR/installed/tang"
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ]
  ! grep "^apt-get install -y --no-install-recommends /" "$CALLS" | grep -q "tang_11-2"
  grep "^apt-get install -y --no-install-recommends /" "$CALLS" | grep -q "avahi-daemon_0.8-16"
}

@test "a file that does not verify is refused (3) and nothing is installed" {
  printf 'tampered' > "$WWW/packages/bsl-base/1/tang_11-2_amd64.deb"
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 3 ]
  [[ "$output" == *"tang_11-2_amd64.deb does not verify"* ]]
  ! grep -q "^apt-get" "$CALLS"
  ! grep -q "^install.sh" "$CALLS"
  [ ! -e "$HPS_SYSROOT/var/tmp/hps-debs/tang_11-2_amd64.deb" ]
}

@test "apt that would fetch from a mirror is refused (3) before it installs" {
  export FAKE_URIS="'http://deb.debian.org/debian/pool/main/libc/libc6_2.41_amd64.deb' libc6_2.41_amd64.deb 1 SHA256:00"
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 3 ]
  [[ "$output" == *"apt would fetch from a mirror"* ]]
  ! grep -q "^apt-get install -y --no-install-recommends /" "$CALLS"
  ! grep -q "^install.sh" "$CALLS"
}

@test "an apt failure fails the run (1)" {
  export FAKE_APT_FAIL=1
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 1 ]
}

@test "no pairing window: refused (3) with the command to run; the machine is not rebooted" {
  printf '403 {"reason":"no_window","details":"no pairing window is open for this host"}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no pairing window is open for bsl-001.lab.hps"* ]]
  [[ "$output" == *"hps-onboard pair-open bsl-001.lab.hps"* ]]
  ! grep -q "reboot" "$CALLS"
  [ ! -s "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.crt" ]
}

@test "any other refusal stops with the boot server's reason" {
  printf '403 {"reason":"refused","details":"request source address does not match the allocation"}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"refused the pairing (refused)"* ]]
  [[ "$output" == *"source address"* ]]
}

@test "the outside-window answer is not a reboot request here" {
  printf '410 {"reason":"outside_window"}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 3 ]
  [[ "$output" == *"this machine is not rebooted"* ]]
  ! grep -q "reboot" "$CALLS"
}

@test "not yet (503) is waited out and asked again, then approved" {
  printf '503 {"reason":"pending","window_left":200}\n503 {"reason":"pending"}\n200 {"paired":true}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^POST' "$CALLS")" -eq 3 ]
  [ -s "$HPS_SYSROOT/etc/ctrl-exec-agent/agent.crt" ]
}

@test "unknown_request asks for pairing again" {
  printf '503 {"reason":"unknown_request"}\n200 {"paired":true}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^ctrl-exec-agent request-pairing' "$CALLS")" -eq 2 ]
}

@test "a boot server that never decides: fails (1) past the window and its grace" {
  printf '503 {"reason":"pending"}\n' > "$API_SEQ"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no decision from the boot server"* ]]
}

@test "usage errors: exit 2" {
  run bash "$AS"
  [ "$status" -eq 2 ]
  run bash "$AS" --ips 10.0.0.1 --mac nonsense --name x.lab.hps
  [ "$status" -eq 2 ]
  run bash "$AS" --ips 10.0.0.1 --mac 52:54:00:aa:bb:cc --name "bad name"
  [ "$status" -eq 2 ]
  run bash "$AS" "${ARGS[@]}" --packages-url "ftp://10.0.0.1/x"
  [ "$status" -eq 2 ]
  run bash "$AS" "${ARGS[@]}" --bogus
  [ "$status" -eq 2 ]
  run bash "$AS" --status --ips 10.0.0.1
  [ "$status" -eq 2 ]
}

@test "a package set on another address is refused (3)" {
  run bash "$AS" "${ARGS[@]}" --packages-url http://10.0.0.99/packages/bsl-base/1
  [ "$status" -eq 3 ]
  ! grep -q "^GET" "$CALLS"
}

@test "--status reports what is installed and whether it is paired, and changes nothing" {
  run bash "$AS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"ctrl-exec agent: not installed"* ]]
  [[ "$output" == *"paired: no"* ]]
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run bash "$AS" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *"ctrl-exec agent: ctrl-exec-agent 0.14.10"* ]]
  [[ "$output" == *"agent name: bsl-001.lab.hps (as recorded by agent-setup)"* ]]
  [[ "$output" == *"paired: yes"* ]]
  [[ "$output" == *"package set: $URL"* ]]
  [[ "$output" == *"allowlisted scripts: 2"* ]]
  [[ "$output" == *"installed: /usr/local/sbin/state-key"* ]]
  [[ "$output" != *CERT-SECRET-MARKER* ]]
  [ ! -s "$CALLS" ]
}

@test "an old agent with no --name is said so, not silently accepted" {
  sed -i 's|echo "Usage: ctrl-exec-agent request-pairing .*|echo "Usage: ctrl-exec-agent request-pairing [--background] [--timeout N] [--dispatcher H]"|' "$TEST_DIR/agent.src"
  run bash "$AS" "${ARGS[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"has no request-pairing --name"* ]]
  ! grep "^ctrl-exec-agent request-pairing" "$CALLS" | grep -q -- "--name"
}

@test "the script is clean under shellcheck and has no network tool but curl" {
  run shellcheck "$ROOT/bootstrap/scripts/agent-setup" "$ROOT/bin/hps-bootstrap-kit"
  [ "$status" -eq 0 ]
  ! grep -nE '\b(wget|ssh|scp|rsync)\b' "$ROOT/bootstrap/scripts/agent-setup"
}

# --- a pristine Debian cloud image: perl-base only (no JSON::PP) and no jq; the set brings both
plain_image() {
  rm -f "$TEST_DIR/tools/jq"
  rm -f "$TEST_DIR/tools/perl"
  real_perl="$(command -v perl 2> /dev/null || true)"
  cat > "$TEST_DIR/tools/perl" <<EOT
#!/bin/bash
# perl-base: no JSON::PP, no Digest::SHA, no MIME::Base64 until the set is installed (apt-get touches the marker)
if [[ ! -e "$TEST_DIR/perl-full" && "\$*" == *-MJSON::PP* ]]; then echo "Can't locate JSON/PP.pm in @INC" >&2; exit 2; fi
exec /usr/bin/perl "\$@"
EOT
  chmod +x "$TEST_DIR/tools/perl"
  # the install of the set makes the full perl appear
  sed -i 's|^for a in "\$@"; do$|touch "$TEST_DIR/perl-full"\nfor a in "$@"; do|' "$TEST_DIR/fakebin/apt-get"
}

@test "a perl-base image with no jq: the manifest is read, the set installed, and the run completes" {
  plain_image
  [ ! -x "$TEST_DIR/tools/jq" ]
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep "^apt-get install -y --no-install-recommends /" "$CALLS" | grep -q "tang_11-2_amd64.deb"
  grep "^apt-get install -y --no-install-recommends /" "$CALLS" | grep -q "cryptsetup_2_2.7.5-2_amd64.deb"
}

@test "the plain reader gives the rows the JSON::PP path gives, for the manifest the index wrote" {
  local f="$RES/packages/bsl-base/1/manifest.json" fn want got
  fn=$(sed -n '/^manifest_rows_plain() {/,/^}/p' "$ROOT/bootstrap/scripts/agent-setup")
  want=$(/usr/bin/perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or die; my $m = JSON::PP::decode_json(<$f>); print "$_ $m->{files}{$_}{sha256} $m->{files}{$_}{size}\n" for sort keys %{ $m->{files} };' "$f")
  [ "$(printf '%s\n' "$want" | wc -l)" -eq 3 ]
  [[ "$want" == *"cryptsetup_2_2.7.5-2_amd64.deb "* ]]
  got=$(bash -c "$fn"$'\nmanifest_rows_plain "$1"' x "$f")
  [ "$got" = "$want" ]
  # any key order and any whitespace
  /usr/bin/perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or die; my $m = JSON::PP::decode_json(<$f>); print JSON::PP->new->encode({ files => { map { $_ => { size => $m->{files}{$_}{size}, sha256 => $m->{files}{$_}{sha256} } } reverse sort keys %{ $m->{files} } }, schema => $m->{schema} });' "$f" > "$TEST_DIR/min.json"
  got=$(bash -c "$fn"$'\nmanifest_rows_plain "$1"' x "$TEST_DIR/min.json")
  [ "$got" = "$want" ]
  sed 's/:/ :\n\t/g' "$TEST_DIR/min.json" > "$TEST_DIR/odd.json"
  got=$(bash -c "$fn"$'\nmanifest_rows_plain "$1"' x "$TEST_DIR/odd.json")
  [ "$got" = "$want" ]
}

@test "the plain reader refuses what it cannot be sure of" {
  local f="$RES/packages/bsl-base/1/manifest.json" fn
  fn=$(sed -n '/^manifest_rows_plain() {/,/^}/p' "$ROOT/bootstrap/scripts/agent-setup")
  rows() { bash -c "$fn"$'\nmanifest_rows_plain "$1"' x "$1"; }
  # an entry the parser would miss: a sha256 key outside the files it reads
  sed 's/^{/{\n"extra" : {"sha256" : "00"},/' "$f" > "$TEST_DIR/a.json"
  run rows "$TEST_DIR/a.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sha256 keys but"* ]]
  sed 's/tang_11-2_amd64\.deb/..\/tang.deb/' "$f" > "$TEST_DIR/b.json"
  run rows "$TEST_DIR/b.json"
  [ "$status" -ne 0 ]
  sed -E '0,/"sha256" *: *"[0-9a-f]{64}"/s//"sha256" : "xyz"/' "$f" > "$TEST_DIR/c.json"
  run rows "$TEST_DIR/c.json"
  [ "$status" -ne 0 ]
  sed 's|hps-pkgset/1|hps-other/1|' "$f" > "$TEST_DIR/d.json"
  run rows "$TEST_DIR/d.json"
  [ "$status" -ne 0 ]
  printf '{"schema":"hps-pkgset/1","files":{}}' > "$TEST_DIR/e.json"
  run rows "$TEST_DIR/e.json"
  [ "$status" -ne 0 ]
  printf 'garbage' > "$TEST_DIR/g.json"
  run rows "$TEST_DIR/g.json"
  [ "$status" -ne 0 ]
}

@test "after the install perl must have its core modules: a plain refusal (3) when it still lacks them" {
  plain_image
  sed -i 's|^touch "\$TEST_DIR/perl-full"$||' "$TEST_DIR/fakebin/apt-get"
  # the manifest is read by the plain reader; the install happens; perl is still perl-base
  cat > "$TEST_DIR/tools/perl" <<EOT
#!/bin/bash
for a in "\$@"; do case "\$a" in -MJSON::PP|-MDigest::SHA|-MMIME::Base64) echo "Can't locate" >&2; exit 2 ;; esac; done
exec /usr/bin/perl "\$@"
EOT
  run bash "$AS" "${ARGS[@]}" --packages-url "$URL"
  [ "$status" -eq 3 ]
  [[ "$output" == *"perl here lacks core modules"* ]]
  [[ "$output" == *"the package set must hold perl"* ]]
  ! grep -q "^install.sh" "$CALLS"
}
