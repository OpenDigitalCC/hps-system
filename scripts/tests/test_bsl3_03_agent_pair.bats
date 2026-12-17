#!/usr/bin/env bats
#
# bootstrap/scripts/bootstrap-agent (hps-agent-pair.service): the agent of the bootstrap image is paired at the RAM boot for
# deployment and started on a deployed host. Fake systemctl, curl, mountpoint and agent-setup; the kernel line, the agent's
# directory and hps-persist are files of the test.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/bsl3-03.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  S="$ROOT/bootstrap/scripts/bootstrap-agent"
  export CALLS="$TEST_DIR/calls"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/fakebin" "$TEST_DIR/etc" "$TEST_DIR/persist"
  export HPS_AGENT_ETC="$TEST_DIR/etc"
  export HPS_CMDLINE="$TEST_DIR/cmdline"
  export HPS_PERSIST_MNT="$TEST_DIR/persist"
  export HPS_AGENT_SETUP="$TEST_DIR/fakebin/agent-setup"
  export HPS_AGENT_DISPATCHERS="$TEST_DIR/var/ctrl-exec-dispatchers"
  export HPS_CURL_ATTEMPTS=2 HPS_CURL_WAIT=0
  # no retry of a refusal unless a test asks for it
  export HPS_PAIR_RETRY_SECONDS=0 HPS_PAIR_RETRY_PAUSE=0
  cat > "$TEST_DIR/fakebin/systemctl" <<'F'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
exit "${FAKE_SYSTEMCTL_RC:-0}"
F
  cat > "$TEST_DIR/fakebin/curl" <<'F'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
[[ -z "${FAKE_NAME:-}" ]] && exit 22
printf '%s' "$FAKE_NAME"
F
  cat > "$TEST_DIR/fakebin/mountpoint" <<'F'
#!/usr/bin/env bash
[[ -n "${FAKE_PERSIST_MOUNTED:-}" ]]
F
  cat > "$TEST_DIR/fakebin/agent-setup" <<'F'
