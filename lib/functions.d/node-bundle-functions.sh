# shellcheck shell=bash
#===============================================================================
# The node bundle, served by the IPS (plan step 2, docs/BUNDLE.md).
#
# A node booted from the stock starter runs nothing of HPS until it asks. It
# fetches one bootstrap script and one archive, the bundle, from the IPS
# (boot_manager.sh cmd=node_bootstrap, cmd=node_bundle), plus its package list
# and its sysadmin key (cmd=node_packages, cmd=node_sysadmin_keys). All of it is
# plain HTTP on the provisioning network; nothing here is secret.
#
# The archive is built from the tree on every request: a tar of node-manager/bundle
# (init, adapter, allowlist, bootstrap.sh) with the node scripts of the tree
# beside it, so a script changed on the IPS is in the next bundle a node fetches.
# The build is deterministic (sorted, fixed time and owner), so the same tree gives
# the same bytes and the same bundle id.
#===============================================================================

# One OpenSSH public key per line, no options in front of it. The node checks
# the same shape (node-manager/bundle/init, KEY_RE).
NODE_KEY_RE='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+( [^[:cntrl:]]*)?$'

# _node_tree_base [base]: the tree to build from (default: this system).
_node_tree_base() {
  local base="${1:-}"
  [[ -n "$base" ]] || base="$(hps_get_config system_base)" || return 1
  printf '%s\n' "$base"
}

# node_bundle_tar [base] [variant]
# The node bundle, a gzip-compressed tar, on stdout. The variant is node (the default) or layer, the bundle of the
# bootstrap layer (node_bundle_variant says which a host gets; _layer_bundle_tar builds it, docs/BOOTSTRAP.md "The
# layer's bundle"). What follows is the node variant.
#   bundle/*                       as they are (init, role, adapter/, allowlist, bootstrap.sh, actions/)
#   nixos-26/scripts/*             as actions/*       (the node actions, not forked)
#   nixos-26/plugins/*             as plugins/*       (the monitoring checks, as they are)
#   apparmor/*                     as apparmor/*      (the libvirt profile texts the pinned
#                                  images' nix module reads as well)
#   plugins/hps-node/hps-node.sh   as actions/hps-node
#   nixos-26/boot/hps-pair.sh      as lib/hps-pair   (the existing pairing flow)
#   nixos-26/boot/hps-{time,iscsi-name,md-event,shutdown-storage}.sh
#                                  as lib/hps-*      (what the pinned images run as units; the
#                                  starter node runs the same files, docs/BUNDLE.md)
# Returns 1 with a log line when the tree has no bundle.
node_bundle_tar() {
  local base nm
  base="$(_node_tree_base "${1:-}")" || return 1
  case "${2:-node}" in
    node) ;;
    layer)
      _layer_bundle_tar "$base"
      return
      ;;
    *)
      hps_log error "node_bundle_tar: no bundle variant '${2}'"
      return 1
      ;;
  esac
  nm="${base}/node-manager"
  if [[ ! -x "${nm}/bundle/init"|| ! -f "${nm}/bundle/allowlist" ]]; then
    hps_log error "node_bundle_tar: ${nm}/bundle has no init or allowlist"
    return 1
  fi
  tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='go-w,a-s' -cf - \
    --transform='s,^scripts\(/\|$\),actions\1,' \
    --transform='s,^hps-node\.sh$,actions/hps-node,' \
    --transform='s,^\(hps-[a-z-]*\)\.sh$,lib/\1,' \
    -C "${nm}/bundle" . \
    -C "${nm}/nixos-26" scripts plugins \
    -C "${nm}" apparmor \
    -C "${nm}/nixos-26/boot" hps-pair.sh hps-time.sh hps-iscsi-name.sh hps-md-event.sh hps-shutdown-storage.sh \
    -C "${nm}/plugins/hps-node" hps-node.sh \
    | gzip -n
}

