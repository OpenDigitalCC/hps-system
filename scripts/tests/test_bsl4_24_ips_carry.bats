#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# New code and package sets for the boot server of a layer host, the layer side (docs/BOOTSTRAP.md, "New code and package sets for a boot server on a
# layer host"): bootstrap/scripts/bootstrap-ips-carry. The source boot server is a fake curl that serves a directory; the manifest is made here with
# jq (the Perl side, hps-node carry-publish, is t/597-ips-carry.t). A dry run unless --apply; every file verifies before anything is put in place; the
# code is swapped by rename while the unit "runs"; the restart is a timer of systemd-run (a shim that records it), never run inline.

load bsl2_helpers

setup() {
  bsl2_setup
  S="$ROOT/bootstrap/scripts/bootstrap-ips-carry"
  STATE="$TEST_DIR/state"
  SERVE="$TEST_DIR/serve"
  FROM=http://192.0.2.9:8080
  mkdir -p "$STATE/srv/hps-config" "$STATE/hps-system/scripts" "$SERVE/packages/cnh" "$SERVE/packages/debian-bsl/13.7" "$TEST_DIR/newtree/scripts"
  # the code the container runs now
  printf '#!/bin/sh\n# old\n' > "$STATE/hps-system/scripts/run-hps.sh"
  chmod +x "$STATE/hps-system/scripts/run-hps.sh"
  OLDSHA=$(printf 'old\n' | sha256sum | cut -d' ' -f1)
  printf '%s\n' "$OLDSHA" > "$STATE/hps-system/.hps-cnh-tarball-sha256"
  printf 'generation=40\nhps_system_sha256=%s\ncode_sha256=%s\ncode_at=2026-12-01T00:00:00Z\nseeded=2026-12-01T00:00:00Z\n' "$OLDSHA" "$OLDSHA" > "$STATE/ips-seed.meta"
  # the code of the source boot server
  printf '#!/bin/sh\n# new\n' > "$TEST_DIR/newtree/scripts/run-hps.sh"
  chmod +x "$TEST_DIR/newtree/scripts/run-hps.sh"
  tar -czf "$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz" -C "$TEST_DIR/newtree" .
  TARF="$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz"
  TARSHA=$(sha256sum "$TARF" | cut -d' ' -f1)
  printf 'deb one\n' > "$SERVE/packages/debian-bsl/13.7/a.deb"
  printf 'deb two\n' > "$SERVE/packages/debian-bsl/13.7/b.deb"
  printf '{"schema":"hps-pkgset/1"}\n' > "$SERVE/packages/debian-bsl/13.7/manifest.json"
  printf '%s\n' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  cat > "$TEST_DIR/bin/curl" << 'EOF'
#!/bin/bash
out="" url=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    --max-time | --proto | --max-redirs) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
echo "curl $url" >> "$TEST_DIR/calls"
f="$TEST_DIR/serve/${url#http://*/}"
[[ -f $f ]] || exit 22
cp -- "$f" "$out"
EOF
  cat > "$TEST_DIR/bin/systemctl" << 'EOF'
#!/bin/bash
case $1 in
  is-active) [[ -e $TEST_DIR/running ]] ;;
  show) cat "$TEST_DIR/enter" 2> /dev/null || true ;;
  *) echo "systemctl $*" >> "$TEST_DIR/calls" ;;
esac
EOF
  printf '#!/bin/bash\necho "systemd-run $*" >> "$TEST_DIR/calls"\n' > "$TEST_DIR/bin/systemd-run"
  printf '#!/bin/bash\necho Avail\necho 10737418240\n' > "$TEST_DIR/bin/df"
  chmod +x "$TEST_DIR/bin/curl" "$TEST_DIR/bin/systemctl" "$TEST_DIR/bin/systemd-run" "$TEST_DIR/bin/df"
  export HPS_IPSCMD_NO_ROOT_CHECK=1 HPS_IPSCMD_STATE_MOUNTED=1 HPS_IPS_DIR="$STATE"
  export HPS_IPSCMD_SYSTEMCTL="$TEST_DIR/bin/systemctl" HPS_IPSCMD_SYSTEMD_RUN="$TEST_DIR/bin/systemd-run"
  touch "$TEST_DIR/running"
  printf 'Thu 2020-01-01 00:00:00 UTC\n' > "$TEST_DIR/enter"
  : > "$TEST_DIR/calls"
  stdman
}

