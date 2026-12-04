#!/bin/bash
# ce-packages.sh SEED AGENT_VERSION PLUGIN_VERSION OUTDIR
#
# The ctrl-exec packages of a router image, taken from what the package repository holds (the seed
# directory of the repository: <SEED>/<agent version>/ and <SEED>/plugins-<plugin version>/), by
# version. Nothing here names a version: the router's parameters do (AGENT_VERSION, PLUGIN_VERSION).
#
# Each file is checked against the checksum the repository holds for it: its own <file>.sha256, else
# its line in the SHA256SUMS of the same directory. A version the repository does not hold, a file
# without a checksum, or a mismatch refuses the build (exit 1); a malformed version exits 2.
# On success OUTDIR holds ctrl-exec-agent_<v>_x86_64.apk and ctrl-exec-plugin-openwrt_<v>_all.apk and
# the last two lines printed are "agent <version> <sha256>" and "plugin <version> <sha256>".
set -euo pipefail

SEED=${1:-}
AGENT=${2:-}
PLUGIN=${3:-}
OUT=${4:-}
if [[ -z "$SEED" || -z "$AGENT" || -z "$PLUGIN" || -z "$OUT" ]]; then
  echo "usage: ce-packages.sh SEED AGENT_VERSION PLUGIN_VERSION OUTDIR" >&2
  exit 2
fi
ver_re='^[0-9]+\.[0-9]+\.[0-9]+$'
for v in "$AGENT" "$PLUGIN"; do
  if [[ ! "$v" =~ $ver_re ]]; then
    echo "ce-packages: '$v' is not a version like 0.3.23" >&2
    exit 2
  fi
done

held() {
  # held PATTERN: the versions the repository holds in directories named PATTERN<version>
  local pattern=$1 d
  for d in "$SEED"/${pattern}*; do
    [[ -d "$d" ]] && echo "  ${d##*/}"
  done
  return 0
}

sum_of() {
  # sum_of FILE: the sha256 the repository holds for FILE, or nothing
  local file=$1 dir base line
  dir=$(dirname "$file")
  base=$(basename "$file")
  if [[ -r "$file.sha256" ]]; then
    read -r line _ < "$file.sha256"
    echo "$line"
    return 0
  fi
  if [[ -r "$dir/SHA256SUMS" ]]; then
    while read -r line name; do
      name=${name#\*}
      if [[ "$name" == "$base" ]]; then
        echo "$line"
        return 0
      fi
    done < "$dir/SHA256SUMS"
  fi
  return 0
}

take() {
  # take KIND VERSION FILE: check FILE against the repository's checksum and copy it to OUT
  local kind=$1 version=$2 file=$3 want got
  if [[ ! -f "$file" ]]; then
    echo "ce-packages: the repository holds no $kind $version: ${file#"$SEED"/} is missing" >&2
    echo "ce-packages: held under $SEED:" >&2
    held "$([[ $kind == agent ]] && echo '' || echo plugins-)" >&2
    exit 1
  fi
  want=$(sum_of "$file")
  if [[ -z "$want" ]]; then
    echo "ce-packages: no checksum held for ${file#"$SEED"/} (no .sha256 and no SHA256SUMS line): not used" >&2
    exit 1
  fi
  got=$(sha256sum "$file")
  got=${got%% *}
  if [[ "$got" != "$want" ]]; then
    echo "ce-packages: ${file#"$SEED"/} is $got, the repository holds $want: not used" >&2
    exit 1
  fi
  mkdir -p "$OUT"
  cp -- "$file" "$OUT/"
  echo "$kind $version $got"
}

take agent "$AGENT" "$SEED/$AGENT/ctrl-exec-agent_${AGENT}_x86_64.apk"
take plugin "$PLUGIN" "$SEED/plugins-$PLUGIN/ctrl-exec-plugin-openwrt_${PLUGIN}_all.apk"
