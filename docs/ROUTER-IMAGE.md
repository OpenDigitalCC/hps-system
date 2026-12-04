# The router image

A tenant's router is an OpenWrt image that HPS builds from a parameters file.
The builder is `router-image/` (`build-router.sh`, `inside-build.sh`,
`gen-config.pl`, `ce-packages.sh`); its overlay and static files stay in the
build directory that `ROUTER_BUILD_DIR` names. The examples use the documentation
networks `203.0.113.0/24` for the outside and `192.0.2.0/24` for the segment.

## DNS

The upstream
:   The router's only DNS server is the cluster's resolver (`docs/NETWORKING-DNS.md`).
    `gen-config.pl` reads the cluster key `network_dns_listen` from the key file
    named by `DNS_RESOLVER_KEY_FILE` and takes the address on the router's
    outside network (the `/24` of `WAN_IP`). The build is refused when the key is
    empty or holds no address on that network. The gateway of the outside
    network is not a DNS server of the router.

Names
:   `dns_lan` serves DHCP and DNS on the segment with `domain` and `local` set to
    `<LAN_NAME>.<cluster domain>`, read from the cluster key at build, with
    `expandhosts`. A machine's name is the host name it sends with its DHCP
    request, answered from its lease as `<host>.<domain>`. No `host` or `domain`
    record is written for a machine: `HOSTS` and `EXTRA_NAMES` in the
    parameters refuse the build. The option `ce_dns_domain` carries the same
    domain so that the plugin's `openwrt-dns-domain-change` sees the domain as
    its own and can change or clear it.

A router that is not under a cluster resolver
:   A test or bench router, or one on a cluster with no `network_dns_listen`, is
    built only when its parameters say so: `DNS_UPSTREAM=dhcp`. Its outside leg
    is then a DHCP client (`proto dhcp`, `peerdns 1`): address, gateway and DNS
    come from its outside lease, `WAN_IP` only names it (its tunnel address, its
    reservation), there is no `dns_from_cluster_resolver` rule, and the build
    prints one line saying so. It is never the default. With neither a usable
    `DNS_RESOLVER_KEY_FILE` (readable, with an address on the router's outside
    network) nor `DNS_UPSTREAM=dhcp` the build is refused and the refusal names
    both. Giving both is refused too. The image records the mode it was built
    with: `HPS_DNS_MODE='cluster'` or `'dhcp'` in `/etc/hps-router/params`, and
    a line of `/etc/banner`.

The outside instance
:   `dns_wan` answers the router's own domain on the outside leg and has no
    upstream, so any other name is refused there.

## Firewall

The rule `dns_from_cluster_resolver` admits TCP and UDP 53 on the outside zone
from the address of the cluster's resolver only. It replaces a rule typed by
hand for one source. The rules for the web source (`WEB_FROM`) are as before.

## The ctrl-exec packages

The agent and plugin versions are parameters of the router: `AGENT_VERSION` and
`PLUGIN_VERSION`. `ce-packages.sh` takes them from what the package repository
holds, `<seed>/<agent version>/` and `<seed>/plugins-<plugin version>/`, and
checks each file against the checksum the repository holds for it (its own
`.sha256`, else the `SHA256SUMS` of the directory). A version the repository
does not hold, a file with no checksum or a mismatch refuses the build. The
plugin's own installer writes the `scripts.conf` entries of the scripts it
ships, so the plugin version decides which `openwrt-dns-*` scripts the router
has. The seed directory is `CE_SEED`.

## Putting a ctrl-exec version into the seed

`router-image/ce-seed-add.sh [--dry-run] plugin|agent VERSION SOURCEDIR SEED`
copies one version from a release directory (for the plugin, the ctrl-exec
project's `plugins/dist`, read only) into the layout above:
`<SEED>/plugins-<version>/` or `<SEED>/<version>/`. Each file is checked against
the `.sha256` beside it before anything is copied; a mismatch, a file with no
checksum, a version the source does not hold (the router's package must be
there) or a seed file of that name that differs refuses the whole add. The seed
gets a `SHA256SUMS` for the version. `--dry-run` prints what would be copied.
It makes no network call. Example: `ce-seed-add.sh plugin 0.3.24 <release dir>
<seed>`; then set `PLUGIN_VERSION=0.3.24` in the router's parameters.

## What the next build needs from an operator

1. In the router's parameters file: remove `HOSTS` and `EXTRA_NAMES`; add
   `DNS_RESOLVER_KEY_FILE` (the file of the cluster key `network_dns_listen`), or
   `DNS_UPSTREAM=dhcp` for a router that is not under a cluster resolver,
   `AGENT_VERSION` and `PLUGIN_VERSION`. The repository holds a verified copy of
   plugins 0.3.23; the agent version is the one the repository holds for the
   agent.
2. In the cluster: `network_dns_listen` set to an address of the boot server's
   host on the router's outside network, and that address reachable from the
   router. Without it the build is refused. The boot server must also have
   `nft` (package `nftables`; the `hps-container` Dockerfile does not list it
   yet): without it dnsmasq does not listen on that address at all.
3. In the cluster: `network_dns_permit` holding the outside network, or the
   router's outside address (a router that declares `provides_network` and has
   a leased or reserved address is permitted by itself).
4. The builder run from the repository copy, with `ROUTER_BUILD_DIR` naming the
   directory that holds `overlay/`, `static/` and `qcow2.pl`; the build needs
   the stock OpenWrt image, the seed repository and a container with
   `e2fsprogs`, as before.
5. After the image runs: the site's gateway forwards the cluster domain to the
   resolver's address, and `hps-dns-upstream show` lists a forward for the
   segment.

## Relied on and not observed

- That OpenWrt's dnsmasq init ignores the unknown option `ce_dns_domain`.
- That the plugin 0.3.23 `openwrt-dns-domain-change` recognises the marker as
  its own (read from the plugin's source, not run).
- That a `proto dhcp` outside leg with `peerdns 1` gives the router its lease's DNS server (`DNS_UPSTREAM=dhcp`), and that the outside network's DHCP gives it a lease at all.
- That `list dns` on a static interface reaches `/tmp/resolv.conf.d/resolv.conf.auto`
  and so the `dns_lan` instance, as the gateway's address did.

The lab step that shows them: build one proof router on the lab cluster with
the key set, then on it `uci show dhcp`, `cat /tmp/resolv.conf.d/resolv.conf.auto`,
and from a machine behind it resolve an outside name and a name of another
segment; then run `openwrt-dns-domain-change.sh set --preview` through the
agent and read that it is not refused.

Not changed: the second dnsmasq instance on the outside leg is not in the form
that `openwrt-dns-serve-change` makes (an instance named `ceserve_<zone>`), and
the plugin holds that script until it is proved on a router of this kind.