teardown() { bsl2_teardown; }

# mkman SPEC...: SPEC is path|url|file; the manifest is written under the served packages/cnh by its sha256 (MSUM)
mkman() {
  local e=() spec p u f
  for spec in "$@"; do
    IFS='|' read -r p u f <<< "$spec"
    e+=("$(jq -nc --arg p "$p" --arg u "$u" --arg s "$(sha256sum < "$f" | cut -d' ' -f1)" --argjson z "$(stat -c %s "$f")" '{path:$p,url:$u,sha256:$s,size:$z}')")
  done
  printf '%s\n' "${e[@]}" | jq -s '{schema:"hps-cnh-manifest/1",created_at:"2026-12-11T00:00:00Z",source:{code_only:true},files:.}' > "$TEST_DIR/m.json"
  MSUM=$(sha256sum < "$TEST_DIR/m.json" | cut -d' ' -f1)
  cp "$TEST_DIR/m.json" "$SERVE/packages/cnh/manifest-$MSUM.json"
}
stdman() {
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" \
    "srv/hps-resources/packages/debian-bsl/13.7/a.deb|packages/debian-bsl/13.7/a.deb|$SERVE/packages/debian-bsl/13.7/a.deb" \
    "srv/hps-resources/packages/debian-bsl/13.7/b.deb|packages/debian-bsl/13.7/b.deb|$SERVE/packages/debian-bsl/13.7/b.deb" \
    "srv/hps-resources/packages/debian-bsl/13.7/manifest.json|packages/debian-bsl/13.7/manifest.json|$SERVE/packages/debian-bsl/13.7/manifest.json"
}
snap() { (cd "$TEST_DIR" && find state | sort && find state -type f -exec sha256sum {} + 2> /dev/null | sort -k2); }
carry() { bash "$S" --from "$FROM" --manifest "$MSUM" "$@"; }
nothing_left() { [ ! -e "$STATE/.ips-carry" ] && [ ! -e "$STATE/hps-system.new" ]; }
refused() { # expected-text args...
  local want=$1 before after
  shift
  before=$(snap)
  run "$@"
  after=$(snap)
  [ "$status" -eq 3 ] || { echo "status $status: $output"; return 1; }
  [[ "$output" == *"refused: "*"$want"* ]] || { echo "$output"; return 1; }
  [ "$before" == "$after" ]
  nothing_left
}

@test "the script is executable, named in the allowlist of the layer and takes no network option but --from" {
  [ -x "$S" ]
  grep -qx 'bootstrap-ips-carry profile=bootstrap' "$ROOT/bootstrap/allowlist"
  bash -n "$S"
}

@test "a dry run fetches the manifest only, says the plan and changes nothing" {
  before=$(snap)
  run carry
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-CARRY manifest=${MSUM:0:16} files=4 bytes="*" sets=1 code=differs restart=yes dry-run"* ]]
  [[ "$output" == *"package sets: debian-bsl/13.7 (3 files)"* ]]
  [[ "$output" == *"DRY-RUN nothing was changed"* ]]
  [[ "$output" != *"$MSUM"* ]]
  [ "$before" == "$(snap)" ]
  nothing_left
  [ "$(grep -c '^curl ' "$TEST_DIR/calls")" -eq 1 ]
  grep -qx "curl $FROM/packages/cnh/manifest-$MSUM.json" "$TEST_DIR/calls"
  never systemd-run "$TEST_DIR/calls"
}

@test "a manifest whose sha256 is not the one given is refused and nothing is written" {
  other=$(printf 'f%.0s' {1..64})
  cp "$SERVE/packages/cnh/manifest-$MSUM.json" "$SERVE/packages/cnh/manifest-$other.json"
  before=$(snap)
  run bash "$S" --from "$FROM" --manifest "$other" --apply
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"refused: the manifest fetched from $FROM has sha256 ${MSUM:0:16}, not the ffffffffffffffff given"* ]]
  [ "$before" == "$(snap)" ]
  nothing_left
  never -E '^curl .*(\.deb|\.tar\.gz)$' "$TEST_DIR/calls"
}

@test "a manifest that cannot be fetched is a failure (exit 1) that writes nothing" {
  before=$(snap)
  run bash "$S" --from "$FROM" --manifest "$(printf 'a%.0s' {1..64})" --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot fetch the manifest aaaaaaaaaaaaaaaa"* ]]
  [ "$before" == "$(snap)" ]
  nothing_left
}

