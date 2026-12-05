#!/bin/bash
# Runs INSIDE the build container (ccfe-ci:latest, root, no network). Mounts:
#   /w     the work directory (read-write): base.p2 and gen-NAME/ in, build-NAME/ out (the outputs only)
#   /r     the build directory (read-only): overlay/, static/
#   /g     this directory (read-only): inside-build.sh
#   /seed  /srv/projects/hps/tmp/repo-seed/openwrt (read-only): the 25.12.6 packages
#   /ce    the two ctrl-exec apk files, verified on the host (read-only)
# The whole tree is built in the container's own temporary space (BUILD_TMP, /tmp), where root owns it and it goes
# with the container. Only the outputs (new.p2, the logs and the audit files: the regular files beside the tree) are
# copied to /w/build-NAME, each made with the owner HOST_UID:HOST_GID (the calling user's numeric uid and gid, which the
# builder passes in), so the host holds no root-owned path from a build, and the user can remove what it holds. The
# outputs are copied when the script ends, a failed build included: its logs are what says why. Nothing on the host
# is removed.
# The directories are the container's; HPS_W, HPS_R, HPS_G, HPS_SEED, HPS_CE name others for a test.
# Steps: root of the stock image -> real `apk add` of the local packages in a chroot (the packages'
# own post-install runs) -> the router's configuration and scripts -> new ext4 root filesystem.
set -eu
N=$1
: "${AGENT_VERSION:?AGENT_VERSION is not set (the router's parameters name it)}"
: "${PLUGIN_VERSION:?PLUGIN_VERSION is not set (the router's parameters name it)}"
W=${HPS_W:-/w}
RD=${HPS_R:-/r}
GD=${HPS_G:-/g}
SEEDD=${HPS_SEED:-/seed}
CED=${HPS_CE:-/ce}
# who owns the outputs: numeric, the caller's own, passed in by the builder
: "${HOST_UID:?HOST_UID is not set (the calling user numeric uid)}"
: "${HOST_GID:?HOST_GID is not set (the calling user numeric gid)}"
[[ "$HOST_UID" =~ ^[0-9]{1,10}$ && "$HOST_GID" =~ ^[0-9]{1,10}$ ]] || { echo "HOST_UID and HOST_GID must be numeric (got '$HOST_UID' and '$HOST_GID')" >&2; exit 2; }
((10#$HOST_UID <= 4294967294 && 10#$HOST_GID <= 4294967294)) || { echo "HOST_UID and HOST_GID are out of range" >&2; exit 2; }
[[ "$N" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || { echo "build name '$N' is not a plain name" >&2; exit 2; }
G=$W/gen-$N
B=${BUILD_TMP:-/tmp}/build-$N
R=$B/root
OUT=$W/build-$N
# export_outputs: the outputs to the work directory, owned by the caller; runs at the end of every build, failed or not
export_outputs() {
  local rc=$? f
  trap - EXIT
  set +e
  if [[ -d "$B" ]]; then
    install -d -m 0755 -o "$HOST_UID" -g "$HOST_GID" "$OUT" || rc=1
    for f in "$B"/*; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      install -m 0644 -o "$HOST_UID" -g "$HOST_GID" "$f" "$OUT/${f##*/}" || rc=1
    done
  fi
  exit "$rc"
}
trap export_outputs EXIT
rm -rf "$B"
mkdir -p "$B" "$R"
echo "== rdump the stock root filesystem"
debugfs -R "rdump / $R" "$W/base.p2" 2>&1 | tail -n 2
# rdump gives the symlinks the directory's group: make them root
find "$R" -type l -exec chown -h 0:0 {} +
rm -rf "$R/lost+found"

echo "== chroot prerequisites"
mkdir -p "$R/tmp/lock" "$R/tmp/run" "$R/tmp/state" "$R/seed"
mknod -m 666 "$R/dev/null" c 1 3
mknod -m 666 "$R/dev/zero" c 1 5
mknod -m 666 "$R/dev/urandom" c 1 9
mknod -m 666 "$R/dev/random" c 1 8
cp -a "$SEEDD/25.12.6" "$R/seed/"
mkdir -p "$R/seed/local"
cp "$CED"/*.apk "$R/seed/local/"

SEEDREPO="-X /seed/25.12.6/x86_64/base/packages.adb -X /seed/25.12.6/x86_64/packages/packages.adb -X /seed/25.12.6/targets/x86/64/kmods/6.12.112-1-b4125196ecec75391093e1e2edeba490/packages.adb -X /seed/25.12.6/targets/x86/64/packages/packages.adb"
echo "== apk add: wireguard and the agent's dependencies (feeds, no network)"
chroot "$R" /bin/sh -c "apk --no-network --no-cache --repositories-file /dev/null $SEEDREPO add wireguard-tools kmod-wireguard openssl-util perl perl-io-socket-ssl perl-net-ssleay perlbase-cwd perlbase-encode perlbase-errno perlbase-essential perlbase-fcntl perlbase-file perlbase-findbin perlbase-getopt perlbase-io perlbase-json-pp perlbase-math perlbase-posix perlbase-socket perlbase-storable perlbase-sys perlbase-time" > "$B/apk-1.log" 2>&1 || { tail -n 30 "$B/apk-1.log"; exit 1; }
grep -v "WARNING: opening from cache" "$B/apk-1.log" | tail -n 6

echo "== apk add: the ctrl-exec agent and the openwrt plugin (local files; the package post-install runs)"
chroot "$R" /bin/sh -c "apk --no-network --no-cache --repositories-file /dev/null $SEEDREPO --allow-untrusted add /seed/local/ctrl-exec-agent_${AGENT_VERSION}_x86_64.apk /seed/local/ctrl-exec-plugin-openwrt_${PLUGIN_VERSION}_all.apk" > "$B/apk-2.log" 2>&1 || { tail -n 30 "$B/apk-2.log"; exit 1; }
grep -v "WARNING: opening from cache" "$B/apk-2.log" | tail -n 30

echo "== what the post-install made (before anything of ours)"
ls -la "$R/etc/ctrl-exec-agent" "$R/etc/ctrl-exec-agent/state" "$R/opt/ctrl-exec-scripts" > "$B/postinstall-state.txt" 2>&1 || true
ls "$R/etc/rc.d" | grep -E "ctrl-exec" >> "$B/postinstall-state.txt" || true
cat "$B/postinstall-state.txt"
echo "-- /var/lib/ctrl-exec-agent:"; ls -la "$R/tmp/lib" 2>&1 | head -5 || true
echo "-- user:"; grep ctrl-exec "$R/etc/passwd" "$R/etc/group"

echo "== boot start of the agent and executor is ours: disable their own rc.d links"
chroot "$R" /etc/init.d/ctrl-exec-agent disable
chroot "$R" /etc/init.d/ctrl-exec-executor disable
ls "$R/etc/rc.d" | grep -E "ctrl-exec" || echo "(no ctrl-exec links in rc.d)"

echo "== clean the chroot: seed, devices, tmp"
rm -rf "$R/seed"
rm -f "$R/dev/null" "$R/dev/zero" "$R/dev/urandom" "$R/dev/random"
find "$R/tmp" -mindepth 1 -delete
ls -la "$R/dev" "$R/tmp"

echo "== the router's configuration and scripts"
cp -r --no-preserve=ownership "$RD/${OVERLAY:-overlay}/." "$R/"
chown -R 0:0 "$R/etc/init.d/hps-router-mgmt" "$R/etc/uci-defaults/95-hps-router-key" "$R/usr/libexec/hps-router"
chmod 0755 "$R/etc/init.d/hps-router-mgmt" "$R/etc/uci-defaults/95-hps-router-key" "$R/usr/libexec/hps-router" "$R"/usr/libexec/hps-router/*
if grep -q "^HPS_DIAG='3'" "$G/hps-router.params"; then
  echo "== proof router only (HPS_DIAG=3): the stand-in for request-pairing"
  install -m 0755 -o 0 -g 0 "$RD"/overlay-test/usr/libexec/hps-router/standin-agent "$R/usr/libexec/hps-router/standin-agent"
fi
for f in network firewall dhcp system dropbear; do
  install -m 0600 -o 0 -g 0 "$G/$f" "$R/etc/config/$f"
done
install -d -m 0700 -o 0 -g 0 "$R/etc/dropbear"
install -m 0600 -o 0 -g 0 "$RD"/static/authorized_keys "$R/etc/dropbear/authorized_keys"
install -d -m 0755 -o 0 -g 0 "$R/etc/hps-router"
install -m 0644 -o 0 -g 0 "$G/hps-router.params" "$R/etc/hps-router/params"
# the image says which DNS mode it was built with: HPS_DNS_MODE in /etc/hps-router/params and a banner line
DNS_MODE=$(sed -n "s/^HPS_DNS_MODE='\(.*\)'\$/\1/p" "$G/hps-router.params")
case "$DNS_MODE" in
  cluster) echo " DNS: the cluster's resolver (built with DNS_RESOLVER_KEY_FILE)" >> "$R/etc/banner" ;;
  gateway) echo " DNS: the outside gateway (built with DNS_UPSTREAM=gateway: not under a cluster resolver)" >> "$R/etc/banner" ;;
  dhcp) echo " DNS: from the outside DHCP lease (built with DNS_UPSTREAM=dhcp: not under a cluster resolver)" >> "$R/etc/banner" ;;
  *) echo "inside-build: hps-router.params records no HPS_DNS_MODE" >&2; exit 1 ;;
esac
for s in odhcpd uhttpd; do
  rm -f "$R"/etc/rc.d/S??"$s" "$R"/etc/rc.d/K??"$s"
done
mkdir -p "$R/tmp/lock"
chroot "$R" /etc/init.d/hps-router-mgmt enable
# the agent listens on the tunnel address only
BIND="$(cat "$G/agent.bind")"
sed -i "s|^# bind = 127.0.0.1\$|# HPS initial configuration: the agent listens on the tunnel address only\nbind = $BIND|" "$R/etc/ctrl-exec-agent/agent.conf"
chroot "$R" chown root:ctrl-exec-agent /etc/ctrl-exec-agent/agent.conf
chroot "$R" chmod 640 /etc/ctrl-exec-agent/agent.conf
grep -E "^(port|bind)" "$R/etc/ctrl-exec-agent/agent.conf"

echo "== the openwrt plugin: its own installer (scripts and scripts.conf entries), then the profile it asks for"
chroot "$R" sh /usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt/install.sh > "$B/plugin-install-1.log" 2>&1 || { tail -n 30 "$B/plugin-install-1.log"; exit 1; }
tail -n 12 "$B/plugin-install-1.log"
cat >> "$R/etc/ctrl-exec-agent/agent.conf" <<'EOF'

# The openwrt plugin's profile, as its installer prints it (HPS initial configuration).
[profile openwrt]
# no run_as: the scripts run as root (firewall reload, init scripts, the
# ubus calls of logread, hostapd and rpcd, nft, dmesg, ping, tcpdump, wg
# and the conntrack table need it under OpenWrt's defaults)
# caps: the executor drops every capability of a profile that has none,
# root's too: nft (firewall-show, the network confirm), ping, traceroute
# and tcpdump (reach, capture) and dmesg (kernel-log) then fail with
# "Operation not permitted". CAP_NET_ADMIN reads and loads the nftables
# ruleset, CAP_NET_RAW opens raw sockets, CAP_SYSLOG reads the kernel log
caps = CAP_NET_ADMIN, CAP_NET_RAW, CAP_SYSLOG
no_new_privileges = yes
EOF
chroot "$R" sh /usr/share/ctrl-exec/plugins/ce-agent-plugins/openwrt/install.sh > "$B/plugin-install-2.log" 2>&1 || true
echo "-- installer, second run (no warning expected):"
grep -c -E '^(warn|FAIL)' "$B/plugin-install-2.log" || true
grep -E '^(warn|FAIL)' "$B/plugin-install-2.log" || true
echo "== the allowlist the plugin's installer made is complete (and holds what the parameters require)"
PLUGIN_REQ=$(sed -n "s/^HPS_PLUGIN_REQUIRE_SCRIPTS='\(.*\)'\$/\1/p" "$G/hps-router.params")
bash "$GD/check-allowlist.sh" "$R" "$PLUGIN_REQ"
find "$R/tmp" -mindepth 1 -delete
ls "$R/etc/rc.d" | tr '\n' ' '; echo

echo "== identity audit of the root tree (before the filesystem is made)"
{
  echo "-- private key markers anywhere in the tree"
  grep -rIn -o -E '.{0,40}-----BEGIN [A-Z ]*PRIVATE KEY-----.{0,20}' "$R" || echo "none"
  echo "-- /etc/config/network private_key"
  grep -n private_key "$R/etc/config/network" || echo "no private_key option"
  echo "-- /etc/wireguard"
  ls -la "$R/etc/wireguard" 2>&1 || true
  echo "-- /etc/ctrl-exec-agent"
  ls -la "$R/etc/ctrl-exec-agent" "$R/etc/ctrl-exec-agent/state" 2>&1
  echo "-- agent certificate and key files"
  find "$R/etc" "$R/var" "$R/tmp" "$R/root" -name 'agent.key' -o -name 'agent.crt' -o -name 'ca.crt' -o -name '*.csr' -o -name 'ctrl-exec-dispatchers' 2>/dev/null
  echo "(end of list)"
  echo "-- /etc/dropbear"
  ls -la "$R/etc/dropbear"
  echo "-- dropbear host keys"
  find "$R" -name 'dropbear_*_host_key' || true
  echo "(end of list)"
  echo "-- /root and ssh dirs"
  ls -la "$R/root" "$R/etc/ssh" 2>&1 || true
} > "$B/audit-tree.txt" 2>&1
cat "$B/audit-tree.txt"

echo "== make the ext4 root filesystem"
BLOCKS=$(( $(stat -c %s "$W/base.p2") / 4096 ))
rm -f "$B/new.p2"
mke2fs -q -t ext4 -b 4096 -L rootfs -U ff313567-e9f1-5a5d-9895-3ba130b4a864 -I 256 -N 14000 -m 0 \
  -O ^metadata_csum,^orphan_file,^64bit,uninit_bg -J size=4 -E root_owner=0:0 -d "$R" "$B/new.p2" "$BLOCKS"
e2fsck -fn "$B/new.p2" 2>&1 | tail -n 3
dumpe2fs -h "$B/new.p2" 2>/dev/null | grep -E "Filesystem features|Inode count|Free inodes|Block count|Free blocks|Filesystem UUID|volume name" | tee "$B/fs-summary.txt"
echo "== done"