# node_bundle_from_this_machine <address>: succeeds when the address a request came from is one of this machine's own. The
# boot server runs only on a layer host (a container with the host's network, docs/BOOTSTRAP.md), so a request from one of
# its own addresses, the service address or the layer's, is the layer host that holds it. The boot server cannot name that
# host by MAC: the neighbour table has no entry for a local address, so the registry finds no record.
node_bundle_from_this_machine() {
  local from="${1:-}"
  [[ -n "$from" ]] || return 1
  ip -o addr show 2> /dev/null | awk -v a="$from" '{ sub(/\/.*/, "", $4); if ($4 == a) found = 1 } END { exit !found }'
}

# node_bundle_variant <type> <os_id> [from]: the variant of the bundle a host gets, node or layer. A host whose registered TYPE has
# the word BSL (the bootstrap layer of a disk host) gets the layer's bundle, and so does one registered with the Debian OS
# (the deployment boot, os_id x86_64:debian:13): both run the layer. So does a request from an address of the boot server's
# own machine (from, the CGI's REMOTE_ADDR): the layer host that holds the boot server.
node_bundle_variant() {
  local type="${1:-}" os_id="${2:-}" from="${3:-}"
  if [[ ",${type}," == *,BSL,* || "$os_id" == *:debian:* ]] || node_bundle_from_this_machine "$from"; then
    printf 'layer\n'
  else
    printf 'node\n'
  fi
}

# _bundle_list <file>: the names in a list file, one a line (blank lines and # comments skipped)
_bundle_list() {
  sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$1"
}

