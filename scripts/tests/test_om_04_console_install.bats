#!/usr/bin/env bats
#
# The HPS Console TUI in the boot server container: the start-time install step (operator-menu/bin/hps-console-install),
# hps-console, the web program (hps-console-web-start and the supervisor program text) and the web login password
# file. The container's tools (ccfe-build, useradd, getent, visudo, chpasswd) are stubs that record what they were
# given, and the install goes into a directory (HPS_CONSOLE_ROOT); nothing is installed on this machine.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  OPBIN="$ROOT/operator-menu/bin"
  T="$BATS_TEST_TMPDIR"
  mkdir -p "$T/bin" "$T/base" "$T/root"
  stub ccfe-build 'printf "%s\n" "$*" >> "'"$T"'/ccfe-build.log"'
  stub useradd 'printf "%s\n" "$*" >> "'"$T"'/useradd.log"; : > "'"$T"'/user.made"'
  stub getent '[ -e "'"$T"'/user.made" ]'
  stub visudo 'exit 0'
  stub chpasswd 'cat >> "'"$T"'/chpasswd.in"'
  export PATH="$T/bin:$PATH"
  export HPS_BASE="$T/base"
  export HPS_SYSTEM_BASE="$ROOT"
  export HPS_CONSOLE_ROOT="$T/root"
  unset HPS_CONFIG_BASE HPS_CONSOLE_ACCOUNT HPS_CONSOLE_WEB HPS_CONSOLE_WEB_LISTEN HPS_CONSOLE_WEB_USER HPS_CONSOLE_CCFE_BUILD
}

stub() {
  printf '#!/bin/bash\n%s\n' "$2" > "$T/bin/$1"
  chmod 0755 "$T/bin/$1"
}

pw() { sed -n 's/^password = //p' "$T/base/console-web-password"; }

@test "the programs are executable and compile" {
  for f in hps-menu-local hps-menu-newcluster hps-menu-hosts hps-menu-manage; do
    [ -x "$OPBIN/$f" ]
    head -n 1 "$OPBIN/$f" | grep -q perl
    run perl -c "$OPBIN/$f"
    [ "$status" -eq 0 ]
  done
  for f in hps-console hps-console-install hps-console-web-start; do
    [ -x "$OPBIN/$f" ]
    head -n 1 "$OPBIN/$f" | grep -q bash
    run bash -n "$OPBIN/$f"
    [ "$status" -eq 0 ]
  done
  [ -x "$ROOT/scripts/cluster-start-services.sh" ]
  run bash -n "$ROOT/scripts/cluster-start-services.sh"
  [ "$status" -eq 0 ]
}

@test "install: without ccfe in the image one line is logged and nothing is installed" {
  HPS_CONSOLE_CCFE_BUILD=no-such-ccfe-build run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" == "[hps-console-install] ccfe is not in this image: "* ]]
  [ -z "$(ls -A "$T/root")" ]
  [ ! -e "$T/base/console-web-password" ]
}

@test "install: the helpers, the menu's cluster, the instance, the account, the sudo line and the PAM service" {
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  local f
  for f in hps-menu-op hps-menu-pick hps-menu-settings hps-menu-newcluster hps-menu-hosts hps-menu-manage hps-console; do
    [ -x "$T/root/usr/local/bin/$f" ]
    cmp "$OPBIN/$f" "$T/root/usr/local/bin/$f"
  done
  [ -x "$T/root/usr/local/sbin/hps-menu-local" ]
  cmp "$OPBIN/hps-menu-local" "$T/root/usr/local/sbin/hps-menu-local"
  [ "$(cat "$T/root/etc/hps-menu/cluster.conf" | grep -v '^#')" = $'HPS_MENU_OP = local\nHPS_MENU_HPS_BASE = '"$T/base" ]
  [ "$(cat "$T/ccfe-build.log")" = "install-instance hps --from $ROOT/operator-menu/hps --conf $ROOT/operator-menu/hps/hps.conf --system" ]
  [ "$(cat "$T/useradd.log")" = "-m -s /usr/sbin/nologin -c HPS Console web login hpsconsole" ]
  [ "$(grep -v '^#' "$T/root/etc/sudoers.d/hps-console")" = "hpsconsole ALL=(root) NOPASSWD: /usr/local/sbin/hps-menu-local" ]
  [ "$(stat -c %a "$T/root/etc/sudoers.d/hps-console")" = "440" ]
  grep -q '^auth    required pam_unix.so' "$T/root/etc/pam.d/ccfe-web"
}