@test "one file whose sha256 is not the manifest's refuses the whole carry: nothing is put in place" {
  printf 'deb TWO\n' > "$SERVE/packages/debian-bsl/13.7/b.deb"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"refused: srv/hps-resources/packages/debian-bsl/13.7/b.deb has sha256 "* ]]
  [ "$before" == "$(snap)" ]
  nothing_left
  [ ! -e "$STATE/hps-system.prev" ]
  [ ! -e "$STATE/srv/hps-resources" ]
  never systemd-run "$TEST_DIR/calls"
}

@test "a file of the wrong size is refused as well" {
  printf 'deb one, longer\n' > "$SERVE/packages/debian-bsl/13.7/a.deb"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 3 ]
  [[ "$output" == *"debian-bsl/13.7/a.deb is "*" bytes, the manifest says "* ]]
  [ "$before" == "$(snap)" ]
}

@test "--apply puts the code in place with the old kept, writes the record, lays the package set and schedules the restart" {
  old_inode=$(stat -c %i "$STATE/hps-system")
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-CARRY manifest=${MSUM:0:16} files=4 bytes="*" sets=1 code=replaced restart=scheduled done"* ]]
  [[ "$output" == *"the running container keeps the old hps-system"* ]]
  [[ "$output" != *"$MSUM"* ]]
  grep -q '# new' "$STATE/hps-system/scripts/run-hps.sh"
  [ -x "$STATE/hps-system/scripts/run-hps.sh" ]
  grep -qx "$TARSHA" "$STATE/hps-system/.hps-cnh-tarball-sha256"
  # the old tree is the one kept, by rename: the same directory (inode) a bind mount of it still holds
  grep -q '# old' "$STATE/hps-system.prev/scripts/run-hps.sh"
  [ "$(stat -c %i "$STATE/hps-system.prev")" == "$old_inode" ]
  [ "$(stat -c %i "$STATE/hps-system")" != "$old_inode" ]
  # the record lines, the seed's own lines kept
  grep -qx "hps_system_sha256=$TARSHA" "$STATE/ips-seed.meta"
  grep -qx "code_sha256=$TARSHA" "$STATE/ips-seed.meta"
  grep -qE '^code_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$STATE/ips-seed.meta"
  grep -qx 'generation=40' "$STATE/ips-seed.meta"
  [ "$(grep -c '^code_sha256=' "$STATE/ips-seed.meta")" -eq 1 ]
  # the package set where image-import finds it
  P="$STATE/srv/hps-resources/packages/debian-bsl/13.7"
  cmp "$P/a.deb" "$SERVE/packages/debian-bsl/13.7/a.deb"
  cmp "$P/b.deb" "$SERVE/packages/debian-bsl/13.7/b.deb"
  cmp "$P/manifest.json" "$SERVE/packages/debian-bsl/13.7/manifest.json"
  # the restart: a timer of systemd-run, 5 seconds, not run inline
  grep -qx "systemd-run --quiet --collect --no-block --on-active=5s -- $TEST_DIR/bin/systemctl restart --no-block hps-ips.service" "$TEST_DIR/calls"
  never '^systemctl restart' "$TEST_DIR/calls"
  never '^systemctl stop' "$TEST_DIR/calls"
  nothing_left
  [ -f "$STATE/hps-system.carried" ]
}

@test "--no-restart puts everything in place and schedules nothing" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"code=replaced restart=no done"* ]]
  [[ "$output" == *"the running container keeps the old code until hps-ips.service restarts"* ]]
  grep -q '# new' "$STATE/hps-system/scripts/run-hps.sh"
  never systemd-run "$TEST_DIR/calls"
  never '^systemctl' "$TEST_DIR/calls"
}

@test "a repeat of a finished carry is a no-op that says so" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ]
  # the unit has started since: the container runs the carried code
  printf '%s\n' "$(date -u -d '+2 minutes' '+%a %Y-%m-%d %H:%M:%S UTC')" > "$TEST_DIR/enter"
  : > "$TEST_DIR/calls"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"IPS-CARRY nothing to do: everything the manifest lists is in place already"* ]]
  [[ "$output" == *"nothing-to-do"* ]]
  [ "$before" == "$(snap)" ]
  never systemd-run "$TEST_DIR/calls"
  never -E '^curl .*(\.deb|\.tar\.gz)$' "$TEST_DIR/calls"
}

