#!/bin/sh
# bootstrap.sh - get the bundle into RAM and run its init. POSIX sh. Plan step 2 (docs/BUNDLE.md); the layer's variant
# of the bundle and the kept copy are docs/BOOTSTRAP.md "The layer's bundle".
#
# The IPS serves this file as cmd=node_bootstrap; it is also inside the bundle
# (as bootstrap.sh), which is how the preset action bundle-refresh runs it again.
# It is the only thing a stock starter fetches by itself: the kernel line the
# IPS issued names the IPS (hps.ips=) and a hook that runs this script as root
# (systemd.run=, docs/BUNDLE.md "The hook").
#
# Usage: bootstrap.sh            at boot: fetch (a RAM boot), or start from the kept copy when the kernel line has
#                                hps.bundle=kept (a disk boot of the layer)
#        bootstrap.sh refresh    again, by the bundle-refresh action: fetch, switch, init
#        bootstrap.sh local      the kept copy, whatever the kernel line says
#        bootstrap.sh keep       keep the live bundle's archive in $HPS_KEEP_DIR (what the layer's deployment does once)
#
# What it does, in order, for boot and refresh:
#   1. read hps.ips= from the kernel command line (never from an argument); on a disk boot of the layer the address
#      is IPS_ADDRESS of bootstrap.conf, which the host holds
#   2. fetch the bundle, a tar.gz, to /run/hps (RAM), retrying while the network
#      comes up
#   3. unpack it to /run/hps/b/<first 16 hex of its sha256>/ (once per content); it must hold an init
#   4. point /run/hps/bundle at it (one atomic rename), drop older copies
#   5. run <bundle>/init
#   6. on a host that keeps a copy (the directory $HPS_KEEP_DIR exists: the layer's hps-persist), replace the kept copy
#      when init succeeded: the archive, this script, the id; the previous one stays
# The layer's bundle holds the file rollback-on-failure, which is also what marks it as the layer's. A refresh of a
# layer host (disk boot, a kept copy, or a running layer bundle) links nothing that lacks that file: it says what it
# was given and changes nothing. A refresh whose init fails, or whose kept copy cannot be written, puts the link back
# to the bundle that was running and does not touch the kept copy.
#
# local (a disk boot): no network, no fetch. The kept archive is checked against its id (the first 16 hex digits of
# its sha256), unpacked, linked, and its init is run at once. The current copy is tried, then the previous one.
#
# Overrides for tests: HPS_RUN_DIR, HPS_CMDLINE, HPS_FETCH_RETRY, HPS_PATH_EXTRA, HPS_KEEP_DIR, HPS_BOOTSTRAP_CONF,
# HPS_CONSOLE.

set -eu

# HPS_PATH_EXTRA (tests): directories in front of the system's
PATH="${HPS_PATH_EXTRA:+$HPS_PATH_EXTRA:}/run/current-system/sw/bin:/run/wrappers/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

RUN="${HPS_RUN_DIR:-/run/hps}"
CMDLINE="${HPS_CMDLINE:-/proc/cmdline}"
KEEP="${HPS_KEEP_DIR:-/hps-persist/hps}"
CONF="${HPS_BOOTSTRAP_CONF:-/hps-persist/bootstrap.conf}"
CONSOLE="${HPS_CONSOLE:-/dev/console}"
MODE="${1:-boot}"

log() {
  printf '[hps-bootstrap] %s\n' "$*" >&2
}

die() {
  log "error: $*"
  exit 1
}

# die_console: a failure of the disk start is said on the console as well, where a person at the machine sees it
die_console() {
  printf '[hps-bootstrap] error: %s\n' "$*" > "$CONSOLE" 2> /dev/null || true
  die "$*"
}

case "$MODE" in
  boot | refresh | local | keep) ;;
  *) die "usage: bootstrap.sh [refresh|local|keep]" ;;
esac

# the kernel line: the first hps.ips=, and whether this is a disk boot of the layer (hps.bundle=kept). Words are split
# on spaces, so the quoted argument of the hook is never one word.
ips=""
bundle_word=""
for word in $(cat "$CMDLINE"); do
  case "$word" in
    hps.ips=*) [ -n "$ips" ] || ips="${word#hps.ips=}" ;;
    hps.bundle=*) [ -n "$bundle_word" ] || bundle_word="${word#hps.bundle=}" ;;
  esac