@test "install: a second run changes nothing" {
  "$OPBIN/hps-console-install" > /dev/null
  cksum "$T/base/console-web-password" > "$T/sum1"
  ( cd "$T/root" && find . -type f -exec cksum {} + | sort ) > "$T/tree1"
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(0 change(s))"* ]]
  ( cd "$T/root" && find . -type f -exec cksum {} + | sort ) > "$T/tree2"
  cmp "$T/tree1" "$T/tree2"
  cksum "$T/base/console-web-password" > "$T/sum2"
  cmp "$T/sum1" "$T/sum2"
  [ "$(wc -l < "$T/useradd.log")" -eq 1 ]
}

@test "install: a code carry updates the menus at the next start" {
  "$OPBIN/hps-console-install" > /dev/null
  printf '# changed\n' >> "$T/root/usr/local/bin/hps-menu-op"
  run "$OPBIN/hps-console-install"
  [[ "$output" == *"(1 change(s))"* ]]
  cmp "$OPBIN/hps-menu-op" "$T/root/usr/local/bin/hps-menu-op"
}

@test "the password: shown once in a file, its hash in the state, set from the hash at every start, never in the log" {
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [ -f "$T/base/console-web-password" ]
  [ "$(stat -c %a "$T/base/console-web-password")" = "600" ]
  local first hash
  first="$(pw)"
  [ "${#first}" -ge 20 ]
  [[ "$output" != *"$first"* ]]
  [[ "$output" == *"console-web-password"* ]]
  # the verifier is in the replicated state: a hash, mode 0600, never the password
  [ "$(stat -c %a "$T/base/hps-config/console-web.hash")" = "600" ]
  ! grep -qF "$first" "$T/base/hps-config/console-web.hash"
  hash="$(sed -n 's/^hash = //p' "$T/base/hps-config/console-web.hash")"
  [[ "$hash" == '$6$'* ]]
  [ "$(cat "$T/base/hps-config/GENERATION")" = "1" ]
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  ! grep -rqF "$first" "$T/base/hps-config"
  # a second start: nothing is written to the state, the account is given the same hash again
  rm "$T/chpasswd.in"
  chmod 0644 "$T/base/console-web-password"
  run "$OPBIN/hps-console-install"
  [[ "$output" != *"$first"* ]]
  [ "$(pw)" = "$first" ]
  [ "$(stat -c %a "$T/base/console-web-password")" = "600" ]
  [ "$(cat "$T/base/hps-config/GENERATION")" = "1" ]
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  # a new container from the same image has no account: it is made again with the hash of the state
  rm "$T/user.made" "$T/chpasswd.in"
  "$OPBIN/hps-console-install" > /dev/null
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  [ "$(wc -l < "$T/useradd.log")" -eq 2 ]
}

@test "the password follows the boot server: an instance on a copy of the state gives the account the same hash" {
  "$OPBIN/hps-console-install" > /dev/null
  local hash
  hash="$(sed -n 's/^hash = //p' "$T/base/hps-config/console-web.hash")"
  # the new host has the replicated state and no volume file: it makes no new password and does not show one
  mkdir -p "$T/base2"
  cp -a "$T/base/hps-config" "$T/base2/hps-config"
  rm "$T/chpasswd.in"
  HPS_BASE="$T/base2" run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [ ! -e "$T/base2/console-web-password" ]
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  [ "$(cat "$T/base2/hps-config/GENERATION")" = "1" ]
}