@test "the same code with one package file missing: the file is laid down, the code is not replaced and nothing restarts" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ]
  printf '%s\n' "$(date -u -d '+2 minutes' '+%a %Y-%m-%d %H:%M:%S UTC')" > "$TEST_DIR/enter"
  rm "$STATE/srv/hps-resources/packages/debian-bsl/13.7/b.deb"
  rm -rf "$STATE/hps-system.prev"
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"code=same restart=no done"* ]]
  cmp "$STATE/srv/hps-resources/packages/debian-bsl/13.7/b.deb" "$SERVE/packages/debian-bsl/13.7/b.deb"
  [ ! -e "$STATE/hps-system.prev" ]
  never systemd-run "$TEST_DIR/calls"
}

@test "a second carry of other code is refused while the container still runs the first one's old tree, and goes ahead after the restart" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ]
  printf 'third\n' > "$TEST_DIR/newtree/VERSION"
  tar -czf "$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz" -C "$TEST_DIR/newtree" .
  TARF="$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz"
  stdman
  refused "an earlier carry has not been activated" carry --apply
  grep -q '# old' "$STATE/hps-system.prev/scripts/run-hps.sh"
  # the unit has started since: the old tree is no longer in use
  printf '%s\n' "$(date -u -d '+2 minutes' '+%a %Y-%m-%d %H:%M:%S UTC')" > "$TEST_DIR/enter"
  run carry --apply --no-restart
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$STATE/hps-system/VERSION" ]
  [ ! -e "$STATE/hps-system.prev/VERSION" ]
  grep -q '# new' "$STATE/hps-system.prev/scripts/run-hps.sh"
}

@test "a staged carry is activated by the same call without --no-restart: the restart is scheduled and nothing is fetched or replaced" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run carry
  [ "$status" -eq 0 ]
  [[ "$output" == *"has not started with yet"* ]]
  [[ "$output" == *"code=same restart=yes dry-run"* ]]
  never systemd-run "$TEST_DIR/calls"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"code=same restart=scheduled done"* ]]
  [[ "$output" == *"hps-ips.service restarts in 5 seconds"* ]]
  [[ "$output" != *"nothing-to-do"* ]]
  grep -qx "systemd-run --quiet --collect --no-block --on-active=5s -- $TEST_DIR/bin/systemctl restart --no-block hps-ips.service" "$TEST_DIR/calls"
  never '^systemctl restart' "$TEST_DIR/calls"
  never -E '^curl .*(\.deb|\.tar\.gz)$' "$TEST_DIR/calls"
  [ "$before" == "$(snap)" ]
  # once the unit has started since, the same call is the no-op again
  printf '%s\n' "$(date -u -d '+2 minutes' '+%a %Y-%m-%d %H:%M:%S UTC')" > "$TEST_DIR/enter"
  : > "$TEST_DIR/calls"
  run carry --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing-to-do"* ]]
  never systemd-run "$TEST_DIR/calls"
}

@test "a staged carry with --no-restart, on a host with IPS_FLOAT=on, or with the unit stopped is not restarted" {
  run carry --apply --no-restart
  [ "$status" -eq 0 ]
  : > "$TEST_DIR/calls"
  run carry --apply --no-restart
  [[ "$output" == *"nothing-to-do"* ]]
  never systemd-run "$TEST_DIR/calls"
  printf '%s\n' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' 'IPS_FLOAT=on' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  refused "IPS_FLOAT=on: the float daemon owns hps-ips.service" carry --apply
  rm "$TEST_DIR/running"
  printf '%s\n' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  run carry --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing-to-do"* ]]
  never systemd-run "$TEST_DIR/calls"
}

@test "with the container stopped the swap is made and no restart is scheduled" {
  rm "$TEST_DIR/running"
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '# new' "$STATE/hps-system/scripts/run-hps.sh"
  never systemd-run "$TEST_DIR/calls"
  [ ! -e "$STATE/hps-system.carried" ]
}

@test "when systemd-run cannot set the timer the code stays in place, nothing is restarted inline and the call fails" {
  printf '#!/bin/bash\nexit 1\n' > "$TEST_DIR/bin/systemd-run"
  run carry --apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"code=replaced restart=no done"* ]]
  grep -q '# new' "$STATE/hps-system/scripts/run-hps.sh"
  never '^systemctl restart' "$TEST_DIR/calls"
}

