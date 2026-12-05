#!/bin/bash
# build-router.sh PARAMS OUT.qcow2
# Procedure rule (owner, 3 December 2026): before destroying a router that has run, dump it as it runs (uci export, /tmp/dhcp.leases, generated dnsmasq and firewall files under /tmp and /var, routes, tunnel peers by public key only, apk list -I) under /srv/projects/hps/tmp/site-services/dumps/<machine>-<UTC time>/. No private key, no pairing material.
# The one build script for every router image. The router's parameters name the ctrl-exec agent and plugin
# versions (AGENT_VERSION, PLUGIN_VERSION): they are read from what the package repository holds (ce-packages.sh).
# Input: the router's parameters file and the stock
# OpenWrt 25.12.6 image of the store (read only). Output: OUT.qcow2 and OUT.qcow2.sha256, and the
# generated configuration in work/gen-NAME for comparison. Local only: no network, no sudo.
set -eu
PARAMS=$1
OUT=$2
HERE=$(cd "$(dirname "$0")" && pwd)
D=${ROUTER_BUILD_DIR:-/srv/projects/hps/tmp/aidev-edge}
RS=${CE_SEED:-/srv/projects/hps/tmp/repo-seed/ctrl-exec}
W=$D/work
STORE=/srv/projects/hps/lab/ips/srv/hps-resources/images
BASE=$STORE/openwrt-25.12.6-x86-64.qcow2
SEED=/srv/projects/hps/tmp/repo-seed/openwrt
N=$(sed -n 's/^NAME=//p' "$PARAMS")
[ -n "$N" ] || { echo "no NAME in $PARAMS" >&2; exit 1; }
mkdir -p "$W" "$D/out"

echo "== the ctrl-exec packages, by the versions the parameters name, from what the repository holds"
AGENT_VERSION=$(sed -n 's/^AGENT_VERSION=//p' "$PARAMS")
PLUGIN_VERSION=$(sed -n 's/^PLUGIN_VERSION=//p' "$PARAMS")
[ -n "$AGENT_VERSION" ] || { echo "no AGENT_VERSION in $PARAMS (a version the repository holds, for example one of: $(ls "$RS" | tr '\n' ' '))" >&2; exit 1; }
[ -n "$PLUGIN_VERSION" ] || { echo "no PLUGIN_VERSION in $PARAMS (a version the repository holds under plugins-<version>)" >&2; exit 1; }
CE=$W/ce-packages
mkdir -p "$CE"
rm -f "$CE"/*
bash "$HERE/ce-packages.sh" "$RS" "$AGENT_VERSION" "$PLUGIN_VERSION" "$CE" | tee "$W/ce-packages.txt"
( cd "$SEED" && sha256sum --quiet -c SHA256SUMS ) && echo "seed SHA256SUMS: ok"

echo "== configuration generated from $PARAMS"
rm -rf "$W/gen-$N"
mkdir -p "$W/gen-$N"
perl "$HERE/gen-config.pl" "$PARAMS" "$W/gen-$N"

echo "== base image to raw, root partition out"
perl "$D/qcow2.pl" to-raw "$BASE" "$W/base.raw"
perl "$D/qcow2.pl" mbr "$W/base.raw" > "$W/base.parts"
read -r _n2 O2 S2 _t2 < <(sed -n 2p "$W/base.parts")
dd if="$W/base.raw" of="$W/base.p2" bs=1M iflag=skip_bytes,count_bytes skip="$O2" count="$S2" status=none

echo "== build in the container"
docker run --rm --network none --pull never \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -e OVERLAY="${OVERLAY:-overlay}" -v "$W:/w" -v "$D:/r:ro" -v "$HERE:/g:ro" -e AGENT_VERSION="$AGENT_VERSION" -e PLUGIN_VERSION="$PLUGIN_VERSION" -v "$SEED:/seed:ro" -v "$CE:/ce:ro" \
  --entrypoint bash ccfe-ci:latest /g/inside-build.sh "$N" 2>&1 | tee "$W/build-$N.log"
test "${PIPESTATUS[0]}" = 0

echo "== assemble the disk: base disk with the new root filesystem"
cp "$W/base.raw" "$W/$N.raw"
dd if="$W/build-$N/new.p2" of="$W/$N.raw" bs=1M seek="$O2" oflag=seek_bytes conv=notrunc status=none
perl "$D/qcow2.pl" from-raw "$W/$N.raw" "$OUT"
( cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT")" > "$OUT.sha256" )
cat "$OUT.sha256"
ls -l "$OUT"
rm -f "$W/$N.raw"
echo "== build ok: $N"
