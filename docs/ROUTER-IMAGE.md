# The router image

A tenant's router is an OpenWrt image that HPS builds from a parameters file.
The builder is `router-image/` (`build-router.sh`, `inside-build.sh`,
`gen-config.pl`, `ce-packages.sh`, `ce-seed-add.sh`, `check-allowlist.sh`); its overlay and static files stay in the
build directory that `ROUTER_BUILD_DIR` names. The examples use the documentation
networks `203.0.113.0/24` for the outside and `192.0.2.0/24` for the segment.

## Where a build is made, and who owns what it leaves

`inside-build.sh` runs as root in the build container, with the work directory (`<ROUTER_BUILD_DIR>/work`) bound read-write as `/w`.
It makes the whole tree (the root of the stock image, the packages, the configuration, `new.p2`) in the container's own
temporary space (`BUILD_TMP`, `/tmp`), which goes with the container, and copies out to `/w/build-<name>` only the
outputs: the regular files beside the tree (`new.p2`, the logs `apk-1.log`, `apk-2.log`, `plugin-install-1.log`,
`plugin-install-2.log`, `postinstall-state.txt`, `audit-tree.txt`, `fs-summary.txt`). Each is made with the owner
`HOST_UID:HOST_GID`, the calling user's numeric uid and gid, which `build-router.sh` passes in (`-e HOST_UID=$(id -u) -e
HOST_GID=$(id -g)`); the script refuses a build with either missing or not a whole number. The copy is made when the script
ends, so a failed build leaves its logs, owned by the user too. A build leaves no root-owned path on the host (an earlier
build left a root-owned tree of about 247 MB under `work/build-<name>`, which the user could not remove; the scripts remove
nothing of the host's: such a tree is removed by an administrator). A build that stops early leaves its logs and no
`new.p2`; the `new.p2` of an earlier build stays until a build ends well. The test `scripts/tests/test_router_inside_build_ownership.bats` runs the real script with the tools that need root as shims
and reads from them which owner each path under the work directory was made with.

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
:   A test or bench router, one on a cluster with no `network_dns_listen`, or one
    whose outside gateway answers DNS, is built only when its parameters say so:
    `DNS_UPSTREAM=dhcp` (the outside lease's DNS) or `DNS_UPSTREAM=gateway` (the
    outside gateway, `WAN_GW`, answers). There is no `dns_from_cluster_resolver`
    rule, and the build prints one line saying so. It is never the default. With
    neither a usable `DNS_RESOLVER_KEY_FILE` (readable, with an address on the
    router's outside network) nor `DNS_UPSTREAM` the build is refused and the
    refusal names the ways. A key file together with `DNS_UPSTREAM` is refused too.
    The image records the mode it was built with: `HPS_DNS_MODE` (`cluster`,
    `dhcp` or `gateway`) in `/etc/hps-router/params`, and a line of `/etc/banner`.

The outside leg
:   How the outside leg gets its address is `WAN_PROTO`, apart from where its DNS
    comes from. `static` (the default) is `WAN_IP`, a `/24` and `WAN_GW`; `dhcp`
    takes address and gateway from a lease, and `WAN_IP` then only names the router
    (its tunnel address, its reservation at the cluster). The DNS upstream is set
    on either leg: the cluster's resolver (on a `dhcp` leg with `peerdns 0`), the
    gateway (a static leg only: a `dhcp` leg does not know it), or the lease's
    DNS (`DNS_UPSTREAM=dhcp`, a `dhcp` leg only: a static leg has no lease). The
    pairs that cannot work are refused with the choice named. `DNS_UPSTREAM=dhcp`
    with `WAN_PROTO` left out takes `dhcp`, as it did before the two were separated;
    a router that is to keep a static address states `WAN_PROTO=static`.

DHCP reservations
:   `DHCP_RESERVE` is a comma list of `<mac>=<ip>` or `<name>=<ip>`: a machine
    keeps its address, by the MAC it has or by the host name it sends with its
    DHCP request (a `config host` entry). It is a reservation of an address and
    it is not a name record: the names of the machines still come from their
    leases (`domain` and `local` above). `HOSTS` and `EXTRA_NAMES` were fixed name
    records (a `config domain` entry for each name, whatever the machine is or
    does) and stay refused. Each address must be on the segment, not the
    router's own, with no repeat of a MAC, a name or an address. The MAC is the
    key that does not depend on what the machine calls itself. OpenWrt's dnsmasq
    may also publish the name and address of a reservation that carries both (a
    name reservation), which is not observed here: a reservation by MAC carries
    no name and publishes none.

One dnsmasq instance
:   The router runs one instance, `dns_lan`. It answers on the lan and on the
    tunnel interface `wg_hps` (the firewall rule `Mgmt-dns-from-manager` admits
    DNS there from `TUNNEL_PEER_IP` only). It answers on the outside leg only
    when `DNS_ALLOW_FROM` names a source (see Firewall); otherwise it lists
    `wan` in `notinterface`. There is no second instance for the outside leg.

## Firewall

The rule `dns_from_cluster_resolver` admits TCP and UDP 53 on the outside zone
from the address of the cluster's resolver (cluster mode only).
`DNS_ALLOW_FROM` names the one further source admitted for DNS on the outside
zone: an IPv4 address or network (`a.b.c.d` or `a.b.c.d/n`; an address is taken as
`/32`). More than one source is refused, because ctrl-exec's
`openwrt-dns-serve-change` allows one serve per zone and the router has one
instance. The source gets the rule `ceserve_wan` (TCP and UDP 53, the source in
`src_ip`, marked `ce_managed openwrt-dns-serve`), and the instance `dns_lan`
then lists `lan`, `wan` and `wg_hps` as interfaces and carries the state that
`openwrt-dns-serve-change allow --zone wan --src-ip <source>` leaves
(`ce_serve_src_wan`, `ce_serve_cut_wan`, `ce_serve_nif_wan`,
`ce_serve_add_wan`), so the plugin sees the serve as its own. `localservice`
stays on, because the source lies inside the outside network (a static address
and netmask). Never everyone: `0.0.0.0`, broadcast, a prefix shorter than `/8`,
host bits set in a network, an octet above 255 and a repeat are refused, each
naming the entry.
The management network is `WEB_FROM`: it is admitted for DNS (`dns_from_lan125`)
and for TCP 80 and 443 to the segment (`web_to_segment`), and the tunnel from
`MGMT_SRC_IP` (`Wan-wg-hps-from-manager-host`) is as it always was.

A parameter the generator does not read (a misspelt name) is refused and named,
so that it cannot lose its effect silently.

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

After the plugin's own installer (`install.sh`) has run in the image, the build runs
`check-allowlist.sh`: every script the installer's `SCRIPTS` list names must have a
`scripts.conf` entry (`profile=openwrt`) and an executable file, and so must every
name in `PLUGIN_REQUIRE_SCRIPTS` (a comma list, for example
`openwrt-dns-alias-change`). A name the plugin version built in does not ship refuses
the build, naming it. Plugin 0.3.25's `install.sh` allowlists `openwrt-dns-alias-change`
among its scripts (read from its source and run into a scratch root; the build runs the
same installer in the image). The package's own post-install activates nothing: the
allowlist comes from `install.sh`, which this builder runs.

## Putting a ctrl-exec version into the seed

`router-image/ce-seed-add.sh [--dry-run] plugin|agent VERSION SOURCEDIR SEED`
copies one version from a release directory (for the plugin, the ctrl-exec
project's `plugins/dist`, read only) into the layout above:
`<SEED>/plugins-<version>/` or `<SEED>/<version>/`. Each file is checked against
the `.sha256` beside it before anything is copied; a mismatch, a file with no
checksum, a version the source does not hold (the router's package must be
there) or a seed file of that name that differs refuses the whole add. The seed
gets a `SHA256SUMS` for the version. `--dry-run` prints what would be copied.
It makes no network call. Example: `ce-seed-add.sh plugin 0.3.29 <release dir>
<seed>`; then set `PLUGIN_VERSION=0.3.29` in the router's parameters. The agent is added the
same way (`ce-seed-add.sh agent 0.14.27 <core dist> <seed>`, then `AGENT_VERSION=0.14.27`).

From plugins 0.3.29, `openwrt-dns-host-change` (`add` and `remove`) rolls back on its own
unless `openwrt-network-confirm confirm dns_host` follows within the window (60 s by default).
Nothing in this repository calls `openwrt-dns-host-change`; a script or runbook outside it that
does needs the confirm line before the router takes 0.3.29.

## What the next build needs from an operator

1. In the router's parameters file: remove `HOSTS` and `EXTRA_NAMES`; add
   `DNS_RESOLVER_KEY_FILE` (the file of the cluster key `network_dns_listen`), or
   `DNS_UPSTREAM=dhcp` or `DNS_UPSTREAM=gateway` for a router that is not under a cluster
   resolver (and `WAN_PROTO` where the leg is not static), `DNS_ALLOW_FROM` and
   `DHCP_RESERVE` where wanted, `PLUGIN_REQUIRE_SCRIPTS` for allowlist entries the
   image must hold,
   `AGENT_VERSION` and `PLUGIN_VERSION`. The repository holds a verified copy of
   plugins 0.3.23; the agent version is the one the repository holds for the
   agent.
2. For a router under the cluster resolver, in the cluster: `network_dns_listen` set to an address of the boot server's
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
- That the outside gateway answers DNS (`DNS_UPSTREAM=gateway`), as it did for the image this replaces.
- That OpenWrt's dnsmasq does not publish a name for a reservation by host name beyond the lease. A reservation that carries a name and an address may be written to the hosts it serves; one by MAC carries no name.
- That `list dns` on a static interface reaches `/tmp/resolv.conf.d/resolv.conf.auto`
  and so the `dns_lan` instance, as the gateway's address did.

The lab step that shows them: build one proof router on the lab cluster with
the key set, then on it `uci show dhcp`, `cat /tmp/resolv.conf.d/resolv.conf.auto`,
and from a machine behind it resolve an outside name and a name of another
segment; then run `openwrt-dns-domain-change.sh set --preview` through the
agent and read that it is not refused.

The outside leg is served by the one instance `dns_lan`, in the state that
`openwrt-dns-serve-change allow --zone wan --src-ip <source>` (plugins 0.3.26)
leaves. The tests read the generated files only: that the plugin reads this
state back, and that a running router answers the allowed source on wan and the
manager through the tunnel, is not shown by them.
