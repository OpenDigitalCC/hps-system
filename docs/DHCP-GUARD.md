# DHCP guard

A second DHCP server on the provisioning network can answer a node's boot
request before the IPS does, and so take the node: the node boots what that
server tells it to boot, not what the IPS serves. On 18 Nov 2026 a switch lost
its port separation and joined the provisioning network to a home LAN; the
router's DHCP server and the IPS both answered clients there.

The guard looks for such a server and opens an issue that names its address and
MAC, so the operator can find it and remove it. It only probes and reports: it
changes nothing in dnsmasq, and unknown machines are answered, wait for pairing
and are audited, as without the guard.

## What runs

`bin/hps-dhcp-guard loop`, supervisor program `hps-dhcp-guard`, root. Every
`dhcp_guard_interval_seconds` it sends one probe, compares the answers with the
IPS's own address and the allow list, and opens, updates or resolves issues.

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
    IPS's own dnsmasq stays silent to it. The same holds for every HPS boot
    server: the probe never hears another HPS boot server, only a foreign DHCP
    server. The holder check (below) is what finds a running boot server.

The MAC of the stray server
:   An offer is a broadcast and a UDP socket does not show the sender's MAC. The
    guard sends one datagram to the server's address so that the kernel resolves
    it, then reads `/proc/net/arp`. A server behind a router has no MAC on this
    link; the issue then names its address only.

## The keys

All three are cluster keys (`docs/CLUSTER-CONFIG.md`, `docs/REGISTRY-KEYS.md`),
read afresh every tick.

`dhcp_guard`
:   `report` (the default) or `off` (no probe). Any other value is logged and
    `report` is used. Issues that are open when the mode is set to `off` stay
    open until resolved by hand.

`dhcp_guard_interval_seconds`
:   Seconds between probes. Default 60; 10 to 86400; 0 idles the loop (no probe).

`dhcp_guard_allow`
:   DHCP servers expected on the network besides the IPS, IPv4 addresses
    separated by commas and/or spaces. Default empty.

## The issues

Foreign server
:   Kind `dhcp-foreign-server`, key `dhcp-foreign-server:<server address>`,
    severity `warning`. Fields: `server`, `iface`, `offered` (the address it
    offered), `mac` when known. The summary says the server can answer a node's
    boot request before this IPS does, and names its address and MAC. The guard
    adds to the issue at every probe that hears the server (`seen`), and resolves
    it after 3 consecutive clean probes, by `dhcp-guard`.

Cannot probe
:   Kind `dhcp-guard-blind`, key `dhcp-guard-blind:<iface>`, severity `warning`.
    A probe that could not run (no interface, no address, send failed, port 68
    taken) is counted and changes nothing else; after 3 in a row the issue is
    opened, and a probe that runs resolves it. Raised when `dhcp_guard` is
    `report`, not when it is `off`. A probe that could not run neither counts as
    clean nor breaks a run of clean probes.

Each change is also one syslog line (tag `hps`, kind `service`, subject
`hps-dhcp-guard`): `warning` for a new foreign server, `cleared` when it has
gone, `failed` when probing stops working, `ok` when it works again.

The state (clean and failed probe counts, the servers heard) is kept in
`<services>/dhcp-guard.json`.

## Reading it: status and probe

    hps-dhcp-guard status
    hps-dhcp-guard probe [--iface IF] [--own-ip IP] [--allow IP,...] [--timeout S]

`status` prints the mode, interval, allow list, interface and own address, the
last probe and its result, the clean probes in a row, the probes that could not
run in a row and whether the guard cannot probe, and each foreign server with its
MAC, the address it offered and when it was first and last heard.

`probe` sends one probe and changes nothing else. It prints the offers and exits
0 (no foreign server), 1 (a foreign server answered) or 2 (the probe could not
run).

## The holder check

    hps-dhcp-guard holder --iface IF --ip A.B.C.D [--tries N]

`holder` asks whether another machine answers ARP for the address on that
interface: it sends a datagram toward the address out of the interface and reads
the kernel's ARP table for a complete entry. It exits 0 with one line when no
machine answers, or when the address is one of this host's own addresses (read
from `ip -o -4 addr show`; a restart of the boot server unit on its own host is
not refused by its own address). It exits 1 with the MAC on the line when another
machine answers, and 2 with the reason when it could not run. It tries 2 times by
default, about a second apart, so that one lost frame is not read as a free
address.

An ARP entry that was complete before the check is removed first (SIOCDARP,
root), so that an entry seen afterwards is one the kernel has just resolved and
a stale entry for a machine that has gone does not read as held. When the entry
cannot be removed, only a different MAC counts as an answer, and an entry that
never changes ends as exit 2 (not proved either way).

`bootstrap-ips-prepare` calls it for the boot server container's address on the
container's bridge, after the DHCP probe, and refuses the start (exit 3, the unit
retries) when it exits 1. The DHCP probe cannot do this: an HPS boot server's
dnsmasq ignores the probe MAC, so the probe finds a foreign DHCP server and never
another HPS boot server.

## When the issue appears

1. `hps-issues show <id>`: the stray server's address and, when known, its MAC
   and the interface it was heard on.
2. Find it by the MAC (the switch's MAC table) or by the address, and remove it
   from the provisioning network: a router's DHCP service, a second port joined to
   the network, a lost port separation.
3. When the server is expected (a relay, a proxy DHCP server of the site), add
   its address to `dhcp_guard_allow`.
4. The issue resolves itself after 3 clean probes (3 minutes at the default
   interval). `hps-dhcp-guard probe` shows the present state at once.
