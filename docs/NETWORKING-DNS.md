# The cluster as the DNS upstream of its routers

A router that a tenant runs under the cluster (a machine that declares
`provides_network`) has one DNS upstream: the cluster's resolver. The cluster
answers its own domain, hands each segment's domain to the router of that
segment, and sends every other name to the upstream the cluster keeps, if it
keeps one. Who may ask is a list the cluster keeps. Nothing in the generated
files is typed by hand: they are written from the registry.

The names used here are examples: the cluster domain `lab.example`, a segment
`ten-lan` with the domain `ten-lan.lab.example`, a router `ten-edge`, the
documentation networks `192.0.2.0/24`, `198.51.100.0/24` and `203.0.113.0/24`.

## The keys

All are cluster keys, set with `hps-cluster-config set`, and each is optional.

`network_dns_mode`
:   `root` (the default) or `forward`. In `root` the cluster answers its own
    domain and a segment's domain, and sends every other name to
    `network_dns_upstream` when that is set. In `forward` the same holds and
    exactly one upstream must be named: the set is refused with the key's name
    otherwise.

`network_dns_upstream`
:   The servers the resolver asks for names that are not the cluster's own:
    IPv4 addresses, at most four, none loopback, `0.0.0.0` or broadcast. Empty
    (the default): the cluster answers its own names only.

`network_dns_permit`
:   Networks allowed to resolve besides the cluster's own, as `a.b.c.d/n`
    entries, at most 32, none shorter than `/8`, none with host bits set. A
    value that would open the resolver to everyone (`0.0.0.0/0`) is refused.
    Empty (the default): only the cluster's own networks and its routers.

`network_dns_listen`
:   Addresses of the boot server's host, besides the provisioning address, on
    which the resolver also answers. Empty (the default): the provisioning
    address only.

## What is generated

`bin/hps-dns-upstream generate` writes two files into the cluster's services
directory. `dns_regenerate`, the one path that regenerates DHCP and DNS, runs
it, so the files follow every change that path follows.

`dns_servers`
:   The dnsmasq `servers-file`. For each segment (a layout network of kind
    `vxlan` and purpose `workload`) one line `server=/ten-lan.lab.example/<address>`,
    where the address is that of the machine that declares `provides_network`
    and has a leg on the segment: its leased or reserved address on a network
    that is not a segment. Then one `server=<address>` for each
    `network_dns_upstream`. dnsmasq reads the file again at SIGHUP, so a change
    needs no restart.

`dns_permit.nft`
:   An nftables file that drops DNS (UDP and TCP 53) to the resolver's
    addresses from every source that is not permitted: the provisioning
    network, the outside address of each router, and `network_dns_permit`.

A segment with no router gets no forward. A router with no leased or reserved
address on a network outside the segments gets none either. The generator
prints both with the reason. The cluster's own domain is answered by the main
`dnsmasq.conf` (`domain=`, `local=/lab.example/` and the hosts file); a
segment's domain is more specific, so its forward takes the query.

## Checking before it is live

`hps-dns-upstream show` reads the registry and prints what would be written
and why each forward, each missing forward and each permitted source exists.
It writes nothing. `hps-dns-upstream generate --dry-run` prints the same.
Through the operator API: `hps-op --cred FILE hps-dns-upstream show`.

## Where the resolver listens

The resolver is the boot server's dnsmasq. It answers on the provisioning
address. The routers' outside legs are on the external network, which the boot
server is not on, so a router reaches the resolver only on an address of the
boot server's host that `network_dns_listen` names. With the key empty the
resolver is reachable by the provisioning network only, and a router cannot
use it; the router image build refuses in that case.

dnsmasq has no list of permitted sources. Where `network_dns_listen` is set,
the permitted list is enforced by `dns_permit.nft`, which `dns_regenerate`
loads with `nft -f` at every regeneration; if `nft` is not there or fails to
load the file, an error line says that the resolver answers to every source
until it is loaded. dnsmasq also serves TFTP on every address it listens on.

## What is not built

- A resolver of its own on the external network (a service machine beside the
  site firewall and the package repository). The boot server stays off the
  external network; the listen addresses above are what the code supports now.
- Loading `dns_permit.nft` at the start of the boot services: it is loaded
  when `dns_regenerate` runs.
- A regeneration when a router's lease changes by itself. The files are
  rewritten at the next `dns_regenerate` (a workload reserve, create, destroy
  or forget, a host change); until then the old address stands.
- A router whose outside address is fixed in its image and never leased has no
  lease or reservation for the cluster to read, so it gets no forward until one
  is recorded.
- Per-tenant resolver views, DNSSEC, and any record a tenant sets itself.
- The site's gateway needs one forwarder for the cluster domain to the
  resolver's address; that is the site's own change.

## Relied on and not observed on a lab

These come from the dnsmasq manual and have not been seen to run here:

- that a `server=/ten-lan.lab.example/<address>` line in a servers file beats
  `local=/lab.example/` for names under the segment (the manual: more specific
  domains take precedence), and that the file is read again at SIGHUP;
- that `listen-address` with `interface` and `bind-interfaces` listens on both,
  and that no DHCP is offered where no `dhcp-range` matches the address;
- that `filter-AAAA`, set in `dnsmasq.conf`, also removes AAAA answers for the
  routers' clients.

The lab step that shows them: set `network_dns_listen` to an address of the
host on the external network, run `hps-dns-upstream show`, run
`dns_regenerate`, then from a machine behind a router ask the router for a
name of the cluster domain, a name of another segment and an outside name, and
from an address not on the list ask the resolver directly; `hps-log dns`
shows each query and its answer.