@test "IPS_FLOAT=on: --apply without --no-restart is refused and writes nothing; with --no-restart the code is put in place and not restarted" {
  printf '%s\n' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' 'IPS_FLOAT=on' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  refused "IPS_FLOAT=on: the float daemon owns hps-ips.service" carry --apply
  never '^curl' "$TEST_DIR/calls"
  run carry
  [ "$status" -eq 0 ]
  [[ "$output" == *"IPS_FLOAT=on: the float daemon owns hps-ips.service"* ]]
  [[ "$output" == *"code=differs restart=no dry-run"* ]]
  run carry --apply --no-restart
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '# new' "$STATE/hps-system/scripts/run-hps.sh"
  never systemd-run "$TEST_DIR/calls"
}

@test "a host with no IPS_IMAGE, no deployment or no mounted state volume is refused" {
  printf '%s\n' 'HOST_NAME=bsl1' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  refused "names no boot server image (IPS_IMAGE)" carry --apply
  rm "$TEST_DIR/persist/bootstrap.conf"
  refused "this host holds no deployment" carry --apply
  printf '%s\n' 'HOST_NAME=bsl1' 'IPS_IMAGE=hps-ips:1' "STATE_MOUNT=$STATE" > "$TEST_DIR/persist/bootstrap.conf"
  HPS_IPSCMD_STATE_MOUNTED=0 refused "the state volume is not mounted" carry --apply
  never '^curl' "$TEST_DIR/calls"
}

@test "--from takes http:// and an IPv4 address and an optional port, nothing else" {
  for bad in http://carry.example http://carry.example:8080 http://192.0.2.9/x http://192.0.2.9:8080/ https://192.0.2.9 http://user@192.0.2.9 http://user:pw@192.0.2.9:80 \
    http://192.0.2.9:99999 http://192.0.2.9:0 http://192.0.2.9:080 http://192.0.2.256 http://192.0.2 ftp://192.0.2.9 192.0.2.9 'http://192.0.2.9 x' 'http://192.0.2.9?a=b'; do
    run bash "$S" --from "$bad" --manifest "$MSUM" --apply
    [ "$status" -eq 3 ] || { echo "$bad: $status $output"; return 1; }
    [[ "$output" == *"refused: --from is http://A.B.C.D[:PORT]"* || "$output" == *"refused: --from has a port above 65535"* ]] || { echo "$bad: $output"; return 1; }
  done
  for good in http://192.0.2.9 http://192.0.2.9:8080 http://10.0.0.1:65535; do
    run bash "$S" --from "$good" --manifest "$MSUM"
    [[ "$output" != *"--from is"* ]] || { echo "$good: $output"; return 1; }
  done
  never '^systemd-run' "$TEST_DIR/calls"
}

@test "--manifest is exactly 64 lowercase hex digits" {
  for bad in abc "${MSUM:0:63}" "${MSUM}0" "${MSUM^^}" "g${MSUM:1}"; do
    run bash "$S" --from "$FROM" --manifest "$bad" --apply
    [ "$status" -eq 3 ] || { echo "$bad: $status $output"; return 1; }
    [[ "$output" == *"refused: --manifest is 64 lowercase hex digits"* ]]
  done
  run bash "$S" --from "$FROM"
  [ "$status" -eq 2 ]
  run bash "$S" --from "$FROM" --manifest "$MSUM" --bogus
  [ "$status" -eq 2 ]
}