done
if [ "$MODE" = boot ] && [ "$bundle_word" = kept ]; then
  MODE=local
fi

# the id: the first 16 hex digits of the sha256 of the archive
id_of() {
  sha256sum "$1" | cut -c1-16
}

# run_dir: make $RUN, on a filesystem that runs programs. Debian mounts /run noexec (its initramfs does, and systemd
# keeps it), so the bundle's init and its actions under /run/hps would not be executable there: the first layer boot
# fetched the bundle and refused it with "the bundle has no init" (bsltest-1, 7 December 2026). When a file made in
# $RUN cannot be executable, a tmpfs of its own is mounted on $RUN (RAM, as before; nosuid, nodev). NixOS and Alpine
# mount /run with exec and nothing is done there. A second run finds $RUN executable and mounts nothing.
run_dir() {
  mkdir -p "$RUN"
  _probe="$RUN/.exec-probe.$$"
  printf '#!/bin/sh\n' > "$_probe"
  chmod 0755 "$_probe"
  if [ -x "$_probe" ]; then
    rm -f "$_probe"
  else
    rm -f "$_probe"
    log "$RUN is on a filesystem mounted noexec: mounting a tmpfs of its own on it"
    mount -t tmpfs -o mode=0755,nosuid,nodev,exec hps-run "$RUN" || die "cannot mount a tmpfs on $RUN, and programs cannot run from it"
  fi
  mkdir -p "$RUN/b"
}

# unpack_archive <archive> <id>: into $RUN/b/<id> once per content; it must hold an init
unpack_archive() {
  _dir="$RUN/b/$2"
  if [ -d "$_dir" ]; then
    log "bundle $2 is already here"
    return 0
  fi
  rm -rf "$_dir.new"
  mkdir -p "$_dir.new"
  tar -xzf "$1" -C "$_dir.new" || { rm -rf "$_dir.new"; return 1; }
  [ -x "$_dir.new/init" ] || { rm -rf "$_dir.new"; return 2; }
  mv "$_dir.new" "$_dir"
  log "bundle $2 unpacked"
  return 0
}

