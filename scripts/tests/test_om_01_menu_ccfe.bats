#!/usr/bin/env bats
#
# The ccfe tree of the HPS operator menu (operator-menu/hps, installed as the ccfe instance "hps"): every menu and
# form passes `ccfe -k -W`, the tree installs as a test instance, the three top entries are there, and no action
# goes through a shell. These tests need ccfe 3.2 (the Debian package ccfe); a machine without it skips them with
# that message, the files are then checked by whoever has it.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TREE="$ROOT/operator-menu/hps"
  command -v ccfe > /dev/null || skip "ccfe is not installed (package ccfe 3.2): the menu and form files are not checked here"
}

objects() {
  local f b
  for f in "$TREE"/*.menu; do
    b=${f##*/}
    echo "${b%.menu}"
  done
  for f in "$TREE"/hps.d/*.form; do
    b=${f##*/}
    echo "hps.d/${b%.form}"
  done
}

@test "the tree holds the menus and forms the menu names" {
  run objects
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -ge 30 ]
  [[ "$output" == *"hps-settings"* ]]
  [[ "$output" == *"hps.d/settings-more-apply"* ]]
  [ -d "$TREE/hps.menu" ]
  [ -f "$TREE/hps.menu/definition" ]
  [ -f "$TREE/hps.conf" ]
}

@test "every menu and form passes ccfe -k -W" {
  local o bad=0
  for o in $(objects); do
    ccfe -W -l "$TREE" -k "$o" > /dev/null 2>&1 || {
      echo "ccfe -k -W failed for $o" >&2
      ccfe -W -l "$TREE" -k "$o" >&2 || true
      bad=1
    }
  done
  [ "$bad" -eq 0 ]
}

@test "every item and form a menu opens exists" {
  local f target
  for f in "$TREE"/*.menu/*.item; do
    target=$(sed -n 's/^  action *= *\(menu\|form\):\(.*\)$/\1 \2/p' "$f")
    case "$target" in
      menu\ *) [ -d "$TREE/${target#menu }.menu" ] ;;
      form\ *) [ -f "$TREE/${target#form }.form" ] ;;
      *) grep -q '^  action *= *run(argv' "$f" ;;
    esac
  done
}

@test "the top menu has the entries: New cluster, Define and launch a cluster, Cluster settings, Manage and status, after Machines waiting for you" {
  run grep -h '^  descr' "$TREE"/hps.menu/*.item
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "  descr  = Machines waiting for you" ]
  [ "${lines[1]}" = "  descr  = New cluster" ]
  [ "${lines[2]}" = "  descr  = Define and launch a cluster" ]
  [ "${lines[3]}" = "  descr  = Cluster settings" ]
  [ "${lines[4]}" = "  descr  = Manage and status" ]
  [ "${#lines[@]}" -eq 5 ]
}

@test "New cluster opens its state, the five forms (check, create, save, check a file, create from a file), the launch from a file, the save of the running cluster and a way back" {
  run grep -h 'action' "$TREE"/hps-new.menu/*.item
  [ "$output" = $'  action = run(argv):hps-menu-newcluster state\n  action = form:hps.d/newcluster-check\n  action = form:hps.d/newcluster-create\n  action = form:hps.d/newcluster-save\n  action = form:hps.d/newcluster-file-check\n  action = form:hps.d/newcluster-file-create\n  action = menu:hps-launch\n  action = form:hps.d/newcluster-save-running\n  action = menu:hps' ]
}

@test "the actions that change the cluster or the registry ask first: create, create from a file, role, forget, adopt, ignore, stop ignoring" {
  local f
  for f in newcluster-create newcluster-file-create host-role host-forget host-adopt host-ignore host-unignore; do
    grep -q '^action { run(argv,confirm,log):' "$TREE/hps.d/$f.form"
  done
  for f in newcluster-check newcluster-save newcluster-file-check host-forget-check host-adopt-check host-ignore-check host-unignore-check host-facts; do
    run grep -q 'confirm' "$TREE/hps.d/$f.form"
    [ "$status" -eq 1 ]
  done
}

@test "no action goes through a shell, and none hands over the terminal" {
  # run(argv) and form: and menu: only
  run grep -rhE '^\s*action\s*=\s*(run|system|exec)(\(|:)' "$TREE"
  [ "$status" -eq 0 ]
  run grep -rhE '^\s*action\s*=\s*(run:|system|exec)' "$TREE"
  [ "$status" -eq 1 ]
  run grep -rhE '^action \{ *(run:|run\((confirm|log)[^a]*\):|system|exec)' "$TREE"
  [ "$status" -eq 1 ]
  run grep -rLE '^action \{ run\(argv' "$TREE/hps.d"
  [ -z "$output" ]
}

@test "the actions that write ask first: Apply and Load a file and apply carry confirm" {
  local f
  for f in settings-apply settings-more-apply settings-file-apply; do
    grep -q '^action { run(argv,confirm,log):' "$TREE/hps.d/$f.form"
  done
  for f in settings-check settings-more-check settings-file-check settings-save settings-more-save; do
    ! grep -q 'confirm' "$TREE/hps.d/$f.form"
  done
}

@test "every action calls the wrapper or a helper by name, and the helpers exist" {
  local h
  run grep -rhoE 'run\(argv[^)]*\):hps-menu-[a-z]+' "$TREE"
  for h in $(printf '%s\n' "$output" | sed 's/.*://' | sort -u); do
    [ -x "$ROOT/operator-menu/bin/$h" ]
  done
}

@test "ccfe-build test-instance builds the tree as the instance hps" {
  command -v ccfe-build > /dev/null || skip "ccfe-build is not installed"
  [ "$(id -u)" -ne 0 ] || skip "test-instance is for an ordinary account"
  # the copy and every directory above it must be yours and not writable by group or others: a mktemp -d under /tmp
  local d
  d=$(mktemp -d "${TMPDIR:-/tmp}/om-test-instance.XXXXXX")
  run ccfe-build test-instance hps --from "$TREE" --in "$d/copy"
  if [[ "$output" == *"not trusted"* ]]; then
    rm -rf "$d"
    skip "the temporary directory is not trusted by ccfe-build: $output"
  fi
  [ "$status" -eq 0 ]
  [[ "$output" == *'Installed instance "hps"'* ]]
  [[ "$output" == *"starts at: hps"* ]]
  [ -x "$d/copy/bin/hps" ]
  [ -f "$d/copy/etc/hps.conf" ]
  [ -f "$d/copy/share/ccfe/objects/hps/hps.menu/definition" ]
  [ -f "$d/copy/share/ccfe/objects/hps/hps.d/settings-check.form" ]
  # the instance finds its own objects when started under its name
  run "$d/copy/bin/hps" -W -k hps
  [ "$status" -eq 0 ]
  run "$d/copy/bin/hps" -W -k hps.d/host-show
  [ "$status" -eq 0 ]
  rm -rf "$d"
}
