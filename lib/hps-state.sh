#!/bin/bash
#===============================================================================
# HPS state ownership helpers
#===============================================================================
# One group owns the IPS state: the system group "hps" (created in the image;
# the web user www-data is a member). Every writer of state - root CLIs, the
# supervisor pre-start, the CGI as www-data - creates group-writable files
# (umask 002) and setgid directories of group hps, so any of them can write
# what another created.
#
# keysafe is the explicit exception: clusters/<cluster>/keysafe/ is root-only
# (0700). The CGI never reads keys. Nothing here chgrps or opens a path named
# keysafe.
#
# Sourced by hps-system.sh, hps-registry.sh and functions.sh; safe to source
# repeatedly.
#===============================================================================

HPS_STATE_GROUP="hps"
HPS_STATE_CHGRP_WARNED=0

_hps_state_log() {
  if declare -F hps_log >/dev/null 2>&1; then
    hps_log "$@"
  else
    echo "[hps-state] $*" >&2
  fi
}

# hps_state_umask: group-writable by default for everything created after.
hps_state_umask() {
  umask 002
}

# _hps_state_group_usable: true when running as root and group hps exists.
_hps_state_group_usable() {
  [[ "$(id -u)" -eq 0 ]] && getent group "$HPS_STATE_GROUP" >/dev/null 2>&1
}

# _hps_state_claim <dir>: setgid and (root only, best effort) group hps.
_hps_state_claim() {
  local dir=$1
  chmod g+rwxs "$dir" 2>/dev/null || true
  if [[ "$(id -u)" -ne 0 ]]; then
    return 0
  fi
  if ! getent group "$HPS_STATE_GROUP" >/dev/null 2>&1; then
    if [[ $HPS_STATE_CHGRP_WARNED -eq 0 ]]; then
      _hps_state_log warn "group ${HPS_STATE_GROUP} not found: state directories keep their default group"
      HPS_STATE_CHGRP_WARNED=1
    fi
    return 0
  fi
  if ! chgrp "$HPS_STATE_GROUP" "$dir" 2>/dev/null; then
    if [[ $HPS_STATE_CHGRP_WARNED -eq 0 ]]; then
      _hps_state_log warn "cannot chgrp ${HPS_STATE_GROUP} on ${dir} (continuing)"
      HPS_STATE_CHGRP_WARNED=1
    fi
  fi
  return 0
}

# hps_state_mkdir <dir>...: mkdir -p; every directory it creates gets g+s and
# group hps. Existing directories are left alone. Never fatal beyond mkdir.
hps_state_mkdir() {
  local dir p
  local -a made
  for dir in "$@"; do
    made=()
    p=$dir
    while [[ -n "$p" && "$p" != "/" && "$p" != "." && ! -d "$p" ]]; do
      made+=("$p")
      p=$(dirname "$p")
    done
    mkdir -p "$dir" || return 1
    for p in "${made[@]}"; do
      [[ -d "$p" ]] && _hps_state_claim "$p"
    done
  done
  return 0
}

# hps_state_fix_tree <dir>: make an existing tree group hps, group-writable,
# setgid on directories; prunes any path named keysafe. Idempotent. Sets
# HPS_STATE_FIX_COUNT to the number of paths visited. Refuses an empty value or /.
# shellcheck disable=SC2034  # HPS_STATE_FIX_COUNT is read by the caller
hps_state_fix_tree() {
  local top=${1:-}
  HPS_STATE_FIX_COUNT=0
  if [[ -z "$top" || "$top" == "/" ]]; then
    _hps_state_log error "hps_state_fix_tree: refusing to run against '${top}'"
    return 1
  fi
  if [[ ! -d "$top" ]]; then
    return 0
  fi
  if _hps_state_group_usable; then
    find "$top" -name keysafe -prune -o -exec chgrp "$HPS_STATE_GROUP" {} + 2>/dev/null || true
  elif [[ "$(id -u)" -eq 0 ]]; then
    _hps_state_log warn "group ${HPS_STATE_GROUP} not found: not changing group of ${top}"
  fi
  find "$top" -name keysafe -prune -o -exec chmod g+rwX {} + 2>/dev/null || true
  find "$top" -name keysafe -prune -o -type d -exec chmod g+s {} + 2>/dev/null || true
  HPS_STATE_FIX_COUNT=$(find "$top" -name keysafe -prune -o -print | wc -l)
  return 0
}

#===============================================================================
# The generation counter (docs/STATE.md)
#===============================================================================
# A plain non-negative integer in the file GENERATION at the top of the config
# tree (HPS_CONFIG_BASE, default /srv/hps-config). Perl twin: HPS::Generation;
# both take the same lock file, .GENERATION.lock beside the counter, with flock.