@test "the password migrates: an old plain file is hashed into the state once and kept" {
  printf 'user = hpsconsole\npassword = fake-old-password-for-test\n' > "$T/base/console-web-password"
  chmod 0600 "$T/base/console-web-password"
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [[ "$output" == *"now stored as a hash"* ]]
  [[ "$output" != *"fake-old-password-for-test"* ]]
  [ "$(pw)" = "fake-old-password-for-test" ]
  local hash
  hash="$(sed -n 's/^hash = //p' "$T/base/hps-config/console-web.hash")"
  [[ "$hash" == '$6$'* ]]
  # the hash is of that password
  [ "$(perl -e 'print crypt("fake-old-password-for-test", $ARGV[0])' "$hash")" = "$hash" ]
  ! grep -rqF "fake-old-password-for-test" "$T/base/hps-config"
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  [ "$(cat "$T/base/hps-config/GENERATION")" = "1" ]
  # idempotent
  run "$OPBIN/hps-console-install"
  [[ "$output" == *"(0 change(s))"* ]]
  [ "$(cat "$T/base/hps-config/GENERATION")" = "1" ]
}

@test "the password while the state is frozen: nothing is written to the state; an old password stays in force" {
  mkdir -p "$T/base/hps-config"
  printf 'since=1\nby=test\nreason=test\n' > "$T/base/hps-config/FREEZE"
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [ ! -e "$T/base/hps-config/console-web.hash" ]
  [ ! -e "$T/base/console-web-password" ]
  [[ "$output" == *"frozen"* ]]
  printf 'user = hpsconsole\npassword = fake-old-password-for-test\n' > "$T/base/console-web-password"
  run "$OPBIN/hps-console-install"
  [ ! -e "$T/base/hps-config/console-web.hash" ]
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:fake-old-password-for-test" ]
}

@test "the password is random: two first starts give two passwords" {
  "$OPBIN/hps-console-install" > /dev/null
  local a
  a="$(pw)"
  rm "$T/base/console-web-password" "$T/base/hps-config/console-web.hash"
  "$OPBIN/hps-console-install" > /dev/null
  [ "$(pw)" != "$a" ]
}

@test "hps-console-password reset: a new password once on stdout, its hash in the state, the old file removed, refused while frozen" {
  "$OPBIN/hps-console-install" > /dev/null
  local first
  first="$(pw)"
  rm "$T/chpasswd.in"
  run --separate-stderr "$ROOT/bin/hps-console-password" reset
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "user = hpsconsole" ]
  local new="${lines[1]#password = }"
  [ "${#new}" -ge 20 ]
  [ "$new" != "$first" ]
  [[ "$stderr" != *"$new"* ]]
  [ ! -e "$T/base/console-web-password" ]
  local hash
  hash="$(sed -n 's/^hash = //p' "$T/base/hps-config/console-web.hash")"
  [ "$(perl -e 'print crypt($ARGV[1], $ARGV[0])' "$hash" "$new")" = "$hash" ]
  ! grep -rqF "$new" "$T/base/hps-config"
  [ "$(cat "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  [ "$(cat "$T/base/hps-config/GENERATION")" = "2" ]
  # a start after the reset keeps that password
  "$OPBIN/hps-console-install" > /dev/null
  [ ! -e "$T/base/console-web-password" ]
  [ "$(tail -n 1 "$T/chpasswd.in")" = "hpsconsole:$hash" ]
  # frozen: refused, exit 2, the state as it was
  printf 'since=1\nby=test\n' > "$T/base/hps-config/FREEZE"
  cp "$T/base/hps-config/console-web.hash" "$T/hash.before"
  run --separate-stderr "$ROOT/bin/hps-console-password" reset
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"the state is frozen"* ]]
  cmp "$T/base/hps-config/console-web.hash" "$T/hash.before"
}

@test "hps-console-password: only reset and apply, no argument" {
  run "$ROOT/bin/hps-console-password"
  [ "$status" -eq 2 ]
  run "$ROOT/bin/hps-console-password" reset now
  [ "$status" -eq 2 ]
  run "$ROOT/bin/hps-console-password" show
  [ "$status" -eq 2 ]
}

