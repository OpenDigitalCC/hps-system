#!/bin/bash
# ce-seed-add.sh [--dry-run] plugin|agent VERSION SOURCEDIR SEED
#
# Puts one ctrl-exec version into the seed layout that ce-packages.sh reads: the plugin into
# <SEED>/plugins-<version>/, the agent into <SEED>/<version>/. The files are taken from SOURCEDIR (a
# release directory such as the ctrl-exec project's plugins/dist, read only) and each is checked against
# the <file>.sha256 beside it first. A file without a checksum, a mismatch, a version SOURCEDIR does not
# hold, or a copy that would replace a different file of the seed refuses the whole add (exit 1) and
# copies nothing. The seed gets a SHA256SUMS of what it holds for the version. --dry-run prints what
# would be copied and changes nothing. No network access; exit 2 for a usage error.
#
# Files taken: plugin = every file of SOURCEDIR whose name has "plugin" and the version (_V_ or -V.);
# agent = ctrl-exec-agent_<version>_* . The package the router build installs must be among them
# (ctrl-exec-plugin-openwrt_<version>_all.apk, ctrl-exec-agent_<version>_x86_64.apk).
set -euo pipefail

DRY=0
if [[ "${1:-}" == --dry-run ]]; then
  DRY=1
  shift
fi
KIND=${1:-}
VERSION=${2:-}
SRC=${3:-}
SEED=${4:-}
if [[ ( "$KIND" != plugin && "$KIND" != agent ) || -z "$VERSION" || -z "$SRC" || -z "$SEED" || $# -ne 4 ]]; then
  echo "usage: ce-seed-add.sh [--dry-run] plugin|agent VERSION SOURCEDIR SEED" >&2
  exit 2
fi
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ce-seed-add: '$VERSION' is not a version like 0.3.24" >&2
  exit 2
fi
if [[ ! -d "$SRC" ]]; then
  echo "ce-seed-add: $SRC is not a directory" >&2
  exit 2
fi

if [[ "$KIND" == plugin ]]; then
  DEST="$SEED/plugins-$VERSION"
  need="ctrl-exec-plugin-openwrt_${VERSION}_all.apk"
else
  DEST="$SEED/$VERSION"
  need="ctrl-exec-agent_${VERSION}_x86_64.apk"
fi

files=()
for f in "$SRC"/*; do
  [[ -f "$f" ]] || continue
  name=${f##*/}
  [[ "$name" == *.sha256 ]] && continue
  if [[ "$KIND" == plugin ]]; then
    [[ "$name" == *plugin* && "$name" =~ [_-]"$VERSION"[_.] ]] || continue
  else
    [[ "$name" == ctrl-exec-agent_"${VERSION}"_* ]] || continue
  fi
  files+=("$name")
done
if [[ " ${files[*]:-} " != *" $need "* ]]; then
  echo "ce-seed-add: $SRC holds no $KIND $VERSION: $need is missing" >&2
  exit 1
fi

# verify everything before copying anything
sums=()
for name in "${files[@]}"; do
  if [[ ! -r "$SRC/$name.sha256" ]]; then
    echo "ce-seed-add: no checksum beside $name ($name.sha256): refused" >&2
    exit 1
  fi
  read -r want _ < "$SRC/$name.sha256"
  got=$(sha256sum "$SRC/$name")
  got=${got%% *}
  if [[ "$got" != "$want" ]]; then
    echo "ce-seed-add: $name is $got, its .sha256 says $want: refused" >&2
    exit 1
  fi
  if [[ -f "$DEST/$name" ]]; then
    have=$(sha256sum "$DEST/$name")
    have=${have%% *}
    if [[ "$have" != "$got" ]]; then
      echo "ce-seed-add: $DEST/$name exists and differs (${have}); not replaced: refused" >&2
      exit 1
    fi
  fi
  sums+=("$got  $name")
done

if ((DRY)); then
  echo "dry run: nothing copied. Would put into $DEST:"
  for s in "${sums[@]}"; do echo "  ${s#*  }  (${s%%  *})"; done
  exit 0
fi
mkdir -p "$DEST"
for name in "${files[@]}"; do
  if [[ -f "$DEST/$name" ]]; then
    echo "already held: $name"
  else
    cp -- "$SRC/$name" "$DEST/$name"
    echo "copied: $name"
  fi
done
# the seed's own record of the version: every file of the directory that is not a checksum file
: > "$DEST/SHA256SUMS.new"
for f in "$DEST"/*; do
  n=${f##*/}
  if [[ -f "$f" && "$n" != SHA256SUMS && "$n" != SHA256SUMS.new && "$n" != *.sha256 ]]; then
    got=$(sha256sum "$f")
    echo "${got%% *}  $n" >> "$DEST/SHA256SUMS.new"
  fi
done
mv "$DEST/SHA256SUMS.new" "$DEST/SHA256SUMS"

echo "$KIND $VERSION: $(wc -l < "$DEST/SHA256SUMS") files in $DEST, SHA256SUMS written"