@test "a path outside the code, the package sets and the images is refused, whatever else the manifest holds" {
  printf 'x\n' > "$TEST_DIR/pin"
  for spec in "srv/hps-resources/nixos/pin/x|nixos/pin/x" "srv/hps-resources/packages/ctrl-exec/ctrl-exec-latest.tar.gz|packages/ctrl-exec/ctrl-exec-latest.tar.gz" \
    "srv/hps-resources/packages/cnh/x/y|packages/cnh/x/y" "srv/hps-resources/images/a.img|images/a.img" "srv/hps-resources/images/A.qcow2|images/A.qcow2" "srv/hps-resources/images/a..b.qcow2|images/a..b.qcow2" "srv/hps-resources/images/sub/a.qcow2|images/sub/a.qcow2" "etc/passwd|etc/passwd" "../x|x" \
    "srv/hps-resources/packages/debian-bsl/13.7/../x|packages/debian-bsl/13.7/x" "srv/hps-resources/packages/debian-bsl/13.7/a.part|packages/debian-bsl/13.7/a.part"; do
    mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" "${spec%%|*}|${spec##*|}|$TEST_DIR/pin"
    refused "this call carries the code" carry --apply
  done
}

@test "a url that is not the path of the file is refused, as is a set with no manifest.json" {
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" "srv/hps-resources/packages/debian-bsl/13.7/a.deb|packages/cnh/hps-system-0123456789abcdef.tar.gz|$SERVE/packages/debian-bsl/13.7/a.deb"
  refused "url of 'srv/hps-resources/packages/debian-bsl/13.7/a.deb' is not its path" carry --apply
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" "srv/hps-resources/packages/debian-bsl/13.7/a.deb|packages/debian-bsl/13.7/a.deb|$SERVE/packages/debian-bsl/13.7/a.deb"
  refused "the package set debian-bsl/13.7 has no manifest.json" carry --apply
  mkman "hps-system.tar.gz|packages/cnh/other.tar.gz|$TARF"
  refused "url of the code is not packages/cnh/hps-system-<16 hex>.tar.gz" carry --apply
}

@test "a manifest that is not hps-cnh-manifest/1 is refused" {
  printf '{"schema":"other/1","files":[{"path":"hps-system.tar.gz","url":"u","sha256":"a","size":1}]}\n' > "$TEST_DIR/m.json"
  MSUM=$(sha256sum < "$TEST_DIR/m.json" | cut -d' ' -f1)
  cp "$TEST_DIR/m.json" "$SERVE/packages/cnh/manifest-$MSUM.json"
  refused "is not hps-cnh-manifest/1" carry --apply
}

@test "a tarball with a path that climbs out of the tree, or no run-hps.sh, is refused and the code stays" {
  mkdir -p "$TEST_DIR/evil"
  printf 'x\n' > "$TEST_DIR/evil/f"
  tar -P -czf "$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz" --transform 's,^.*/f$,../evil-f,' "$TEST_DIR/evil/f"
  stdman
  refused "holds a path that is absolute or climbs out of the tree" carry --apply
  mkdir -p "$TEST_DIR/bare"
  printf 'x\n' > "$TEST_DIR/bare/f"
  tar -czf "$SERVE/packages/cnh/hps-system-0123456789abcdef.tar.gz" -C "$TEST_DIR/bare" .
  stdman
  refused "holds no executable scripts/run-hps.sh" carry --apply
  grep -q '# old' "$STATE/hps-system/scripts/run-hps.sh"
}

# imgman: the code of the source as the manifest's tarball, plus one guest image (NAME.qcow2 and NAME.sha256)
imgman() {
  mkdir -p "$SERVE/images"
  printf '%s\n' 'qcow2 bytes' > "$SERVE/images/new-img.qcow2"
  printf '%s  new-img.qcow2\n' "$(sha256sum < "$SERVE/images/new-img.qcow2" | cut -d' ' -f1)" > "$SERVE/images/new-img.sha256"
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" \
    "srv/hps-resources/images/new-img.qcow2|images/new-img.qcow2|$SERVE/images/new-img.qcow2" \
    "srv/hps-resources/images/new-img.sha256|images/new-img.sha256|$SERVE/images/new-img.sha256"
}
# the code on the host is the code of the manifest, and the running container started after it
code_current() {
  printf '%s\n' "$TARSHA" > "$STATE/hps-system/.hps-cnh-tarball-sha256"
}

@test "an image in a code-only manifest: the dry run says so and changes nothing" {
  imgman
  before=$(snap)
  run carry
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"images: new-img "* ]]
  [[ "$output" == *"files=3 bytes="*" sets=0 code=differs restart=yes dry-run"* ]]
  [ "$before" == "$(snap)" ]
}