# switch_link <id>: the bundle in use is the one /run/hps/bundle names. Swap by renaming a new link over it, so a reader
# never sees no bundle; then keep this one and the one before it.
switch_link() {
  ln -sfn "b/$1" "$RUN/bundle.new"
  mv -T "$RUN/bundle.new" "$RUN/bundle"
  for _d in "$RUN"/b/*; do
    [ -d "$_d" ] || continue
    case "$_d" in
      "$RUN/b/$1" | "$RUN/$old") ;;
      *) rm -rf "$_d" ;;
    esac
  done
  log "bundle $1 is live as $RUN/bundle"
}

# keep_copy <id> <archive>: the kept copy, when this host keeps one. Atomic: every file is written under a temporary name
# and renamed, the id is renamed last, and the previous copy stays. A failure leaves what was there as it was.
keep_copy() {
  [ -d "$KEEP" ] || return 0
  _id="$1"
  _ar="$2"
  _cur=""
  [ ! -f "$KEEP/current" ] || _cur=$(head -n 1 "$KEEP/current")
  if [ "$_cur" = "$_id" ] && [ -f "$KEEP/bundle-$_id.tar.gz" ] && cmp -s "$RUN/bundle/bootstrap.sh" "$KEEP/bootstrap.sh" 2> /dev/null; then
    log "the kept copy in $KEEP is bundle $_id already"
    return 0
  fi
  [ -f "$_ar" ] || { log "error: no archive of bundle $_id to keep ($_ar)"; return 1; }
  rm -f "$KEEP"/*.new
  if ! cp "$_ar" "$KEEP/bundle-$_id.tar.gz.new" \
    || ! cp "$RUN/bundle/bootstrap.sh" "$KEEP/bootstrap.sh.new" \
    || ! chmod 0755 "$KEEP/bootstrap.sh.new" \
    || ! printf '%s\n' "$_id" > "$KEEP/current.new" \
    || ! sync; then
    rm -f "$KEEP"/*.new
    log "error: the kept copy in $KEEP could not be written (is the partition full or read-only?); it is as it was"
    return 1
  fi
  mv -f "$KEEP/bundle-$_id.tar.gz.new" "$KEEP/bundle-$_id.tar.gz"
  mv -f "$KEEP/bootstrap.sh.new" "$KEEP/bootstrap.sh"
  _prev=""
  if [ -n "$_cur" ] && [ "$_cur" != "$_id" ]; then
    _prev="$_cur"
    printf '%s\n' "$_prev" > "$KEEP/previous.new"
    mv -f "$KEEP/previous.new" "$KEEP/previous"
  elif [ -f "$KEEP/previous" ]; then
    _prev=$(head -n 1 "$KEEP/previous")
  fi
  mv -f "$KEEP/current.new" "$KEEP/current"
  for _f in "$KEEP"/bundle-*.tar.gz; do
    [ -f "$_f" ] || continue
    case "$_f" in
      "$KEEP/bundle-$_id.tar.gz") ;;
      "$KEEP/bundle-$_prev.tar.gz") [ -z "$_prev" ] && rm -f "$_f" ;;
      *) rm -f "$_f" ;;
    esac
  done
  sync
  log "kept bundle $_id in $KEEP${_prev:+ (previous: $_prev)}"
  return 0
}

# start <id> <archive-or-empty>: link the bundle and run its init; the kept copy follows a successful init
start_bundle() {
  _id="$1"
  _ar="$2"
  old=""
  [ -L "$RUN/bundle" ] && old=$(readlink "$RUN/bundle")
  switch_link "$_id"
  # stdin is the pipe the hook fed this script through: init gets none. A bundle that keeps no copy and does not roll back
  # is replaced by its init (as the node bundle always was)
  if [ ! -d "$KEEP" ] && [ ! -f "$RUN/b/$_id/rollback-on-failure" ]; then
    exec bash "$RUN/bundle/init" "$MODE" < /dev/null
  fi
  _rc=0
  bash "$RUN/bundle/init" "$MODE" < /dev/null || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    # any refresh that fails after the swap puts the bundle that was running back, whatever kind the new one is
    if roll_back; then
      log "error: init of bundle $_id failed (exit $_rc); $RUN/bundle is $old again and the kept copy is as it was"
    fi
    exit "$_rc"
  fi
  if [ "$MODE" != local ] && [ -n "$_ar" ]; then
    if ! keep_copy "$_id" "$_ar"; then
      if roll_back; then
        log "error: the kept copy of bundle $_id could not be written; $RUN/bundle is $old again"
      fi
      exit 1
    fi
  fi
  exit 0
}

# roll_back: a refresh puts the link back to the bundle it replaced ($old). Fails (and does nothing) on any other start,
# or when there was no bundle before, or when its directory is gone.
roll_back() {
  [ "$MODE" = refresh ] && [ -n "$old" ] && [ -d "$RUN/$old" ] || return 1
  ln -sfn "$old" "$RUN/bundle.new"
  mv -T "$RUN/bundle.new" "$RUN/bundle"
}

# ---- keep: the live bundle into the kept copy (the layer's deployment, from the RAM boot that fetched it)
if [ "$MODE" = keep ]; then
  [ -d "$KEEP" ] || die "keep: $KEEP is not a directory"
  [ -L "$RUN/bundle" ] || die "keep: there is no live bundle ($RUN/bundle)"
  [ -f "$RUN/bundle.tar.gz" ] || die "keep: there is no archive of the live bundle ($RUN/bundle.tar.gz)"
  old=""
  keep_id=$(id_of "$RUN/bundle.tar.gz")
  [ "$(readlink "$RUN/bundle")" = "b/$keep_id" ] || die "keep: the archive $RUN/bundle.tar.gz is not the live bundle"
  keep_copy "$keep_id" "$RUN/bundle.tar.gz" || exit 1
  exit 0
fi

# ---- local: the kept copy, no network
if [ "$MODE" = local ]; then
  run_dir
  [ -d "$KEEP" ] || die_console "no kept bundle: $KEEP is not there (is hps-persist mounted? was this host deployed by hps-bootstrap deploy?); RAM-boot it from its boot server and deploy it again"
  chosen=""
  for which in current previous; do
    [ -f "$KEEP/$which" ] || continue
    kid=$(head -n 1 "$KEEP/$which")
    case "$kid" in
      *[!0-9a-f]* | "") log "the $which kept bundle names '$kid', which is not an id: skipped"; continue ;;
    esac
    [ "${#kid}" -eq 16 ] || { log "the $which kept bundle names '$kid', which is not an id: skipped"; continue; }
    ar="$KEEP/bundle-$kid.tar.gz"
    [ -f "$ar" ] || { log "the $which kept bundle $kid has no archive ($ar): skipped"; continue; }
    [ "$(id_of "$ar")" = "$kid" ] || { log "the $which kept bundle $kid does not match its id (its archive is damaged): skipped"; continue; }
    if unpack_archive "$ar" "$kid"; then
      chosen="$kid"
      [ "$which" = current ] || log "warning: the current kept bundle was not usable: starting from the previous one ($kid)"
      break
    fi
    log "the $which kept bundle $kid does not unpack, or has no init: skipped"
  done
  [ -n "$chosen" ] || die_console "no usable kept bundle in $KEEP (current, previous): this host cannot start the layer from its disk; RAM-boot it from its boot server and deploy it again"
  start_bundle "$chosen" ""
fi

# ---- boot, refresh: fetch
if [ "$bundle_word" = kept ] && [ -r "$CONF" ]; then
  # a disk boot (a refresh by the layer host): the address the host holds is IPS_ADDRESS of bootstrap.conf
  conf_ips=$(sed -n 's/^IPS_ADDRESS="\{0,1\}\([0-9A-Za-z.:-]*\)"\{0,1\}[[:space:]]*$/\1/p' "$CONF" | head -n 1)
  [ -z "$conf_ips" ] || ips="$conf_ips"
fi
[ -n "$ips" ] || die "no hps.ips= on the kernel command line: this node was not booted by an HPS IPS"
case "$ips" in
  *[!0-9A-Za-z.:-]*) die "hps.ips '$ips' is not an address" ;;
esac

# --retry-all-errors: the network may not be up when the hook starts.
retry="${HPS_FETCH_RETRY:-60}"
url="http://${ips}/cgi-bin/boot_manager.sh?cmd=node_bundle"

run_dir
tmp="$RUN/bundle.fetch"
log "+ curl $url -> $tmp"
curl -fsS --retry "$retry" --retry-delay 2 --retry-all-errors --max-time 120 -o "$tmp" "$url" \
  || { rm -f "$tmp"; die "cannot fetch the bundle from $ips"; }

id=$(id_of "$tmp")
# the archive is checked (it unpacks, it has an init) before anything is switched; a bad one changes nothing
rc=0
unpack_archive "$tmp" "$id" || rc=$?
case "$rc" in
  0) ;;
  1) rm -f "$tmp"; die "the bundle does not unpack" ;;
  *) rm -f "$tmp"; die "the bundle has no init" ;;
esac
# a refresh of the layer takes a layer bundle or nothing: the layer's bundle holds rollback-on-failure, a node bundle does
# not. The host is the layer's when this is a disk boot (hps.bundle=kept), when it keeps a copy, or when the bundle that
# runs is a layer bundle. A bundle of another kind is not linked: the running bundle and the kept copy stay as they are.
if [ "$MODE" = refresh ] && { [ "$bundle_word" = kept ] || [ -d "$KEEP" ] || [ -f "$RUN/bundle/rollback-on-failure" ]; } \
  && [ ! -f "$RUN/b/$id/rollback-on-failure" ]; then
  if [ -f "$RUN/b/$id/role" ]; then given="a node bundle (it holds role)"; else given="a bundle of no known kind"; fi
  if [ "$(readlink "$RUN/bundle" 2> /dev/null)" != "b/$id" ]; then rm -rf "$RUN/b/$id"; fi
  rm -f "$tmp"
  die "the boot server $ips gave $given, id $id, not a layer bundle (no rollback-on-failure): refused; the running bundle and the kept copy are as they were. Ask the boot server's operator: it does not know this host as a layer host"
fi
mv -f "$tmp" "$RUN/bundle.tar.gz"
start_bundle "$id" "$RUN/bundle.tar.gz"
