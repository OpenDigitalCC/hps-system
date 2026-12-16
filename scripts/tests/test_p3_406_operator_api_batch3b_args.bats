#!/usr/bin/env bats
#
# Batch 3b options through the operator API's own argument filter (ips-admin/ips-admin-exec, reached through the
# ips-admin wrapper and the auth hook the way test_p3_387 does): a value with a "/" is refused there unless it is an
# IPv4 CIDR (or --image of hps-node), so a package set is named NAME:VERSION through the API and packages/NAME/VERSION
# is refused there (it works only when the tool is run directly). Every value form of the options batch 3b added to
# hps-onboard and hps-node must pass the filter: a form that does not is a tool nobody can reach.
bats_require_minimum_version 1.5.0

FULL="hpsop_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TENT="hpsop_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

hash_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-406.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export ROOT
  W="$ROOT/ips-admin"
  mkdir -p "$TEST_DIR/sys/bin" "$TEST_DIR/bin" "$TEST_DIR/conf" "$TEST_DIR/launch"
  export HPS_BASE="$TEST_DIR"
  printf 'HPS_SYSTEM_BASE=%s\nHPS_CONFIG_BASE=%s/config\n' "$TEST_DIR/sys" "$TEST_DIR" > "$TEST_DIR/hps.conf"
  for t in hps-tenant hps-node hps-onboard hps-state hps-state-push-queued hps-cluster-config; do
    cat > "$TEST_DIR/sys/bin/$t" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
EOT
    chmod +x "$TEST_DIR/sys/bin/$t"
  done
  # hps-bootstrap: the arguments, the caller the agent names, and what is on its standard input
  cat > "$TEST_DIR/sys/bin/hps-bootstrap" <<'EOT'
#!/bin/bash
echo "tool=${0##*/} args=$*"
echo "caller=${ENVEXEC_CALLER_NAME:-unset}"
echo "stdin=[$(cat)]"
EOT
  chmod +x "$TEST_DIR/sys/bin/hps-bootstrap"
  cat > "$TEST_DIR/bin/logger" <<'EOT'
#!/bin/bash
echo "$*" >> "$TEST_DIR/syslog"
EOT
  chmod +x "$TEST_DIR/bin/logger"
  export PATH="$TEST_DIR/bin:$PATH"

  HOOK="$TEST_DIR/conf/auth-hook-hps"
  export HOOK
  cp "$ROOT/scripts/ctrl-exec-auth-hook.sh" "$HOOK"
  chmod 0755 "$HOOK"
  printf 'ips_agent = ips.lab.hps\nscripts = hps-tenant hps-tenant-define hps-tenant-admin hps-onboard hps-node hps-state hps-workload hps-bootstrap hps-bootstrap-ips-op-input\n' > "$TEST_DIR/conf/hps-operator.conf"
  {
    printf 'alice %s\n' "$(hash_of "$FULL")"
    printf 'tina %s acme\n' "$(hash_of "$TENT")"
  } > "$TEST_DIR/conf/hps-operators"
  # shellcheck disable=SC2016  # the launcher runs $HOOK itself
  printf '#!/bin/bash\n"$HOOK"\nrc=$?\nexit "$rc"\n' > "$TEST_DIR/launch/ctrl-exec-api"
  chmod +x "$TEST_DIR/launch/ctrl-exec-api"
  API="$TEST_DIR/launch/ctrl-exec-api"
  unset ENVEXEC_PEER_UID ENVEXEC_TOKEN ENVEXEC_ARGS_JSON ENVEXEC_USERNAME ENVEXEC_CALLER ENVEXEC_LISTENER
}

teardown() {
  rm -rf "$TEST_DIR"
}

treq() {
  env -u ENVEXEC_ARGS_JSON ENVEXEC_CALLER=api ENVEXEC_LISTENER=tls ENVEXEC_ACTION=run ENVEXEC_SCRIPT="$2" \
    ENVEXEC_HOSTS=ips.lab.hps ENVEXEC_SOURCE_IP=10.99.1.50 ENVEXEC_TOKEN="$1" ENVEXEC_USERNAME=erin ENVEXEC_ARGS_JSON="$3" "$API"
}