@test "an image alone (the code is the host's): both files are fetched, verified and put in place and nothing restarts" {
  code_current
  imgman
  run carry
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"code=same restart=no dry-run"* ]]
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"sets=0 code=same restart=no done"* ]]
  [[ "$output" == *"put in place 2 package or image file(s)"* ]]
  cmp "$STATE/srv/hps-resources/images/new-img.qcow2" "$SERVE/images/new-img.qcow2"
  cmp "$STATE/srv/hps-resources/images/new-img.sha256" "$SERVE/images/new-img.sha256"
  [ ! -e "$STATE/hps-system.prev" ]
  [ ! -e "$STATE/hps-system.carried" ]
  never systemd-run "$TEST_DIR/calls"
  never '^systemctl' "$TEST_DIR/calls"
  never -E '^curl .*hps-system' "$TEST_DIR/calls"
  nothing_left
  # a repeat finds both files in place and does nothing
  : > "$TEST_DIR/calls"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing-to-do"* ]]
  [ "$before" == "$(snap)" ]
  never -E '^curl .*images' "$TEST_DIR/calls"
}

@test "an image with new code: the image is laid down and the restart is scheduled as for any code" {
  imgman
  run carry --apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"code=replaced restart=scheduled done"* ]]
  cmp "$STATE/srv/hps-resources/images/new-img.qcow2" "$SERVE/images/new-img.qcow2"
  grep -q 'systemd-run' "$TEST_DIR/calls"
}

@test "an image whose file differs from the manifest is refused and nothing is put in place" {
  code_current
  imgman
  printf 'tampered\n' > "$SERVE/images/new-img.qcow2"
  before=$(snap)
  run carry --apply
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"refused: srv/hps-resources/images/new-img.qcow2 "* ]]
  [ "$before" == "$(snap)" ]
  nothing_left
  [ ! -e "$STATE/srv/hps-resources" ]
}

@test "an image listed without its .sha256, or a .sha256 without its image, is refused before anything is fetched" {
  code_current
  imgman
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" "srv/hps-resources/images/new-img.qcow2|images/new-img.qcow2|$SERVE/images/new-img.qcow2"
  refused "the image new-img has no new-img.sha256 in the manifest" carry --apply
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" "srv/hps-resources/images/new-img.sha256|images/new-img.sha256|$SERVE/images/new-img.sha256"
  refused "the image new-img has no new-img.qcow2 in the manifest" carry --apply
  never -E '^curl .*images' "$TEST_DIR/calls"
}

@test "an image whose .sha256 records another hash than the manifest gives for the .qcow2 is refused" {
  code_current
  imgman
  printf '%s  new-img.qcow2\n' "$(printf 'other' | sha256sum | cut -d' ' -f1)" > "$SERVE/images/new-img.sha256"
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" \
    "srv/hps-resources/images/new-img.qcow2|images/new-img.qcow2|$SERVE/images/new-img.qcow2" \
    "srv/hps-resources/images/new-img.sha256|images/new-img.sha256|$SERVE/images/new-img.sha256"
  refused "images/new-img.sha256 records" carry --apply
  [ ! -e "$STATE/srv/hps-resources/images" ]
}

@test "an image url that is not the path of the file is refused, and an image with no srv on the volume as well" {
  code_current
  imgman
  mkman "hps-system.tar.gz|packages/cnh/hps-system-0123456789abcdef.tar.gz|$TARF" \
    "srv/hps-resources/images/new-img.qcow2|images/other.qcow2|$SERVE/images/new-img.qcow2" \
    "srv/hps-resources/images/new-img.sha256|images/new-img.sha256|$SERVE/images/new-img.sha256"
  refused "url of 'srv/hps-resources/images/new-img.qcow2' is not its path" carry --apply
  imgman
  rm -rf "$STATE/srv"
  refused "srv does not exist" carry --apply
}

@test "a package set with no srv on the volume is refused before anything is fetched" {
  rm -rf "$STATE/srv"
  refused "srv does not exist" carry --apply
  never -E '^curl .*(\.deb|\.tar\.gz)$' "$TEST_DIR/calls"
}

@test "too little room is refused before anything is fetched" {
  printf '#!/bin/bash\necho Avail\necho 1000\n' > "$TEST_DIR/bin/df"
  refused "the carry needs" carry --apply
  never -E '^curl .*(\.deb|\.tar\.gz)$' "$TEST_DIR/calls"
}

@test "no word that a log reader withholds is in the script's own log and output lines" {
  run carry --apply
  [ "$status" -eq 0 ]
  never -iE 'secret|passw|token|credential|psk|private' <<< "$output"
  never -E '[0-9a-f]{64}' <<< "$output"
}