# hps_generation_read [config_base]: print the counter; 0 when the file is
# missing. A file that is not a plain non-negative integer is an error that
# names it (status 1, nothing printed); it is never read as 0.
hps_generation_read() {
  local base=${1:-${HPS_CONFIG_BASE:-/srv/hps-config}}
  local file="$base/GENERATION" text
  if [[ ! -e "$file" && ! -L "$file" ]]; then
    echo 0
    return 0
  fi
  # the trailing x keeps every trailing newline: digits and at most one newline
  if ! text=$(cat -- "$file" 2>/dev/null && echo x); then
    text=bad
  fi
  text=${text%x}
  text=${text%$'\n'}
  if [[ ! "$text" =~ ^[0-9]+$ ]]; then
    echo "hps-state: $file is not a plain non-negative integer; it is left as it is" >&2
    return 1
  fi
  echo $((10#$text))
}

# hps_generation_bump [config_base]: add one, under the lock, by a temporary
# file and a rename in the same directory. Call it after the write it counts
# has succeeded. It always returns 0: a failure is a warning through the logger
# and never fails the write; a damaged file is left as it was.
hps_generation_bump() {
  local base=${1:-${HPS_CONFIG_BASE:-/srv/hps-config}}
  local file="$base/GENERATION" lock="$base/.GENERATION.lock" err
  if ! err=$(_hps_generation_bump_locked "$base" "$file" "$lock" 2>&1); then
    _hps_state_log warn "generation not incremented (${file}): ${err}"
  fi
  return 0
}

_hps_generation_bump_locked() {
  local base=$1 file=$2 lock=$3 n tmp
  (
    exec 9>>"$lock" || { echo "cannot open $lock"; exit 1; }
    flock -x 9 || { echo "cannot lock $lock"; exit 1; }
    n=$(hps_generation_read "$base" 2>&1) || { echo "$n"; exit 1; }
    n=$((n + 1))
    tmp="$base/.GENERATION.$$.tmp"
    if ! (umask 077; printf '%s\n' "$n" > "$tmp"); then
      rm -f "$tmp"
      echo "cannot write $tmp"
      exit 1
    fi
    if [[ -e "$file" ]]; then
      chmod --reference="$file" "$tmp" 2>/dev/null || true
      if [[ "$(id -u)" -eq 0 ]]; then chown --reference="$file" "$tmp" 2>/dev/null || true; fi
    else
      chmod 664 "$tmp" 2>/dev/null || true
      if _hps_state_group_usable; then chgrp "$HPS_STATE_GROUP" "$tmp" 2>/dev/null || true; fi
    fi
    if ! mv -f "$tmp" "$file"; then
      rm -f "$tmp"
      echo "cannot rename $tmp to $file"
      exit 1
    fi
  )
}

# hps_generation_bump_for <registry dir>: bump after a registry write, but only
# for a directory under the config tree (a registry kept elsewhere is not state).
hps_generation_bump_for() {
  local base=${HPS_CONFIG_BASE:-/srv/hps-config}
  [[ "${1:-}" == "$base"/* ]] || return 0
  hps_generation_bump "$base"
}

#===============================================================================
# The freeze (docs/STATE.md, "The freeze"). Perl twin: HPS::Freeze.
#===============================================================================
# The file FREEZE in the config tree (beside GENERATION) holds since=<epoch>,
# by=<name> and reason=<token> lines. While it is there every entry point that
# changes the state refuses with one line, and the generation does not move.

# hps_freeze_line [config_base]: when the state is frozen print the one line a
# refused entry point says and return 0; return 1 when it is not frozen. A FREEZE
# file that cannot be read still means frozen (since 0, by unknown).
hps_freeze_line() {
  local base=${1:-${HPS_CONFIG_BASE:-/srv/hps-config}}
  local file="$base/FREEZE" since=0 by=unknown reason="" k v line
  [[ -e "$file" || -L "$file" ]] || return 1
  if [[ -r "$file" ]]; then
    while IFS='=' read -r k v || [[ -n "$k" ]]; do
      case "$k" in
        since) [[ "$v" =~ ^[0-9]+$ ]] && since=$v ;;
        by) by=$v ;;
        reason) reason=$v ;;
      esac
    done < "$file"
  fi
  line="refused: the state is frozen since $(date -u -d "@$since" +%Y-%m-%dT%H:%M:%SZ) by $by"
  [[ -n "$reason" ]] && line+=" (reason $reason)"
  printf '%s: hps-state thaw ends the freeze\n' "$line"
  return 0
}

# hps_freeze_refuse_for <registry dir>: for a write under the config tree, print the refusal on
# standard error and return 0 when frozen; return 1 when the write may go on (not frozen, or a
# registry kept elsewhere, which is not state).
hps_freeze_refuse_for() {
  local base=${HPS_CONFIG_BASE:-/srv/hps-config} line
  [[ "${1:-}" == "$base"/* ]] || return 1
  line=$(hps_freeze_line "$base") || return 1
  echo "$line" >&2
  return 0
}
