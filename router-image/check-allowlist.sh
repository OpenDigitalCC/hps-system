#!/bin/bash
# check-allowlist.sh ROOT [NAME,NAME...]
#
# After the openwrt plugin's own installer (install.sh) has run in the image tree ROOT: the allowlist the
# agent will use is complete. Every script the plugin's install.sh names in its SCRIPTS list must have a
# scripts.conf entry (name = <path> profile=openwrt) and an executable script file at that path, and so
# must every NAME the router's parameters require (PLUGIN_REQUIRE_SCRIPTS, for example
# openwrt-dns-alias-change). An entry the installer left out, or a name the plugin version built in does
# not ship, refuses the build (exit 1) and says which. No names given: only the installer's own list is checked.
set -euo pipefail

ROOT=${1:-}
REQUIRE=${2:-}
if [[ -z "$ROOT" || ! -d "$ROOT" ]]; then
  echo "usage: check-allowlist.sh ROOT [NAME,NAME...]" >&2
  exit 2
fi
SC="$ROOT/etc/ctrl-exec-agent/scripts.conf"
INST="$ROOT/usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt/install.sh"
if [[ ! -r "$SC" ]]; then
  echo "check-allowlist: $SC is missing: the agent is not installed in the image" >&2
  exit 1
fi

names=()
if [[ -r "$INST" ]]; then
  line=$(sed -n 's/^SCRIPTS="\(.*\)"$/\1/p' "$INST" | head -n 1)
  if [[ -z "$line" ]]; then
    echo "check-allowlist: no SCRIPTS list in the plugin's install.sh: cannot tell what it allowlists" >&2
    exit 1
  fi
  read -r -a names <<< "$line"
fi
IFS=',' read -r -a want <<< "$REQUIRE"
for w in "${want[@]}"; do
  [[ -n "$w" ]] && names+=("$w")
done

bad=0
checked=0
declare -A seen=()
for n in "${names[@]}"; do
  [[ -n "${seen[$n]:-}" ]] && continue
  seen[$n]=1
  checked=$((checked + 1))
  entry=$(grep -E "^[[:space:]]*${n}[[:space:]]*=" "$SC" | head -n 1 || true)
  if [[ -z "$entry" ]]; then
    echo "check-allowlist: no scripts.conf entry for $n (the plugin version built in does not allowlist it)" >&2
    bad=1
    continue
  fi
  path=${entry#*=}
  path=${path#"${path%%[![:space:]]*}"}
  path=${path%%[[:space:]]*}
  if [[ ! -x "$ROOT$path" ]]; then
    echo "check-allowlist: scripts.conf has $n = $path, but $path is not an executable file in the image" >&2
    bad=1
  fi
  case "$entry" in
    *profile=openwrt*) ;;
    *) echo "check-allowlist: the scripts.conf entry for $n has no profile=openwrt" >&2; bad=1 ;;
  esac
done
if ((bad)); then
  exit 1
fi
echo "allowlist: $checked scripts checked (the plugin's list and the parameters' list), all present"