@test "hps-node carry-in --package NAME:VERSION passes the filter; the path form is refused there" {
  run "$W/hps-node" carry-in cnh-001 --package debian-bsl:13.7 --dry-run
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=carry-in cnh-001 --package debian-bsl:13.7 --dry-run"* ]]
  run "$W/hps-node" carry-in cnh-001 --package debian-bsl:13.7 --package other-set:2~x.1 --no-restart
  [ "$status" -eq 2 ]    # '~' is not a token character: a version with a tilde is not nameable here (sets hold clean names)
  run "$W/hps-node" carry-in cnh-001 --package packages/debian-bsl/13.7 --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"a '/' is accepted only in an IPv4 CIDR"* ]]
  [[ "$output" != *"tool="* ]]
}

@test "the other hps-node carry-in options pass the filter" {
  run "$W/hps-node" carry-in cnh-001 --no-restart --no-ctrl-exec --wait 300 --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run "$W/hps-node" carry-in cnh-001 --image docker.io/library/ips-hps:latest --iface enp2s0 --address 10.15.0.1/24
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "hps-onboard add and pair-open: every value form passes the filter" {
  run "$W/hps-onboard" add 52:54:00:aa:bb:cc --type BSL --hostname bsl-001 --ip 10.99.1.40 --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-onboard args=add 52:54:00:aa:bb:cc --type BSL --hostname bsl-001 --ip 10.99.1.40 --json"* ]]
  run "$W/hps-onboard" add 525400aabbcc --type BSL --hostname bsl-001 --ip 10.99.1.40
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" pair-open bsl-001 --seconds 300
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"args=pair-open bsl-001 --seconds 300"* ]]
  run "$W/hps-onboard" pair-open 52:54:00:aa:bb:cc --seconds=600
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" pair-open bsl-001
  [ "$status" -eq 0 ]
  run "$W/hps-onboard" show bsl-001 --json
  [ "$status" -eq 0 ]
}

@test "hps-node net-apply: every form passes the filter; a path or a shell word does not" {
  run "$W/hps-node" net-apply bsl-001
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=net-apply bsl-001"* ]]
  run "$W/hps-node" net-apply 52:54:00:aa:bb:cc --dry-run --json --wait 60
  [ "$status" -eq 0 ] || { echo "refused: $output"; false; }
  [[ "$output" == *"tool=hps-node args=net-apply 52:54:00:aa:bb:cc --dry-run --json --wait 60"* ]]
  run "$W/hps-node" net-apply bsl-001.lab.hps --wait=900
  [ "$status" -eq 0 ]
  local a
  for a in 'bsl-001;id' 'packages/bsl' '../bsl-001' 'bsl 001' '$(id)'; do
    run "$W/hps-node" net-apply "$a"
    [ "$status" -eq 2 ] || { echo "accepted: [$a]"; false; }
    [[ "$output" != *"tool="* ]]
  done
  grep -q 'ips-admin.*run tool=hps-node args=net-apply bsl-001' "$TEST_DIR/syslog"
}

