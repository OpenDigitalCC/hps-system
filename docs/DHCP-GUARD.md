# DHCP guard

A second DHCP server on the provisioning network can answer a node's boot
request before the IPS does, and so take the node: the node boots what that
server tells it to boot, not what the IPS serves. On 18 Nov 2026 a switch lost
its port separation and joined the provisioning network to a home LAN; the
router's DHCP server and the IPS (which is `dhcp-authoritative`) both answered
clients there.

The guard looks for such a server, opens an issue that names its address and
MAC, and, when the operator asks for it, also keeps this IPS from leasing to
machines it has not recorded while the other server is there.

Unknown machines are a designed path: the IPS answers them, they boot and wait
for pairing, and are then audited. The guard changes that only in mode
`enforce`, which is opt-in.

## What runs

`bin/hps-dhcp-guard loop`, supervisor program `hps-dhcp-guard`, root. Every
`dhcp_guard_interval_seconds` it sends one probe, compares the answers with the
IPS's own address and the allow list, and acts on the result.

The probe
:   One DHCPDISCOVER, broadcast out of the cluster's DHCP interface
    (`network_dhcp_iface`) from UDP port 68, with the BROADCAST flag set and the
    fixed, locally administered client MAC `02:48:50:53:00:01`. It listens
    3 seconds for DHCPOFFERs that carry its transaction id. The server of an
    offer is its option 54 (server identifier), else the address the packet came
    from. A server is foreign when it is neither `network_dhcp_ip` nor in
    `dhcp_guard_allow`. Core Perl only: `Socket`, `SO_BROADCAST`, `SO_REUSEADDR`
    and `SO_BINDTODEVICE`. The probe asks for an offer and never accepts one, so
    no lease is taken.

The probe is not answered by this IPS
:   `create_config_dnsmasq` writes `dhcp-host=02:48:50:53:00:01,ignore`, so the
    IPS's own dnsmasq stays silent to it.

The MAC of the stray server
:   An offer is a broadcast and a UDP socket does not show the sender's MAC. The
    guard sends one datagram to the server's address so that the kernel resolves
    it, then reads `/proc/net/arp`. A server behind a router has no MAC on this
    link; the issue then names its address only.

## The keys

All three are cluster keys (`docs/CLUSTER-CONFIG.md`, `docs/REGISTRY-KEYS.md`),
read afresh every tick.

`dhcp_guard`
:   `report` (the default), `enforce` or `off`. Any other value is logged and
    `report` is used.

`dhcp_guard_interval_seconds`
:   Seconds between probes. Default 60; 10 to 86400; 0 idles the loop (no probe,
    and a guard the IPS started with is released).

`dhcp_guard_allow`
:   DHCP servers expected on the network besides the IPS, IPv4 addresses
    separated by commas and/or spaces. Default empty.

The modes:

`report`
:   Probe, open and resolve issues. dnsmasq's configuration is never changed and
    dnsmasq is never restarted. `<services>/dhcp_guard.conf` is always the
    comment-only form.

`enforce`
:   As `report`, and while a foreign server is present dnsmasq answers only
    machines the cluster has recorded. `<services>/dhcp_guard.conf` holds
    `dhcp-ignore=tag:!known`, and a change of that file restarts dnsmasq through
    supervisor (`supervisorctl restart dnsmasq`, as `supervisor_restart_service`).
    `known` is dnsmasq's tag for a client with a `dhcp-host` entry or a line in
    `dhcp_addresses`; `build_dhcp_addresses_file` writes one for every registered
    host and every workload NIC. A machine the cluster has not recorded, a new node
    waiting to pair included, gets no answer from this IPS while the guard holds.

`off`
:   No probe. A guard left over from `enforce` is released. Issues that are open
    stay open until resolved by hand.

## States

`dhcp_guard.conf` is included by dnsmasq.conf (`conf-file=`). The guard owns it.

Start
:   The config generator writes it guarded in mode `enforce`, released in `report`
    and `off`. The first clean probe releases a guard that no foreign server set.

Guard
:   One probe that hears a foreign server guards at once (`enforce`).

Release
:   3 consecutive clean probes after a foreign server was heard. A probe that
    could not run neither counts as clean nor breaks the run.

Cannot probe
:   A probe that could not run (no interface, no address, send failed, port 68
    taken) changes nothing and is counted. After 3 in a row the guard opens issue
    `dhcp-guard-blind`, keyed by interface; a probe that runs resolves it. This
    issue is raised in `report` and `enforce`, not in `off`. When the IPS started
    guarded (`enforce`), it is still answering only recorded machines while the
    guard cannot probe.

A rewrite of `dnsmasq.conf` while the IPS runs (`dns_regenerate` after a workload
name change) leaves `dhcp_guard.conf` as it is.

## The issues

Foreign server
:   Kind `dhcp-foreign-server`, key `dhcp-foreign-server:<server address>`.
    Severity `urgent` in `enforce`, `warning` in `report`. Fields: `server`,
    `iface`, `offered` (the address it offered), `mac` when known. The summary
    says the server can answer a node's boot request before this IPS does and
    names its address and MAC. The guard adds to the issue at every probe that
    hears the server (`seen`). It resolves the issue after 3 consecutive clean
    probes, by `dhcp-guard`.

Cannot probe
:   Kind `dhcp-guard-blind`, key `dhcp-guard-blind:<iface>`, severity `warning`.

Each change of state is also one syslog line (tag `hps`, kind `service`, subject
`hps-dhcp-guard`): `tripped` (guarded), `cleared` (released), `failed` (cannot
probe), `ok` (probing again). A new foreign server logs a `warning` line.

## Reading it: status and probe

    hps-dhcp-guard status
    hps-dhcp-guard probe [--iface IF] [--own-ip IP] [--allow IP,...] [--timeout S]

`status` prints the mode, interval, allow list, interface and own address, then
the state (`GUARDED` or `released`), what `dhcp_guard.conf` holds, the last probe
and its result, the clean probes in a row against the number that releases (3 once a
foreign server was heard, else 1), the probes that could not run in a row, whether
the guard cannot probe, whether a dnsmasq restart is pending, and each foreign
server with its MAC, the address it offered and when it was first and last heard.

`probe` sends one probe and changes nothing else. It prints the offers and exits
0 (no foreign server), 1 (a foreign server answered) or 2 (the probe could not
run).

## When the issue appears

1. `hps-issues show <id>`: the stray server's address and, when known, its MAC
   and the interface it was heard on.
2. Find it by the MAC (the switch's MAC table) or by the address, and remove it
   from the provisioning network: a router's DHCP service, a second port joined to
   the network, a lost port separation.
3. When the server is expected (a relay, a proxy DHCP server of the site), add
   its address to `dhcp_guard_allow`.
4. The issue resolves itself after 3 clean probes (3 minutes at the default
   interval). In `enforce` the guard releases at the same time.
5. `hps-dhcp-guard probe` shows the present state at once.

## Verification status

The unit tests (`t/291-dhcp-guard.t`) cover the packets, the classification, the
state machine, the guard file, the issues and one probe over loopback against a
fake server. The behaviour of dnsmasq under `dhcp-ignore=tag:!known` (no offer, no
acknowledgement and no refusal to an ignored client, with `dhcp-authoritative`
set) is dnsmasq's and has not been run on the lab IPS.