#!/usr/bin/env bash
echo "agent-setup $*" >> "$CALLS"
[[ "${FAKE_SETUP_RC:-0}" == 0 ]] || exit "$FAKE_SETUP_RC"
mkdir -p "$HPS_AGENT_ETC"
echo CERT > "$HPS_AGENT_ETC/agent.crt"; echo KEY > "$HPS_AGENT_ETC/agent.key"; echo CA > "$HPS_AGENT_ETC/ca.crt"
mkdir -p "$(dirname "$HPS_AGENT_DISPATCHERS")"; echo SERIALS > "$HPS_AGENT_DISPATCHERS"
F
  chmod +x "$TEST_DIR"/fakebin/*
  export PATH="$TEST_DIR/fakebin:$PATH"
  printf 'BOOT_IMAGE=/vmlinuz boot=live fetch=http://10.0.0.1/bootstrap/aaaaaaaaaaaa/rootfs.squashfs ip=dhcp console=ttyS0,115200n8 hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91 hps.domain=lab.hps\n' > "$HPS_CMDLINE"
}

teardown() { rm -rf "$TEST_DIR"; }

@test "RAM boot for deployment, no certificate: the registered name is asked of the boot server and pairing is requested under its FQDN" {
  FAKE_NAME=bsl-001 run bash "$S"
  [ "$status" -eq 0 ]
  grep -q 'curl .*http://10.0.0.1/cgi-bin/boot_manager.sh?cmd=host_variable&name=HOSTNAME' "$CALLS"
  grep -qx 'agent-setup --pair-only --ips 10.0.0.1 --mac 52:54:00:aa:bb:91 --name bsl-001.lab.hps' "$CALLS"
  [[ "$output" == *"hps-onboard pair-open bsl-001"* ]]
}

@test "the boot server gives no name: hps-<mac without colons> under the domain of the kernel line" {
  run bash "$S"
  [ "$status" -eq 0 ]
  grep -qx 'agent-setup --pair-only --ips 10.0.0.1 --mac 52:54:00:aa:bb:91 --name hps-525400aabb91.lab.hps' "$CALLS"
}

@test "a refusal by the boot server (agent-setup exit 3) is exit 3, so that the unit does not retry; a failure is passed on" {
  FAKE_NAME=bsl-001 FAKE_SETUP_RC=3 run bash "$S"
  [ "$status" -eq 3 ]
  FAKE_NAME=bsl-001 FAKE_SETUP_RC=1 run bash "$S"
  [ "$status" -eq 1 ]
  ! grep -q '^systemctl' "$CALLS"
}

@test "a refusal is asked again after a pause (the operator opens a window after the host is up) and the third ask pairs" {
  cat > "$TEST_DIR/fakebin/agent-setup" <<'F'
#!/usr/bin/env bash
echo "agent-setup $*" >> "$CALLS"
if [[ $(grep -c '^agent-setup' "$CALLS") -lt 3 ]]; then exit 3; fi
mkdir -p "$HPS_AGENT_ETC"
echo CERT > "$HPS_AGENT_ETC/agent.crt"; echo KEY > "$HPS_AGENT_ETC/agent.key"; echo CA > "$HPS_AGENT_ETC/ca.crt"
F
  HPS_PAIR_RETRY_SECONDS=60 HPS_PAIR_RETRY_PAUSE=0 FAKE_NAME=bsl-001 run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^agent-setup' "$CALLS")" -eq 3 ]
  [[ "$output" == *"refused the pairing"*"asking again in 0s"* ]]
}

@test "a refusal that outlasts the bound ends with exit 3 and says what to do; a plain failure is not asked again" {
  HPS_PAIR_RETRY_SECONDS=1 HPS_PAIR_RETRY_PAUSE=1 FAKE_NAME=bsl-001 FAKE_SETUP_RC=3 run bash "$S"
  [ "$status" -eq 3 ]
  [[ "$output" == *"still refuses the pairing"*"hps-onboard pair-open bsl-001"* ]]
  : > "$CALLS"
  HPS_PAIR_RETRY_SECONDS=60 HPS_PAIR_RETRY_PAUSE=0 FAKE_NAME=bsl-001 FAKE_SETUP_RC=1 run bash "$S"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^agent-setup' "$CALLS")" -eq 1 ]
}

@test "paired at the RAM boot: a copy of the certificate goes to hps-persist when that is mounted, and not when it is not" {
  FAKE_NAME=bsl-001 run bash "$S"
  [ ! -e "$TEST_DIR/persist/ctrl-exec-agent" ]
  rm -f "$HPS_AGENT_ETC"/agent.*  "$HPS_AGENT_ETC/ca.crt"
  FAKE_PERSIST_MOUNTED=1 FAKE_NAME=bsl-001 run bash "$S"
  [ -s "$TEST_DIR/persist/ctrl-exec-agent/agent.crt" ]
  [ -s "$TEST_DIR/persist/ctrl-exec-agent/agent.key" ]
  [ "$(stat -c %a "$TEST_DIR/persist/ctrl-exec-agent/agent.key")" = 640 ]
}

@test "a certificate: the agent is enabled and started and nobody is asked" {
  echo CERT > "$HPS_AGENT_ETC/agent.crt"
  run bash "$S"
  [ "$status" -eq 0 ]
  grep -qx 'systemctl enable ctrl-exec-agent.service' "$CALLS"
  grep -qx 'systemctl restart ctrl-exec-agent.service' "$CALLS"
  ! grep -q 'agent-setup\|^curl' "$CALLS"
}

@test "a disk boot: no certificate in /etc, one on hps-persist: it is put back and the agent started, no pairing, one console line says so" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo CERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo KEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo CA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  # the test machine's own groups are not the test's: a machine that has the agent installed has the group, and a test user cannot chgrp to it
  printf '#!/usr/bin/env bash\nexit 2\n' > "$TEST_DIR/fakebin/getent"
  chmod +x "$TEST_DIR/fakebin/getent"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_AGENT_ETC/agent.crt")" = CERT ]
  [ "$(cat "$HPS_AGENT_ETC/agent.key")" = KEY ]
  grep -qx 'systemctl restart ctrl-exec-agent.service' "$CALLS"
  ! grep -q 'agent-setup\|^curl' "$CALLS"
}

@test "a certificate put back from hps-persist is given to the agent's group (the agent runs as its own user and cannot read root:root files)" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo CERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo KEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo CA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "group ctrl-exec-agent" ]]\n' > "$TEST_DIR/fakebin/getent"
  printf '#!/usr/bin/env bash\necho "chgrp $*" >> "$CALLS"\n' > "$TEST_DIR/fakebin/chgrp"
  chmod +x "$TEST_DIR/fakebin/getent" "$TEST_DIR/fakebin/chgrp"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  grep -qx "chgrp ctrl-exec-agent -- $HPS_AGENT_ETC/agent.key" "$CALLS"
  grep -qx "chgrp ctrl-exec-agent -- $HPS_AGENT_ETC/agent.crt" "$CALLS"
  grep -qx "chgrp ctrl-exec-agent -- $HPS_AGENT_ETC/ca.crt" "$CALLS"
  [ "$(stat -c %a "$HPS_AGENT_ETC/agent.key")" = 640 ]
}

@test "a host without the agent's group (the agent is not installed as a package) puts the certificate back with no chgrp" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo CERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo KEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo CA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  printf '#!/usr/bin/env bash\nexit 2\n' > "$TEST_DIR/fakebin/getent"
  printf '#!/usr/bin/env bash\necho "chgrp $*" >> "$CALLS"\n' > "$TEST_DIR/fakebin/chgrp"
  chmod +x "$TEST_DIR/fakebin/getent" "$TEST_DIR/fakebin/chgrp"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  ! grep -q '^chgrp' "$CALLS"
}

@test "no certificate and no hps.ips and hps.mac on the kernel line: nothing is done, and it says so" {
  printf 'BOOT_IMAGE=/vmlinuz root=live:LABEL=x\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"neither the RAM boot from the boot server nor a disk boot"* ]]
  [ ! -s "$CALLS" ]
}

@test "no secret is asked of the kernel line or printed: the output holds no key material" {
  FAKE_NAME=bsl-001 run bash "$S"
  [[ "$output" != *KEY* && "$output" != *CERT* ]]
}

@test "the wiring: the unit runs bootstrap-agent, is started by the bundle's init, the scripts are carried, deploy copies the certificate, the boot line has the domain" {
  U="$ROOT/bootstrap/units/hps-agent-pair.service"
  grep -qx 'ExecStart=/usr/local/sbin/bootstrap-agent' "$U"
  grep -qx 'WantedBy=multi-user.target' "$U"
  grep -qx 'RestartPreventExitStatus=3' "$U"
  ! grep -q 'hps-agent-pair' "$ROOT/bootstrap-image/units"
  grep -q 'systemctl start --no-block hps-agent-pair.service' "$ROOT/bootstrap/init"
  [ -f "$ROOT/bootstrap/scripts/bootstrap-agent" ] && [ -f "$ROOT/bootstrap/scripts/agent-setup" ]
  grep -q 'hps.domain' "$ROOT/lib/functions.d/debian-boot-functions.sh"
  grep -q 'MNT/ctrl-exec-agent' "$ROOT/bootstrap/scripts/bootstrap-deploy"
  grep -q -- '--pair-only' "$ROOT/bootstrap/scripts/agent-setup"
}

@test "a RAM boot from the boot server with a certificate kept on hps-persist: a fresh pairing is requested, the kept certificate is not put back, the kept copy is replaced" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo OLDCERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo OLDKEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo OLDCA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  FAKE_PERSIST_MOUNTED=1 FAKE_NAME=bsl-001 run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RAM boot from the boot server: requesting pairing"* ]]
  [[ "$output" != *"certificate put back"* ]]
  grep -qx 'agent-setup --pair-only --ips 10.0.0.1 --mac 52:54:00:aa:bb:91 --name bsl-001.lab.hps' "$CALLS"
  [ "$(cat "$HPS_AGENT_ETC/agent.crt")" = CERT ]
  [ "$(cat "$TEST_DIR/persist/ctrl-exec-agent/agent.crt")" = CERT ]
  [ "$(cat "$TEST_DIR/persist/ctrl-exec-agent/agent.key")" = KEY ]
}

@test "a RAM boot: the unit run again after this boot paired does not pair a second time" {
  echo CERT > "$HPS_AGENT_ETC/agent.crt"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RAM boot from the boot server: this boot has paired already"* ]]
  ! grep -q 'agent-setup' "$CALLS"
}

@test "a disk boot with a kept certificate asks nobody and says so; with none anywhere it starts nothing and names the way to re-pair" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo CERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo KEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo CA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  printf '#!/usr/bin/env bash\nexit 2\n' > "$TEST_DIR/fakebin/getent"
  chmod +x "$TEST_DIR/fakebin/getent"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk boot: certificate put back from $TEST_DIR/persist"* ]]
  ! grep -q 'agent-setup\|^curl' "$CALLS"
  rm -f "$HPS_AGENT_ETC"/agent.* "$HPS_AGENT_ETC"/ca.crt "$TEST_DIR"/persist/ctrl-exec-agent/*
  : > "$CALLS"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"disk boot: no certificate"* && "$output" == *"hps-onboard deploy-boot"* ]]
  ! grep -q 'systemctl\|agent-setup' "$CALLS"
}

@test "the trusted-dispatcher map is kept with the certificate and put back with it: without it the agent answers every call 'serial mismatch'" {
  FAKE_PERSIST_MOUNTED=1 FAKE_NAME=bsl-001 run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_DIR/persist/ctrl-exec-agent/ctrl-exec-dispatchers")" = SERIALS ]
  # a disk boot: the root is fresh, the map is gone; certificate and map come back from hps-persist
  rm -f "$HPS_AGENT_ETC"/agent.* "$HPS_AGENT_ETC"/ca.crt "$HPS_AGENT_DISPATCHERS"
  printf '#!/usr/bin/env bash\nexit 2\n' > "$TEST_DIR/fakebin/getent"
  chmod +x "$TEST_DIR/fakebin/getent"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept hps.ips=10.0.0.1 hps.mac=52:54:00:aa:bb:91\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [ "$(cat "$HPS_AGENT_DISPATCHERS")" = SERIALS ]
  [[ "$output" == *"trusted-dispatcher map is put back"* ]]
}

@test "a kept certificate with no kept map says so and names the way to re-pair" {
  mkdir -p "$TEST_DIR/persist/ctrl-exec-agent"
  echo CERT > "$TEST_DIR/persist/ctrl-exec-agent/agent.crt"; echo KEY > "$TEST_DIR/persist/ctrl-exec-agent/agent.key"; echo CA > "$TEST_DIR/persist/ctrl-exec-agent/ca.crt"
  printf '#!/usr/bin/env bash\nexit 2\n' > "$TEST_DIR/fakebin/getent"
  chmod +x "$TEST_DIR/fakebin/getent"
  printf 'BOOT_IMAGE=/vmlinuz boot=live hps.bundle=kept\n' > "$HPS_CMDLINE"
  run bash "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no trusted-dispatcher map is kept"* && "$output" == *"hps-onboard deploy-boot"* ]]
  [ ! -e "$HPS_AGENT_DISPATCHERS" ]
}