@test "the verb hps-console-password-reset: a wrapper, confidential, no argument, closed while frozen" {
  source "$ROOT/lib/functions.d/ips-admin-functions.sh"
  [[ " ${IPS_ADMIN_SCRIPTS[*]} " == *" hps-console-password-reset "* ]]
  [[ " ${IPS_ADMIN_CONFIDENTIAL_SCRIPTS[*]} " == *" hps-console-password-reset "* ]]
  [[ " ${IPS_ADMIN_RAW_SCRIPTS[*]} " != *" hps-console-password-reset "* ]]
  [ -x "$ROOT/ips-admin/hps-console-password-reset" ]
  grep -qxF 'exec "${0%/*}/ips-admin-exec" hps-console-password-reset "$@"' "$ROOT/ips-admin/hps-console-password-reset"
  run "$ROOT/ips-admin/ips-admin-exec" hps-console-password-reset x
  [ "$status" -eq 2 ]
  [[ "$output" == *"takes no argument"* ]]
  # while frozen the gate refuses it before anything runs (it is in no frozen_open list)
  mkdir -p "$T/base/hps-config"
  : > "$T/base/hps-config/FREEZE"
  run "$ROOT/ips-admin/ips-admin-exec" hps-console-password-reset
  [ "$status" -eq 2 ]
  [[ "$output" == *"frozen"* ]]
  [ ! -e "$T/base/hps-config/console-web.hash" ]
}

@test "HPS_CONSOLE_WEB=off: the menu is installed, and no account, no sudo line, no password file" {
  HPS_CONSOLE_WEB=off run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [[ "$output" == *"HPS_CONSOLE_WEB=off"* ]]
  [ -x "$T/root/usr/local/bin/hps-console" ]
  [ ! -e "$T/base/console-web-password" ]
  [ ! -e "$T/useradd.log" ]
  [ ! -e "$T/root/etc/sudoers.d/hps-console" ]
}

@test "a sudoers line that does not pass visudo is not installed" {
  stub visudo 'exit 1'
  run "$OPBIN/hps-console-install"
  [ "$status" -eq 0 ]
  [ ! -e "$T/root/etc/sudoers.d/hps-console" ]
  [[ "$output" == *"did not pass visudo"* ]]
}

# --- hps-console ---

console_fake() {
  stub hps 'printf "%s\n" "TERM=$TERM" "ARGS=$*" > "'"$T"'/hps.out"'
}

@test "hps-console starts the instance hps on the terminal, with the menu named" {
  console_fake
  TERM=xterm script -qec "$OPBIN/hps-console hps-manage" /dev/null > /dev/null
  [ "$(cat "$T/hps.out")" = $'TERM=xterm\nARGS=hps-manage' ]
}

@test "hps-console: a terminal curses cannot use becomes vt100, for a serial line" {
  console_fake
  TERM=dumb script -qec "$OPBIN/hps-console" /dev/null > /dev/null
  [ "$(sed -n 1p "$T/hps.out")" = "TERM=vt100" ]
  TERM=unknown script -qec "$OPBIN/hps-console" /dev/null > /dev/null
  [ "$(sed -n 1p "$T/hps.out")" = "TERM=vt100" ]
}

@test "hps-console without a terminal says how to start it, and does not start the menu" {
  console_fake
  run -2 --separate-stderr "$OPBIN/hps-console" < /dev/null
  [[ "$stderr" == *"docker exec -it NAME hps-console"* ]]
  [ ! -e "$T/hps.out" ]
}

@test "hps-console with no instance installed says so" {
  HPS_CONSOLE_INSTANCE=no-such-instance script -qec "$OPBIN/hps-console" "$T/typescript" > /dev/null || true
  grep -q "is not installed" "$T/typescript"
}

# --- the web program ---

@test "hps-console-web-start: ccfe-web for the instance hps, root-started, PAM, the one account, all addresses on 8017" {
  run "$OPBIN/hps-console-web-start" --print
  [ "$status" -eq 0 ]
  [ "$output" = "ccfe-web --auth pam --users hpsconsole --listen 0.0.0.0:8017 hps" ]
}

@test "hps-console-web-start: the address and port come from HPS_CONSOLE_WEB_LISTEN; a bad value is said and the default used" {
  HPS_CONSOLE_WEB_LISTEN=192.0.2.10:9443 run "$OPBIN/hps-console-web-start" --print
  [ "$output" = "ccfe-web --auth pam --users hpsconsole --listen 192.0.2.10:9443 hps" ]
  HPS_CONSOLE_WEB_LISTEN='0.0.0.0:80;id' run --separate-stderr "$OPBIN/hps-console-web-start" --print
  [ "$output" = "ccfe-web --auth pam --users hpsconsole --listen 0.0.0.0:8017 hps" ]
  [[ "$stderr" == *"not ADDRESS:PORT"* ]]
  HPS_CONSOLE_WEB_USER='root;id' run -2 --separate-stderr "$OPBIN/hps-console-web-start" --print
  [[ "$stderr" == *"not an account name"* ]]
}