@test "the auth hook lets a full operator run net-apply and the tenant credential not" {
  run treq "$FULL" hps-node '["net-apply","bsl-001","--dry-run"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-node '["net-apply","bsl-001","--json","--wait","60"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-node '["net-apply","bsl-001"]'
  [ "$status" -eq 3 ]
}

@test "the auth hook lets a full operator run these and the tenant credential none" {
  run treq "$FULL" hps-node '["carry-in","cnh-001","--package","debian-bsl:13.7","--dry-run"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["add","52:54:00:aa:bb:cc","--type","BSL","--hostname","bsl-001","--ip","10.99.1.40"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-onboard '["pair-open","bsl-001","--seconds","300"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-onboard '["pair-open","bsl-001"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-node '["carry-in","cnh-001","--package","debian-bsl:13.7"]'
  [ "$status" -eq 3 ]
}

# --- hps-state: the operator's view and drive of the copy of the state to the bootstrap hosts
@test "hps-state generation, targets, status and push pass the filter; push goes to the queued tool" {
  run "$W/hps-state" generation
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-state args=generation"* ]]
  run "$W/hps-state" targets --json
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=targets --json"* ]]
  run "$W/hps-state" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state args=status"* ]]
  run "$W/hps-state" status --json
  [ "$status" -eq 0 ]
  run "$W/hps-state" push
  [ "$status" -eq 0 ]
  [[ "$output" == *"tool=hps-state-push-queued args="* ]]
  run "$W/hps-state" push --json --target bsl-001 --target 52:54:00:aa:bb:cc --target bsl-002.lab.hps
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-state-push-queued args=--json --target bsl-001 --target 52:54:00:aa:bb:cc --target bsl-002.lab.hps"* ]]
}

@test "hps-state: the receiver verbs and anything with --root are refused with a plain line, and nothing runs" {
  local v
  for v in receive promote archive verify manifest sender-status bogus; do
    run "$W/hps-state" "$v" --json
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" == *"only generation, targets, status, push, freeze, thaw and replica-setaside are open to ips-admin"* ]]
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-state"
  [ "$status" -eq 2 ]
  [[ "$output" == *"a verb is needed"* ]]
  for v in "status --root /srv/state" "status --root=/srv/state" "generation --root=/x" "push --root /x" "targets --root /x" "push --chunk-size 5" "push --chunk-size=5"; do
    # shellcheck disable=SC2086  # the words are the test
    run "$W/hps-state" $v
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" == *"not open to ips-admin"* ]]
    [[ "$output" != *"tool="* ]]
  done
  for v in "generation --json" "targets --target x" "status x" "push --force" "push x" "push --target" "push --json --target"; do
    # shellcheck disable=SC2086
    run "$W/hps-state" $v
    [ "$status" -eq 2 ] || { echo "accepted: $v $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-state" push --target 'a;b'
  [ "$status" -eq 2 ]
  run "$W/hps-state" push --target packages/x
  [ "$status" -eq 2 ]
}

@test "hps-state: a full operator runs it through the hook, a tenant login none of it" {
  run treq "$FULL" hps-state '["targets","--json"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-state '["push","--target","bsl-001"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-state '["targets"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["push"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["generation"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-state '["status"]'
  [ "$status" -eq 3 ]
}

@test "hps-cluster-config set keyserver_recovery takes key server URLs, and a '/' nowhere else" {
  run "$W/hps-cluster-config" set keyserver_recovery http://10.100.1.2:7501
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-cluster-config args=set keyserver_recovery http://10.100.1.2:7501"* ]]
  run "$W/hps-cluster-config" set keyserver_recovery http://keys.local,http://10.100.1.2:7501
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local bad
  for bad in http://10.100.1.2:7501/adv http://a@10.100.1.2 https://10.100.1.2 http://10.100.1.2:7501?x=1 \
    http:///etc http://-x http://a..b http://10.100.1.2:7501, /etc/passwd http://10.100.1.2/../x; do
    run "$W/hps-cluster-config" set keyserver_recovery "$bad"
    [ "$status" -eq 2 ] || { echo "admitted: $bad"; echo "$output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  # the admission is for this key only: the same URL as the value of another key is refused as before
  run "$W/hps-cluster-config" set dns_domain http://10.100.1.2:7501
  [ "$status" -eq 2 ]
  [[ "$output" == *"a '/' is accepted only in an IPv4 CIDR"* ]]
  run "$W/hps-node" resources http://10.100.1.2:7501
  [ "$status" -eq 2 ]
}

# --- hps-bootstrap: the bootstrap layer's hosts through the operator API
refused_bs() { # the call is refused by the gate: exit 2, the tool did not run
  run "$W/$1" "${@:2}"
  [ "$status" -eq 2 ] || { echo "admitted: $*: $output"; false; }
  [[ "$output" != *"tool="* ]]
}

@test "hps-bootstrap: every verb that acts on a host or reads passes the filter, with the options it takes" {
  local c
  for c in \
    "deploy --host bsl-001 --boot-disk ata-X1 --boot-disk ata-X2 --data-disk ata-D1 --host-address 10.9.0.5/24 --boot-nic-mac 52:54:00:aa:bb:cc --host-gateway 10.9.0.1 --first-deployment" \
    "update bsl-001 --dry-run" "update bsl-001 --image a1b2c3d4e5f6 --apply" "update bsl-001 --rollback --force-holder" \
    "disk-show bsl-001" "state-key bsl-001 check" "state-key bsl-001 init" "state-key bsl-001 status" "state-key bsl-001 discard" "state-key bsl-001 discard --apply" "state-key bsl-001 open" "key-server bsl-001 setup""key-server bsl-001 setup --port 7500" "key-server bsl-001 setup --port 7500 --keep-port 80" "key-server bsl-001 status" \
    "cluster-vm bsl-001 --mac 52:54:00:aa:bb:cc --disk ata-X1 --memory 4096" "cluster-vm bsl-001 --status" \
    "host-vm-add bsl-001 vm1 --mac 52:54:00:aa:bb:01 --memory 2048 --vcpus 2 --order 1 --disk ata-D1 --bridge br-prov --smbios-vendor ACME --smbios-product x1" \
    "host-vm-change bsl-001 vm1 --memory 4096 --no-smbios" "host-vm-remove bsl-001 vm1" "host-vm-start bsl-001 vm1 --apply" "host-vm-stop bsl-001 vm1" "host-vm-resume bsl-001 vm1" "host-vm-resume bsl-001 vm1 --any-reason --apply" "host-vm-list bsl-001" "host-vm-console bsl-001 vm1" "host-vm-console bsl-001 vm1 --lines 15 --qemu" \
    "ips-net bsl-001 --bridge br-ips --address 10.9.0.5/24 --service-address --apply" "ips-net bsl-001 --default" "ips-net bsl-001 --allow-op --apply" \
    "ips-image bsl-001 --archive cafe0002 --image ips-hps:latest" "ips-image bsl-001 --remove" \
    "ips-seed bsl-001 --from-replica --max-behind 3" "ips-seed bsl-001 --code --apply" \
    "ips-seed bsl-001 --new-cluster lab2 --iface br-ips --address 10.9.0.5/24 --dhcp-range 10.9.0.100-10.9.0.200 --domain lab2.hps --static-range 10.9.0.10-10.9.0.50" \
    "ips-resources bsl-001 --set core --set starter --prune --recheck --dry-run" "ips-resources bsl-001 --all --apply" \
    "ips-status bsl-001" "ips-log bsl-001 --program dnsmasq --lines 100 --grep error" \
    "ips-float bsl-001 --json" "ips-float bsl-001 --rank 10 --apply" "ips-float bsl-001 --move" \
    "ips-state-target bsl-001 --off" "ips-state-target bsl-001 --on --apply" \
    "ips-op bsl-001 hps-onboard list --json" "ips-op bsl-001 hps-cluster-config set network_dhcp_cidr 10.0.0.1/24" \
    "image-list --json" "image-prune --keep 2 --apply" "image-export --image a1b2c3d4e5f6 --archive cafe0002 --apply" "image-import --apply" \
    "build --dry-run" "build --rebuild-check" "sync --dry-run" "sync --dry-run --release trixie"; do
    # shellcheck disable=SC2086  # the words are the test
    run "$W/hps-bootstrap" $c
    [ "$status" -eq 0 ] || { echo "refused: $c: $output"; false; }
    [[ "$output" == *"tool=hps-bootstrap args=$c"* ]] || { echo "args: $c: $output"; false; }
  done
}

@test "hps-bootstrap: ips-standdown, a real build, a real sync, a verb that is not one and no verb are refused" {
  refused_bs hps-bootstrap ips-standdown
  [[ "$output" == *"ips-standdown is not open to ips-admin"* ]]
  refused_bs hps-bootstrap ips-standdown --resume --apply
  refused_bs hps-bootstrap build
  [[ "$output" == *"only --dry-run and --rebuild-check are open"* ]]
  refused_bs hps-bootstrap build --work scratch
  refused_bs hps-bootstrap sync
  [[ "$output" == *"only --dry-run is open"* ]]
  refused_bs hps-bootstrap sync --release trixie
  refused_bs hps-bootstrap status
  refused_bs hps-bootstrap nonsense
  refused_bs hps-bootstrap
  [[ "$output" == *"a verb is needed"* ]]
  refused_bs hps-bootstrap '--help'
  refused_bs hps-bootstrap 'disk-show;id'
}

@test "hps-bootstrap: host-vm-resume takes --any-reason and --apply and no other option" {
  refused_bs hps-bootstrap host-vm-resume bsl-001 vm1 --any
  refused_bs hps-bootstrap host-vm-resume bsl-001 vm1 --force
  refused_bs hps-bootstrap host-vm-resume bsl-001 vm1 --memory 2048
  refused_bs hps-bootstrap host-vm-resume bsl-001 vm1 --any-reasons
}

@test "hps-bootstrap: host-vm-console takes --lines and --qemu and no other option" {
  refused_bs hps-bootstrap host-vm-console bsl-001 vm1 --apply
  refused_bs hps-bootstrap host-vm-console bsl-001 vm1 --line 5
  refused_bs hps-bootstrap host-vm-console bsl-001 vm1 --qemus
}

@test "hps-bootstrap: ips-state-target takes --off, --on and --apply and no other option" {
  refused_bs hps-bootstrap ips-state-target bsl-001 --json
  refused_bs hps-bootstrap ips-state-target bsl-001 --of
  refused_bs hps-bootstrap ips-state-target bsl-001 --off --rank 3
}

@test "hps-bootstrap: key-server takes --port and no other option; a path or a name is not one" {
  refused_bs hps-bootstrap key-server bsl-001 setup --name tang-x
  [[ "$output" == *"the option --name is not open to ips-admin"* ]]
  refused_bs hps-bootstrap key-server bsl-001 setup --key-dir /tmp/x
  refused_bs hps-bootstrap key-server bsl-001 setup --port=7500 --no-mdns
  refused_bs hps-bootstrap key-server bsl-001 setup --port 7500/x
  refused_bs hps-bootstrap key-server bsl-001 setup --port '75;00'
  refused_bs hps-bootstrap key-server bsl-001 setup --port 7500 --keep-port 80/x
  refused_bs hps-bootstrap key-server bsl-001 setup --port 7500 --keep-port '80;1'
}

@test "hps-bootstrap: ips-op --input is not a form of the plain tool; its own tool takes it" {
  refused_bs hps-bootstrap ips-op bsl-001 --input hps-workload-define w1
  [[ "$output" == *"hps-bootstrap-ips-op-input"* ]]
  refused_bs hps-bootstrap ips-op --input bsl-001 hps-workload-define
}

@test "hps-bootstrap: an IPv4 CIDR passes, and a '/' anywhere else does not" {
  run "$W/hps-bootstrap" ips-net bsl-001 --bridge br-ips --address 10.9.0.5/24
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=ips-net bsl-001 --bridge br-ips --address 10.9.0.5/24"* ]]
  local a
  for a in 10.9.0.5/24/x 10.9.0.5/ 10.9.0/24 /24 ../24 10.9.0.5/245 packages/x pool/enc /etc/passwd 10.9.0.5/24,10.9.0.6/24; do
    refused_bs hps-bootstrap ips-net bsl-001 --bridge br-ips --address "$a"
  done
  [[ "$output" == *"a '/' is accepted only in an IPv4 CIDR"* ]]
  refused_bs hps-bootstrap ips-image bsl-001 --image docker.io/library/ips-hps:latest
  refused_bs hps-bootstrap image-prune '--keep=1/2'
}

@test "hps-bootstrap: a key server URL passes after --key-server and after state-key HOST servers, and nowhere else" {
  run "$W/hps-bootstrap" deploy --host bsl-001 --boot-disk ata-X1 --key-server http://10.0.0.5:7501 --key-server http://keys.local --key-server http://k2.local:7502
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"--key-server http://10.0.0.5:7501 --key-server http://keys.local --key-server http://k2.local:7502"* ]]
  run "$W/hps-bootstrap" state-key bsl-001 servers http://10.0.0.5 http://keys.local:7501 http://10.0.0.6:80
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"args=state-key bsl-001 servers http://10.0.0.5 http://keys.local:7501 http://10.0.0.6:80"* ]]
  # out of place: another option, another verb, another word of the same verb, the words of ips-op
  refused_bs hps-bootstrap deploy --host http://10.0.0.5 --boot-disk ata-X1
  refused_bs hps-bootstrap deploy --host bsl-001 --boot-disk http://10.0.0.5
  refused_bs hps-bootstrap deploy --host bsl-001 --boot-disk ata-X1 --key-server=http://10.0.0.5
  refused_bs hps-bootstrap state-key bsl-001 check http://10.0.0.5
  refused_bs hps-bootstrap state-key http://10.0.0.5 servers http://10.0.0.6
  refused_bs hps-bootstrap state-key bsl-001 servers http://10.0.0.5 --x http://10.0.0.6
  refused_bs hps-bootstrap ips-log bsl-001 --grep http://10.0.0.5
  refused_bs hps-bootstrap ips-op bsl-001 hps-node show --key-server http://10.0.0.5
  refused_bs hps-bootstrap ips-op bsl-001 hps-cluster-config set keyserver_recovery http://10.0.0.5
  # the form: http://<IPv4>[:port] or http://<name>.local[:port], nothing more
  local bad
  for bad in https://10.0.0.5 http://10.0.0.5/ http://10.0.0.5/adv http://10.0.0.5:7501/x http://a@10.0.0.5 http://10.0.0.5:7501? http://keys http://a.b.local \
    http://-x.local http://keys.local. http://keys.local/ http://10.0.0.5, http://10.0.0.5,http://10.0.0.6 http://10.0..5 http://10.0.0.5: http://:7501 http:///etc \
    http://keys.lan http://[::1] /etc/passwd; do
    refused_bs hps-bootstrap deploy --host bsl-001 --boot-disk ata-X1 --key-server "$bad"
    refused_bs hps-bootstrap state-key bsl-001 servers http://10.0.0.5 "$bad"
  done
  [[ "$output" == *"a key server is http://<IPv4>[:port] or http://<name>.local[:port]"* ]]
}

@test "hps-bootstrap: an option that names a path is refused, and the message names it" {
  local c opt
  for c in "build --dry-run --debs" "build --dry-run --tree" "build --dry-run --out" "build --rebuild-check --work" "sync --dry-run --out" "sync --dry-run --resources" \
    "sync --dry-run --keyring" "sync --dry-run --extra" "deploy --host bsl-001 --boot-disk ata-X1 --ips-image-archive" "image-export --resources"; do
    opt="${c##* }"
    # shellcheck disable=SC2086
    run "$W/hps-bootstrap" $c scratch
    [ "$status" -eq 2 ] || { echo "admitted: $c: $output"; false; }
    [[ "$output" == *"hps-bootstrap: $opt names a path on the boot server and is not open to ips-admin"* ]] || { echo "no name: $c: $output"; false; }
    [[ "$output" != *"tool="* ]]
    # the =VALUE form, and a value that is not a path in form
    # shellcheck disable=SC2086
    run "$W/hps-bootstrap" ${c% *} "$opt=scratch"
    [ "$status" -eq 2 ]
    [[ "$output" == *"$opt names a path"* ]]
  done
  run "$W/hps-bootstrap" build --dry-run --debs /srv/x
  [ "$status" -eq 2 ]
  [[ "$output" == *"--debs names a path"* ]]
}

@test "hps-bootstrap: an option is taken by its exact name, so no abbreviation and no other option passes" {
  local c
  for c in "build --dry-run --ou x" "build --dry-run --deb x" "build --dry-run --tr x" "deploy --host bsl-001 --boot-disk ata-X1 --ips-image-arch x" "image-prune --ke 1" \
    "image-prune --kee=1 --apply" "disk-show bsl-001 --json" "ips-status bsl-001 --apply" "ips-log bsl-001 --apply" "image-list --apply" "update bsl-001 --root x" "ips-seed bsl-001 --code -x"; do
    # shellcheck disable=SC2086
    run "$W/hps-bootstrap" $c
    [ "$status" -eq 2 ] || { echo "admitted: $c: $output"; false; }
    [[ "$output" != *"tool="* ]]
  done
  run "$W/hps-bootstrap" image-prune --keep 2 --apply
  [ "$status" -eq 0 ]
}

@test "hps-bootstrap: arguments are plain tokens; a metacharacter, a space, '..' and more than 64 arguments are refused" {
  local a
  for a in 'a;b' '$(id)' 'a b' 'a|b' "a'b" '' ../x a..b; do
    refused_bs hps-bootstrap disk-show "$a"
  done
  local args=()
  for i in $(seq 1 64); do args+=("a$i"); done
  refused_bs hps-bootstrap ips-op bsl-001 hps-onboard "${args[@]}"
}

@test "hps-bootstrap-ips-op-input: the input is the run's, --input is put in, and only the three verbs take it" {
  run bash -c "printf 'w1 body' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-workload-define w1 --dry-run"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tool=hps-bootstrap args=ips-op bsl-001 --input hps-workload-define w1 --dry-run"* ]]
  [[ "$output" == *"stdin=[w1 body]"* ]]
  run bash -c "printf 'text' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-issues-input resolve 20261112-001 --by -"
  [ "$status" -eq 0 ]
  [[ "$output" == *"args=ips-op bsl-001 --input hps-issues-input resolve 20261112-001 --by -"* ]]
  run bash -c "printf 'a = b' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-cluster-config-apply --dry-run"
  [ "$status" -eq 0 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-bmc-credential x"
  [ "$status" -eq 2 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-tenant-define x"
  [ "$status" -eq 2 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-onboard list"
  [ "$status" -eq 2 ]
  [[ "$output" != *"tool="* ]]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001"
  [ "$status" -eq 2 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' --apply hps-workload-define w1"
  [ "$status" -eq 2 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-workload-define 'a;b'"
  [ "$status" -eq 2 ]
  run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-workload-define w1 10.0.0.1/24/x"
  [ "$status" -eq 2 ]
  # the input is never in the log
  run bash -c "printf 'S3cret-body' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-workload-define w1"
  [ "$status" -eq 0 ]
  run ! grep -q 'S3cret-body' "$TEST_DIR/syslog"
}

@test "hps-bootstrap: the audit line and the caller reach the tool as for the other tools; the plain tool has no standard input" {
  ENVEXEC_CALLER_NAME=alice run "$W/hps-bootstrap" ips-status bsl-001
  [ "$status" -eq 0 ]
  [[ "$output" == *"caller=alice"* ]]
  [[ "$output" == *"stdin=[]"* ]]
  grep -q 'ips-admin.*run tool=hps-bootstrap args=ips-status bsl-001 caller=alice' "$TEST_DIR/syslog"
  grep -q 'ips-admin.*end tool=hps-bootstrap exit=0 caller=alice' "$TEST_DIR/syslog"
  ENVEXEC_CALLER_NAME='a b;c' run "$W/hps-bootstrap" ips-status bsl-001
  [[ "$output" == *"caller=unset"* ]]
  ENVEXEC_CALLER_NAME=bob run bash -c "printf 'x' | '$W/hps-bootstrap-ips-op-input' bsl-001 hps-workload-define w1"
  [[ "$output" == *"caller=bob"* ]]
  grep -q 'ips-admin.*run tool=hps-bootstrap-ips-op-input args=bsl-001 --input hps-workload-define w1 caller=bob' "$TEST_DIR/syslog"
  run "$W/hps-bootstrap" ips-standdown
  grep -q 'ips-admin.*refused tool=hps-bootstrap' "$TEST_DIR/syslog"
}

@test "the auth hook lets a full operator run hps-bootstrap and its input tool, and a tenant credential neither" {
  run treq "$FULL" hps-bootstrap '["ips-status","bsl-001"]'
  [ "$status" -eq 0 ]
  run treq "$FULL" hps-bootstrap-ips-op-input '["bsl-001","hps-workload-define","w1"]'
  [ "$status" -eq 0 ]
  run treq "$TENT" hps-bootstrap '["acme","ips-status"]'
  [ "$status" -eq 3 ]
  run treq "$TENT" hps-bootstrap-ips-op-input '["acme","hps-workload-define"]'
  [ "$status" -eq 3 ]
}