# _layer_bundle_tar <base>
# The bundle of the bootstrap layer, a gzip-compressed tar, on stdout. The same machinery as the node bundle (one tar built
# from the tree on each request, sorted, fixed time and owner), with the content a Debian layer host needs:
#   init, allowlist, monitor-allowlist, defaults, rollback-on-failure, units/*, network/*, lib/hps-conf.sh, lib/hps-log-forward, lib/hps-log-send   from bootstrap/
#   actions/<name>              bootstrap/scripts/*, the node scripts named in bootstrap/node-scripts (from
#                               node-manager/nixos-26/scripts), hps-state, hps-dhcp-guard, hps-ips-launch and bundle-refresh
#   plugins/<check>             the layer's usage checks, from node-manager/nixos-26/plugins (not the zpool ones: no pool); actions/nagios-check is the node bundle's
#   lib/perl/HPS/...            the modules named in bootstrap/perl-modules
#   bootstrap.sh, adapter/debian.sh, lib/init-common   from node-manager/bundle/ (the node bundle's own)
# Returns 1 with a log line when the tree lacks any of it.
_layer_bundle_tar() {
  local base="$1" nm="$1/node-manager" b="$1/bootstrap" st rc=0 f
  for f in "$b/init" "$b/allowlist" "$b/monitor-allowlist" "$b/defaults" "$b/rollback-on-failure" "$b/lib/hps-conf.sh" "$b/lib/hps-log-forward" "$b/lib/hps-log-send" "$b/node-scripts" "$b/perl-modules" \
    "$nm/bundle/bootstrap.sh" "$nm/bundle/adapter/debian.sh" "$nm/bundle/lib/init-common" "$nm/bundle/actions/bundle-refresh" "$nm/bundle/actions/nagios-check"; do
    if [[ ! -f "$f" ]]; then
      hps_log error "layer bundle: ${f} is missing"
      return 1
    fi
  done
  st="$(mktemp -d /tmp/layer-bundle.XXXXXX)" || return 1
  (
    umask 022
    set -e
    local n m
    chmod 0755 "$st"
    mkdir -p "$st/actions" "$st/adapter" "$st/lib/perl/HPS" "$st/units" "$st/network" "$st/plugins"
    cp -p "$b/init" "$b/allowlist" "$b/monitor-allowlist" "$b/defaults" "$b/rollback-on-failure" "$st/"
    cp -p "$nm/bundle/bootstrap.sh" "$st/bootstrap.sh"
    cp -p "$nm/bundle/adapter/debian.sh" "$st/adapter/debian.sh"
    cp -p "$nm/bundle/lib/init-common" "$b/lib/hps-conf.sh" "$b/lib/hps-log-forward" "$b/lib/hps-log-send" "$st/lib/"
    cp -p "$nm/bundle/actions/bundle-refresh" "$st/actions/bundle-refresh"
    cp -p "$nm/bundle/actions/nagios-check" "$st/actions/nagios-check"
    for n in check_cpu check_net check_diskio check_fs check_swap_use check_sensors check_vms check_guest_nics; do
      [[ -f "$nm/nixos-26/plugins/$n" ]] || { echo "layer bundle: check $n is not in nixos-26/plugins" >&2; exit 1; }
      cp -p "$nm/nixos-26/plugins/$n" "$st/plugins/$n"
    done
    for f in "$b"/scripts/*; do
      if [[ -f "$f" ]]; then cp -p "$f" "$st/actions/${f##*/}"; fi
    done
    while IFS= read -r n; do
      [[ -f "$nm/nixos-26/scripts/$n" ]] || { echo "layer bundle: node script $n is not in nixos-26/scripts" >&2; exit 1; }
      cp -p "$nm/nixos-26/scripts/$n" "$st/actions/$n"
    done < <(_bundle_list "$b/node-scripts")
    cp -p "$base/bin/hps-state" "$st/actions/hps-state"
    cp -p "$base/bin/hps-dhcp-guard" "$st/actions/hps-dhcp-guard"
    cp -p "$nm/nixos-26/boot/hps-ips-launch.sh" "$st/actions/hps-ips-launch"
    while IFS= read -r m; do
      f="$base/lib/perl/${m//::/\/}.pm"
      [[ -f "$f" ]] || { echo "layer bundle: module $m is not in lib/perl" >&2; exit 1; }
      mkdir -p "$st/lib/perl/$(dirname "${m//::/\/}")"
      cp -p "$f" "$st/lib/perl/${m//::/\/}.pm"
    done < <(_bundle_list "$b/perl-modules")
    for f in "$b"/units/*; do
      if [[ -f "$f" ]]; then cp -p "$f" "$st/units/${f##*/}"; fi
    done
    for f in "$b"/network/*; do
      if [[ -f "$f" ]]; then cp -p "$f" "$st/network/${f##*/}"; fi
    done
    tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='go-w,a-s' -cf - -C "$st" . | gzip -n
  ) || rc=$?
  rm -rf "$st"
  if ((rc != 0)); then
    hps_log error "layer bundle: the build failed (exit $rc)"
    return 1
  fi
  return 0
}

# node_apkovl_tar [base]
# The overlay an Alpine starter node's stock initramfs fetches (apkovl= on its kernel
# line, docs/BUNDLE.md "The hook" on Alpine): a gzip-compressed tar of
# node-manager/apkovl-alpine, on stdout. A world file (what the initramfs installs from
# the IPS repository at boot), the marker that makes the stock init add its default boot
# services, OpenRC's "local" service in the default runlevel and the one script it runs
# (the hook that fetches node_bootstrap). Deterministic, like the bundle. No secret.
node_apkovl_tar() {
  local base src
  base="$(_node_tree_base "${1:-}")" || return 1
  src="${base}/node-manager/apkovl-alpine"
  if [[ ! -f "${src}/etc/local.d/hps-bootstrap.start" || ! -f "${src}/etc/apk/world" ]]; then
    hps_log error "node_apkovl_tar: ${src} has no etc/local.d/hps-bootstrap.start or etc/apk/world"
    return 1
  fi
  tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='go-w,a-s' -cf - -C "$src" . | gzip -n
}

# node_bootstrap_script [base]: the bootstrap script, on stdout.
node_bootstrap_script() {
  local base
  base="$(_node_tree_base "${1:-}")" || return 1
  if [[ ! -r "${base}/node-manager/bundle/bootstrap.sh" ]]; then
    hps_log error "node_bootstrap_script: ${base}/node-manager/bundle/bootstrap.sh is missing"
    return 1
  fi
  cat "${base}/node-manager/bundle/bootstrap.sh"
}