@test "hps-console-web-start execs ccfe-web with its own home under the volume" {
  stub ccfe-web 'printf "%s\n" "HOME=$HOME" "ARGS=$*" > "'"$T"'/web.out"'
  run "$OPBIN/hps-console-web-start"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/web.out")" = $'HOME='"$T"$'/base/console-web\nARGS=--auth pam --users hpsconsole --listen 0.0.0.0:8017 hps' ]
  [ "$(stat -c %a "$T/base/console-web")" = "700" ]
  # with the instance installed, ccfe-web is given its full path (it looks for a bare name beside itself)
  stub hps 'exit 0'
  run "$OPBIN/hps-console-web-start"
  [ "$(sed -n 2p "$T/web.out")" = "ARGS=--auth pam --users hpsconsole --listen 0.0.0.0:8017 $T/bin/hps" ]
}

supervisor_block() {
  # the program text, from the real function with the product's two helpers stubbed
  /bin/bash -c '
    hps_log() { echo "[$1] ${*:2}" >> "'"$T"'/sup.log"; }
    hps_get_config() { echo "'"$T"'/supervisord.conf"; }
    export HPS_LOG="'"$T"'/log" HPS_SYSTEM_BASE="'"$ROOT"'" HPS_CONFIG_BASE=/c
    source "'"$ROOT"'/lib/functions.d/configure-supervisor.sh"
    supervisor_configure_console_web
  '
}

@test "the supervisor program: written once, in the unconfigured and the configured state alike, with its text" {
  stub ccfe-web 'exit 0'
  printf '[supervisord]\nnodaemon=true\n' > "$T/supervisord.conf"
  supervisor_block
  supervisor_block
  [ "$(grep -c '^\[program:hps-console-web\]' "$T/supervisord.conf")" -eq 1 ]
  grep -q "^command=$ROOT/operator-menu/bin/hps-console-web-start\$" "$T/supervisord.conf"
  grep -q '^user=root$' "$T/supervisord.conf"
  grep -q '^autostart=true$' "$T/supervisord.conf"
  grep -q '^autorestart=true$' "$T/supervisord.conf"
  grep -q "^stdout_logfile=$T/log/supervisor/hps-console-web.log\$" "$T/supervisord.conf"
  grep -q '^redirect_stderr=true$' "$T/supervisord.conf"
}

@test "the supervisor program: HPS_CONSOLE_WEB=off writes none" {
  stub ccfe-web 'exit 0'
  printf '[supervisord]\nnodaemon=true\n' > "$T/supervisord.conf"
  HPS_CONSOLE_WEB=off supervisor_block
  ! grep -q 'hps-console-web' "$T/supervisord.conf"
  grep -q 'HPS_CONSOLE_WEB=off' "$T/sup.log"
}

@test "the supervisor program: no ccfe-web in the image, one line and no program" {
  printf '[supervisord]\nnodaemon=true\n' > "$T/supervisord.conf"
  mkdir "$T/emptybin"
  PATH="$T/emptybin:/usr/sbin" supervisor_block
  ! grep -q 'hps-console-web' "$T/supervisord.conf"
  [ "$(grep -c 'ccfe-web is not in this image' "$T/sup.log")" -eq 1 ]
}

@test "the unconfigured branch of run-hps.sh writes the core configuration and the web program, and starts no cluster service" {
  run grep -n -A12 'No cluster configured - services will not be started' "$ROOT/scripts/run-hps.sh"
  [[ "$output" == *"supervisor_configure_core_config"* ]]
  [[ "$output" == *"supervisor_configure_console_web"* ]]
  [[ "$output" != *"supervisor_configure_core_services"* ]]
  grep -q 'operator-menu/bin/hps-console-install' "$ROOT/scripts/run-hps.sh"
  grep -q 'supervisor_configure_console_web' "$ROOT/lib/functions.d/supervisor-functions.sh"
}