# node_role_packages <os_id> <type> [base] [resources]
# The store paths of the packages a node of this OS and role gets, one per line.
# <type> is the registry TYPE (a comma list such as SCH,TCH). The names come
# from lib/starter/<os>.roles (plain data: ROLE: name name; the role * is every
# node), each resolved to a store path through the repository's own manifest
# (packages/<os>/<version>/manifest.json, "roots"), so the answer is exactly
# what the repository holds. A name the repository does not hold is an error
# naming it, never a silent omission.
node_role_packages() {
  local os_id="${1:-}" type="${2:-}" base res os ver roles manifest
  [[ "$os_id" =~ ^[^:]+:([a-z]+):([0-9][0-9A-Za-z.-]*)$ ]] || {
    hps_log error "node_role_packages: os_id '${os_id}' is not arch:os:version"
    return 1
  }
  os="${BASH_REMATCH[1]}"
  ver="${BASH_REMATCH[2]}"
  base="$(_node_tree_base "${3:-}")" || return 1
  res="${4:-}"
  [[ -n "$res" ]] || res="$(hps_get_config resources)" || return 1
  roles="${base}/lib/starter/${os}.roles"
  manifest="${res}/packages/${os}/${ver}/manifest.json"
  if [[ ! -r "$roles" ]]; then
    hps_log error "node_role_packages: no role list ${roles}"
    return 1
  fi
  if [[ ! -r "$manifest" ]]; then
    hps_log error "node_role_packages: no package repository for ${os} ${ver} (${manifest}): run hps-starter sync ${os}"
    return 1
  fi
  local names name path missing=""
  names="$(awk -v types=",${type}," '
    { sub(/#.*/, ""); }
    /^[A-Za-z*][A-Za-z0-9_]*:/ {
      role = $1; sub(/:$/, "", role)
      if (role == "*" || index(types, "," role ",") > 0) for (i = 2; i <= NF; i++) print $i
    }' "$roles" | awk '!seen[$0]++')"
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    path="$(jq -r --arg n "$name" '.roots[$n] // empty' "$manifest")" || return 1
    if [[ -z "$path" ]]; then
      missing="${missing:+$missing }${name}"
      continue
    fi
    if [[ "$os" == alpine ]]; then
      # apk resolves versions itself: the node gets names. A local package (the
      # agent: no Alpine signature) is marked, so that the node installs it
      # from the local repository knowing so (adapter/alpine.sh pkg_add).
      if [[ "$path" == local/* ]]; then printf 'local/%s\n' "$name"; else printf '%s\n' "$name"; fi
      continue
    fi
    printf '%s\n' "$path"
  done <<< "$names"
  if [[ -n "$missing" ]]; then
    hps_log error "node_role_packages: the ${os} ${ver} repository does not hold: ${missing} (hps-starter sync ${os}; the package list lib/starter/${os}.packages)"
    # the same words to stderr: the CGI gives them to the node, which prints them
    printf 'the %s %s repository does not hold: %s\n' "$os" "$ver" "$missing" >&2
    return 1
  fi
  return 0
}

# node_sysadmin_keys [config_base]
# The public keys of the installation's sysadmin, from <config>/sysadmin_authorized_keys
# (OpenSSH authorized_keys lines, written by the installer or the operator).
# Only well-formed lines without options are given. Returns 1 when there is
# none; a public key is not a secret.
node_sysadmin_keys() {
  local cfg="${1:-}" f out
  [[ -n "$cfg" ]] || cfg="$(hps_get_config config_base)" || return 1
  f="${cfg}/sysadmin_authorized_keys"
  [[ -r "$f" ]] || return 1
  out="$(grep -E "$NODE_KEY_RE" "$f")" || return 1
  printf '%s\n' "$out"
}
