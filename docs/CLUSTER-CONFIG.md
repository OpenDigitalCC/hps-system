# Cluster configuration

A cluster is configured by a fixed list of questions (`hps-cluster-config
questions`). Three entry points answer that same list.

- The menu (`cli/cluster-configure.sh`, scripts in
  `scripts/cluster-config.d/`) asks them interactively. It is the entry
  point today.
- A declarative file, applied with `hps-cluster-config apply`, is available
  today.
- A web form is planned for after the control API provides authentication; it
  will read the same list from `hps-cluster-config questions --json`.

The menu scripts still carry their own prompts; `t/80` parses them and fails if a
prompt or a stored key has no catalogue entry, so the two cannot drift apart
unnoticed. The menu's commit step (`commit_changes` in
`lib/functions.d/cluster-interactive-functions.sh`) sends its pending pairs to
`hps-cluster-config apply -`, so the menu, `scripts/cluster-bootstrap.sh` and
a file are validated, derived and written by one implementation.

## Commands

```
hps-cluster-config [--cluster NAME] questions [--json]
hps-cluster-config [--cluster NAME] show [--json]
hps-cluster-config [--cluster NAME] get KEY
hps-cluster-config [--cluster NAME] set KEY VALUE [--dry-run] [--json]
hps-cluster-config [--cluster NAME] apply FILE|- [--dry-run] [--json]
hps-cluster-config [--cluster NAME] export [--json]
```

The cluster defaults to `ACTIVE_CLUSTER`.

`get` of a key that is not set but has a default (every key the catalogue gives a default, the "default" column of the tables below) prints that it is the default and what it is, and exits 0: `host_memory_max_ratio is not set (default 2.0)`, `... (default empty)`, or for a key that follows another `... (default: the value of network_dhcp_ip, 10.99.1.1 now)`. A key with no default that is not set is `... is not set` on standard error and exit 4.

`show` lists every catalogued key (unset keys as unset), then derived keys,
then registry keys that are not in the catalogue (listed, never dropped).
`export` writes the current configuration in the `apply` format with the
prompt as a comment above each key, so `export > f; edit f; apply f` is the
round trip. Unset keys are exported commented out with their default; derived
keys are left out because `apply` recomputes them.

## File format

`key = value` lines. `#` starts a comment line; blank lines are ignored. There
is no quoting and no inline comment: the value is everything after the first
`=`, trimmed. A file whose first character is `{` is read as one JSON object
of string, number or boolean values instead. Each key may appear once.

`apply` validates the whole file first. It reports every error with its line,
and writes nothing if there is any error (exit 3). Otherwise it writes the
keys, then the derived keys, one registry write per changed key, and prints
what changed (old to new) and what is unchanged. Only keys named in the file
are written; keys not mentioned keep their stored value. `--dry-run` prints
the plan and writes nothing. `--dry-run` is for `set` and `apply`: any other command
(including `sysadmin-key add` and `remove`) refuses it with exit 2 and changes nothing,
and `--config-base` is refused outside `sysadmin-key`. Required keys that are still unset afterwards
are listed, not treated as an error, so a file may update part of a
configuration.

No key in the catalogue is a secret, and a key whose name looks like one
(secret, password, token, credential, psk, private, key) is refused.

### Derived keys

- `network_dhcp_ip` and `network_cidr` come from `network_dhcp_cidr`.
- `network_storage_vlanN_subnet`, `_gateway`, `_netmask`, `_domain` and
  `_allocated` come from the storage count, base VLAN, subnet base, subnet
  prefix and DNS domain, with the arithmetic of
  `050-set-storage-network.sh`. `_allocated` is runtime state: it starts as
  `false` and is never reset by `apply`.

A derived key may appear in a file only if it equals the computed value.

### Example

```
# Cluster configuration
DESCRIPTION = $CLUSTER description
network_dns_domain = cluster.local
network_dhcp_iface = $IFACE
network_dhcp_cidr = $IPS_ADDRESS/24
network_dhcp_rangesize = 100
network_storage_count = 2
network_storage_base_vlan = 31
network_storage_subnet_cidr = 24
network_syslog_server = $IPS_ADDRESS
network_name_server = $IPS_ADDRESS
network_time_server = $IPS_ADDRESS
```

A file written before OpenSVC left the design may carry `osvc_*` lines. `apply` refuses them as unknown keys and names the line; delete the lines. The `osvc_*` values already in a cluster registry stay there and nothing reads them.

## Menu and bootstrap

`commit_changes` writes the pending `key:value` pairs (split at the first `:`) as
`key = value` lines to `bin/hps-cluster-config apply - --cluster NAME`, then
generates the DNS/DHCP files. When validation rejects the set it returns
non-zero after the errors were printed and nothing is written; the pending
array is kept. A key pended twice keeps its last value. Bootstrap's storage
values are derived keys like any other: they must equal the computed value.

Keys with `menu: false` are not asked by the menu: they come from the
interface, from bootstrap or from a file.

### The service address

`scripts/cluster-bootstrap.sh --service-address A` makes A the address the boot server answers on, in place of the address of
the interface itself (`--ips-ip`). It is the address that later moves with the boot server, so the machines that boot from the
cluster never learn another. Without the option nothing changes: the interface's own address is the boot server, and
`network_service_address` is not written.

Keys
: `network_dhcp_ip` and `network_dhcp_cidr` (`A/prefix`) hold A, and so do the syslog, name and time servers. The key
  `network_service_address` (cluster key, type `ip`) records that A is a movable address; it is written by bootstrap after the
  commit, like `network_layout`, and is not in the catalogue of `hps-cluster-config`.

Validation
: A is an IPv4 address inside the network, not the network or broadcast address, not the interface's own address and not
  inside the DHCP range. Inside the static range, it is added to `network_reserved` so no host is given it.

Adding it
: `bin/hps-service-address ensure` runs `ip addr add A/prefix dev IFACE label IFACE:hps` (the label only when the
  interface name leaves room for it). The container runs it at every start from `_supervisor_pre_start`
  (`lib/functions.d/supervisor-functions.sh`), which `run-hps.sh` and `cluster-start-services.sh` both call. The container shares
  the host's network, so the address is on the host.

Duplicate check
: Before adding, `arping -D -q -c 2 -w 3 -I IFACE A` when `arping` is installed (exit 0: nobody answers), otherwise
  `hps-dhcp-guard holder --iface IFACE --ip A`. When another machine answers, nothing is added and the tool exits 3 with a
  line that names the address and the interface. A cutover is refused while a machine answers ARP for the address.

Restart and reboot
: A container restart finds the address already on the interface and adds nothing. A reboot of the host loses it, and the
  next start of the container adds it again, after the duplicate check.

Taking it off
: `hps-bootstrap ips-standdown --apply` stops the programs and then runs `hps-service-address remove`. Its dry run says
  `plan: remove the service address A/prefix from IFACE`. While the `STANDDOWN` mark is there, the container's start does not
  add the address; `ips-standdown --resume --apply` adds it before it starts the programs, and refuses (exit 1, mark kept) when
  another machine has taken it.

`hps-service-address status` prints `service_address=`, `interface=`, `prefix=` and `present=yes|no`.

### Layout at creation

Bootstrap always writes the provisioning layout entry: `{"prov": {"cidr": NETWORK, "bridge": "br-prov", "purpose":
"provisioning", "uplink": "boot"}}` (`--prov-network`, which the New cluster forms always pass). `hps-onboard assign` copies
the provisioning bridge to the host's `boot_bridge`, so the entry must exist before the first compute host is assigned.
`--storage-count N` (1 to 10, with `--storage-network`) makes N storage networks, VLAN 31 up, each its own subnet of a /24.

### Network layout

`network_layout` is one JSON object, as `net-bridge-ensure` reads it:
`{"<name>": {"cidr", "vlan", "bridge", "purpose", "nic"?, "uplink"?, "untagged"?}}`. Names match
`^[a-z][a-z0-9-]{0,15}$`; `cidr` is IPv4/prefix; `vlan` is 1 to 4094, or
`null` or absent for untagged; `bridge` matches `^br-[a-z0-9-]{1,12}$`;
`purpose` is a short word; `nic` is a MAC address when present. `uplink`
is `boot` only, and only with `purpose` `provisioning`, with no `nic`:
the bridge is the one `hps-net` builds on the node's boot NIC (host key
`boot_bridge`, see `docs/VM-LIFECYCLE.md`), so a VM can sit on the provisioning
segment itself; `net-bridge-ensure` checks that it exists (and, with a `vlan`,
adds the tagged port, below). VLANs and bridges may not repeat: the same `vlan`
number on two networks, the provisioning network among them, is refused.

#### Provisioning on a trunk port

A `provisioning` network with `uplink` `boot` may also carry:

`vlan`
: 1 to 4094. Provisioning is also (or, after `untagged` `drop`, only) carried tagged with that
  VLAN on the boot NIC: `net-bridge-ensure` makes `<bootnic>.<vlan>` and adds it to the boot
  bridge, up, with the bridge's MTU. The boot NIC stays a port of the bridge, so tagged and
  untagged provisioning both reach it. Without `vlan` nothing changes.

`untagged`
: `keep` (the default when `vlan` is set) or `drop`. Refused without `vlan`, and on any network
  that is not an uplink-boot provisioning network. `drop` takes the boot NIC out of the bridge
  (it stays up as the parent of the VLAN devices), but only when the node can show that the
  boot server is reached through the tagged port: after one probe, the boot server's MAC is
  learnt on the tagged port in the bridge's forwarding table and not on the boot NIC. Otherwise
  the drop is refused with the reason, nothing is changed and `net-bridge-ensure` exits 5.
  `keep` after a `drop` puts the boot NIC back. Taking `vlan` out of the layout removes the tagged
  port and its device, only while the boot NIC is a port of the bridge.

The bridge's address is never removed and the bridge is never restarted or flushed, so the host's
own connection to the boot server holds while this is applied. Nothing on the boot server changes:
addresses, DHCP and DNS are those of the same provisioning network. A host still BOOTS untagged in
this version (`hps-net` builds the bridge on the boot NIC without a tag): see
`docs/OPERATOR.md`, "Changing a host's switch port from access to trunk", for the procedure and for
what that means for a port whose untagged frames are not the provisioning VLAN.

A cluster made by `hps-bootstrap ips-seed HOST --new-cluster` is given this entry (`scripts/cluster-bootstrap.sh --prov-network`, docs/BOOTSTRAP.md, "A new cluster"); it is the only network in its layout.

A tenant VM on the provisioning network therefore needs two things: a `prov`
entry in `network_layout` (`purpose` `provisioning`, `uplink` `boot`, a
`br-prov` bridge) and the host key `boot_bridge=br-prov` on the compute host.
An operator sets the host key through the operator API, with no step on the
IPS: `hps-onboard assign <mac> ... --host-key boot_bridge=br-prov` writes it
with the assignment, before the node's first converged boot, so no reboot is
needed; `hps-onboard set-key <mac> --host-key boot_bridge=br-prov` sets it on
an assigned host, which then needs a reboot (hps-net reads it at boot). Only
allowlisted host keys are accepted (`boot_bridge`, value
`^br-[a-z0-9-]{1,12}$`, and `boot_console`, value `ttyS0` to `ttyS3`,
`docs/STARTER.md`); anything else is refused.

A host assigned a type that runs guests (`TCH`, `BASE`, alone or in a list such as
`SCH,TCH`) with no `boot_bridge` in `--host-key` gets it from the layout: when the
layout has one network with `uplink` `boot`, `assign` sets `boot_bridge` to that
network's bridge and prints one line saying so. An explicit
`--host-key boot_bridge=...` wins. A layout with no such network, or with more than
one, sets nothing and `assign` prints a one-line note. A host that already has the
key and every other type are untouched, and `set-key` is unchanged.

A fabric network (an emulated switch for the scale test) is
`{"kind": "fabric", "purpose": "emulated-switch", "bridge": "br-fab", "mtu"?}`:
no `cidr`, `vlan`, `nic` or `uplink`; `mtu` is 576 to 9216 (default 9000).
`kind` is `fabric` only, `purpose` `emulated-switch` only with it, and `mtu`
only with it. `net-bridge-ensure` builds a bridge with `vlan_filtering 1` and no
member NIC (see `docs/VM-LIFECYCLE.md`); VMs attach with per-NIC VLANs
(`docs/WORKLOADS.md`).

A vxlan network (a workload network between client hosts, carried by the
cluster's transit VLAN; `plans/networking.md`, rulings of 2026-11-10) is
`{"kind": "vxlan", "vni": 1100, "over": "transit", "bridge": "br-client",
"purpose": "workload", "mtu"?}`: `vni` is 1 to 16777215 and unique in the
layout; `over` names a layout network of `purpose` `transit`; `purpose` is
`workload` only; no `cidr`, `vlan`, `nic` or `uplink`; the bridge follows the
rule above and is unique. `mtu` is 576 to 8950 and defaults to the transit MTU
(9000) less the 50 bytes of VXLAN, 8950. `vni` and `over` are refused on every
other kind.

A vxlan network made by a segment verb (`hps-segment`, `hps-tenant <tenant> segment`; `docs/TENANTS.md` "Segments") also has
`"segment": true` and, for a tenant's, `"tenant": "<t>"`. Both fields are refused on every other kind, `segment` can only be
`true`, and `tenant` needs `segment`. A segment has no cidr: HPS gives it no addresses and runs no DHCP on it. The numbers 10000 to
19999 are reserved for segments: the verb hands out the lowest one no layout entry uses, and a hand-written network keeps whatever
number it has (validation does not refuse a layout for a number in that range). A vxlan network's name may have up to 40 characters
(`^[a-z][a-z0-9-]{0,39}$`, so that a tenant's `<tenant>-<name>` fits); every other kind keeps 16. A tenant's allocation lists a
network by the same name, so `nets` takes up to 40 characters too, and so do the `nets` of a workload definition. The bridge and the
link names derive from the number, not from the network's name.

Every vxlan network is built on every transit host (TYPE contains `TCH`,
NixOS), never through the host key `nets`: `net-bridge-ensure` lists and
skips it. The node script is

    net-vxlan-ensure <vni> <bridge> --local <ip> [--peer <ip>]... --mtu <N>

(`net-vxlan-remove <vni> <bridge>` undoes it: it deletes `vxlan<vni>` and the bridge and removes the two per-bridge unmanaged files,
and leaves the firewall rules, which every VXLAN of the host shares. An absent link is success; a bridge that has a port other than
`vxlan<vni>`, a guest, is refused with exit 1 and nothing is deleted.)

It makes `vxlan<vni>` (`ip link add vxlan<vni> type vxlan id <vni> local <ip>
dstport 4789 nolearning`) in the bridge, one all-zero MAC FDB entry per peer
(`bridge fdb append 00:00:00:00:00:00 dev vxlan<vni> dst <peer>`: head-end
replication, no multicast needed on the transit), sets both MTUs and brings
both up (`--mtu` is the VXLAN's own, the transit MTU less 50, not the transit's: the bridge is set to it by hand before
`vxlan<vni>` joins it, because a bridge nobody has set follows the smallest MTU of its ports, reports 1500 while it has none and
is pulled down by a port with less; `vm-define` reads this bridge MTU and gives it to every card on the segment, `docs/WORKLOADS.md`
"Network cards and MTU"); `05-hps-<bridge>.network` (Unmanaged) keeps networkd off them. It is
idempotent; a changed peer list replaces the entries exactly. It refuses a
local address that is not on the host (net-up gives it first) and a transit
link whose MTU is below the VXLAN MTU plus 50. Local is the host's transit
address and the peers are every other transit host's, all by the rule of the
next section; `HPS::Vxlan` computes them. `hps-node net-up` and
`hps-workload create`/`start` run it (below and `docs/WORKLOADS.md`).

In the text file format the JSON goes on one line
after `network_layout =`; in a JSON file it may be an object. It is stored,
compared and exported as canonical one-line JSON.

### Host addresses on storage and transit networks

A NixOS host gets an address on each storage network
(`network_storage_vlan<N>_subnet`, VLAN `<N>`) when its `TYPE` contains `SCH`
or `TCH`, and on each layout network of `purpose` `transit` (tagged, `vlan`
set) when it contains `TCH`. No state is added: the address keeps the host
part of the host's provisioning address (host key `IP`, prefix from `NETMASK`
or `network_cidr`) inside the target subnet, modulo the subnet's size. For a
/24 the last octet is kept. A network where that lands on the subnet's network
or broadcast address or on its gateway (`network_storage_vlan<N>_gateway`) is
refused and logged; the other networks still go ahead. MTU:
`network_storage_mtu` (default 1500) for storage; for transit the transit
layout network's own `mtu` (576-9000, default 9000). Set it where a compute
host's NIC cannot do jumbo frames (an emulated rtl8139, an old onboard NIC):
every TCH of the cluster then uses that MTU on transit, and a VXLAN over it
defaults to it less 50 (a VXLAN `mtu` above that is refused).

A boot NIC that is too slow for the storage path is refused as a whole: when
the audit read the boot NIC's link speed (host key `macs`, the entry of the
NIC the host last booted from) and it is below `network_min_link_mbps`
(default 1000; `0` turns the check off; a speed the audit could not read is
accepted), every storage and transit network of the host is refused and
`net-up` exits 3 with the NIC, its speed and the key named:

    storage-vlan113 (vlan 113): refused: the boot NIC enp1s0 (rtl8139) is 100 Mb/s, below the cluster's network_min_link_mbps 1000 (hps-cluster-config set network_min_link_mbps 100 allows it)

IPS-34 item 12: s3's tch-004 (one emulated rtl8139 NIC for provisioning,
storage and transit, the lab's "old onboard NIC") saturated during its probe's
first mirror resync, iSCSI NOP-INs timed out and sch-001 dropped the leg; it
will flap under any sustained resync. A lab that wants it anyway sets
`network_min_link_mbps = 100` on s3; a site keeps the default.

Scale test s1, sch-001 at 10.11.0.153/24, storage base VLAN 113, subnet base
10.113, transit VLAN 112 on 10.11.2.0/24:

| network | VLAN | address |
| --- | --- | --- |
| storage A | 113 | 10.113.0.153/24 |
| storage B | 114 | 10.113.1.153/24 |
| transit (TCH only) | 112 | 10.11.2.153/24 |

`hps-node net-up <host> [--dry-run] [--json] [--wait SECONDS]` computes them
(`HPS::ClusterConfig::vlan_host_address`) and calls the node script
`net-vlan-address boot <vlan> <address>/<prefix> --mtu <mtu>` once per
network; `--dry-run` prints those calls. After every pairing (nodes run from
RAM and pair on each boot) the API queues a `net-up <mac>` job for such a host,
ahead of the storage hook's `storage-up`, so a rebooted node gets its addresses
back with no operator step.

On a TCH, `net-up` then builds each vxlan layout network with
`net-vxlan-ensure` (after the transit address; not called when that call
failed) and refreshes the other transit hosts with the same call, so a TCH
that joins is added to every peer list at its pairing; one that leaves (is
forgotten, or loses TYPE TCH) is dropped at the next pairing of any TCH, or at
once with `hps-node net-up` on any TCH. A TCH that is only down stays a peer. A refresh that fails (a host down) is logged and listed (`refresh`
lines, `--json` key `refresh`) and does not change the exit status: that host
gets its peers when it pairs.

One net-up at a time per host: `net-up` holds an `flock` on
`<cluster>/jobs/run/net-up-<mac>.lock` for the host's own calls, then takes
each refreshed host's lock in turn for its refresh call (never two at once, so
two net-ups cannot wait on each other). A second net-up of the same host (the
pairing job and an operator call: s1, tch-004, "could not create enp1s0.114 /
vxlan1100") waits for the first, up to 300 s (`HPS_NODE_LOCK_WAIT`), then
fails with "another net-up for this host is still running"; a refresh whose
host is busy that long is skipped with a warning. `--dry-run` takes no lock.

Scale test s1, TCHs at 10.11.2.12-15, VNI 1100 (storage lines left out):

    $ hps-node net-up tch-001 --dry-run
    transit (vlan 112): net-vlan-address boot 112 10.11.2.12/24 --mtu 9000
    client (vni 1100): net-vxlan-ensure 1100 br-client --local 10.11.2.12 --peer 10.11.2.13 --peer 10.11.2.14 --peer 10.11.2.15 --mtu 8950
    refresh tch-002 client (vni 1100): net-vxlan-ensure 1100 br-client --local 10.11.2.13 --peer 10.11.2.12 --peer 10.11.2.14 --peer 10.11.2.15 --mtu 8950
    ...

`net-vlan-address` makes `<bootnic>.<vlan>` (the boot NIC is the physical
NIC carrying `hps.mac`) and gives it the address and MTU through
`/run/systemd/network/05-hps-vlan-<link>.network`, raising the boot NIC's
MTU when lower. It refuses a VLAN link that is a bridge member: a storage
network also attached through the layout (host key `nets`) has its bridge
from `net-bridge-ensure`, and an address there would belong on the bridge.

### Host reserve

Three keys keep part of every node for the node itself, so its guests cannot
starve the RAID, ZFS, iSCSI, libvirt and the agent (`docs/WORKLOADS.md`
"Resource limits"). `host-reserve-apply` reads them at every node boot
through `cmd=cluster_variable`; an empty, absent or out-of-range value takes
the default, so the reserve is always on. A change applies at the node's
next boot, or at once with `ced run host-reserve-apply` on that node.

Which of the settings apply follows the node's assigned `TYPE` (host key, read
through `cmd=host_variable`), not the image: the pinned converged image carried
`SCH,TCH`, so before IPS-34 item 13 a TCH-only node also capped its ARC and
lost that from its guest budget (a 6 GiB nested TCH kept 2394 MiB for guests).
A host with no `TYPE` yet (unassigned, or the IPS unreachable at boot) takes
the image's roles; the record and the `HOST-RESERVE` line say which
(`roles_from=registry|image|none`). A TCH keeps the ZFS default ARC and the
full budget; an SCH or `SCH,TCH` host is unchanged.

| Key | Default | Effect |
| --- | --- | --- |
| `host_reserve_cpus` | empty: 1 logical CPU, 2 on a host with 16 or more | the first N online CPUs are left out of `machine.slice` (`AllowedCPUs`); `0` keeps none; at least one CPU always stays with the guests |
| `host_reserve_mem_mib` | empty: 10 % of RAM, at least 2048 | `machine.slice` `MemoryMax` = RAM - this - the ARC cap (at least 512 MiB) |
| `host_memory_max_ratio` | `2.0` (a default the owner may change); `0`: no ceiling | the sum of the memory maximums (`memory_max_mib`) of the machines on a compute host may be this many times its guest memory (`hps-workload define`, `move`, `drain`, tenant placement); allocations and room count the figure a machine has now |
| `zfs_arc_max_pct` | `25` | storage hosts (role SCH): `zfs_arc_max` = this percent of RAM, at least 1024 MiB, so the ARC and the guests do not compete |

The guests' slice also gets `CPUWeight=50` and `IOWeight=50` against the
host's `system.slice` (100); these are fixed, not keys.

### Storage faults

Four keys keep a stalled or memory-starved iSCSI target from becoming guest
EIO (`docs/STORAGE-FAULTS.md`: the incident, the reasoning and what is still to
be measured). The compute-side keys are read by the node script that acts on
them, from the IPS over the boot channel, like the host reserve above; an absent
or out-of-range key takes the default.

| Key | Default | Effect |
| --- | --- | --- |
| `vm_disk_error_policy` | `stop` | `vm-define` writes `error_policy` and `rerror_policy` of every guest disk. `stop` pauses the guest on an I/O error of its disk, so it never sees EIO and never remounts read-only; `report` hands the error to the guest. Only `report` is passed to `vm-define` (`--disk-error-policy report`); a guest already defined keeps its definition until it is shut off and redefined with `--replace` |
| `iscsi_max_sectors_kb` | `256` | `leg-resolve` lowers `queue/max_sectors_kb` of an iSCSI leg's device to this after login (never raises it, never beyond `max_hw_sectors_kb`); `0` keeps the kernel's limit. Applies to legs resolved after the node runs the new script |
| `iscsi_replacement_timeout` | `15` | `leg-resolve` writes it as `node.session.timeo.replacement_timeout` of the node record before each login. 15 is the owner ruling of 2026-11-12; the key exists so the lab can measure other values without an image build |
| `storage_min_free_pct` | `2` | storage hosts (role SCH): `host-reserve-apply` raises `vm.min_free_kbytes` to this percent of RAM, at least 128 and at most 2048 MiB, never lowering the kernel's own value; `0` leaves it |

### Zvol write properties

Two keys are the cluster's write policy for guest disks. `hps-storage <host>
zvol-create` passes them to the node (`storage-zvol-create --sync V --logbias
V`, so the new zvol carries them as local properties), and `hps-storage <host>
create` sets them on the pool's `<pool>/enc` dataset at its creation, so
anything made under it later inherits them. `hps-workload create` makes its
zvols through that same `zvol-create`, so a workload's disks follow the policy
with no second path. A key at the ZFS default passes nothing (the dataset
inherits its parent). An existing dataset is changed with
`hps-storage <host> zfs-set <dataset> sync=... logbias=...` (below).

| Key | Default | Effect |
| --- | --- | --- |
| `storage_zvol_sync` | `standard` | `standard`: every synchronous write of a guest is journalled (ZIL) before it is acknowledged. `disabled`: the storage host acknowledges at once and flushes in its transaction groups (buffered in RAM, bounded by `zfs_dirty_data_max`) |
| `storage_zvol_logbias` | `latency` | `latency`: sync writes go through the log (a SLOG when there is one). `throughput`: they go to the pool's main vdevs, which suits a pool with no SLOG and `sync=disabled` |

`disabled` is for a cluster whose durability is the cross-host mirror: each
guest disk is an md mirror over two storage hosts (`docs/WORKLOADS.md`), and a
storage host that crashes loses the writes of its last transaction group (up
to `zfs_txg_timeout`, 5 s) on its leg, which the other leg has; the md bitmap
resync brings the returned leg back in line. On a single storage host, or a
disk with one local leg, `disabled` loses those writes outright: keep
`standard` there. The lab DL360 (two QLC SSDs, every nested write journalled
twice) is the case for `disabled` + `throughput`.

`hps-storage <host> zfs-set <dataset> <prop>=<value>...` (node script
`storage-zfs-set`) sets `sync` (`standard`, `always`, `disabled`) and
`logbias` (`latency`, `throughput`) on `<pool>/enc`, `<pool>/enc/vm` or a
zvol under them, nothing else and nowhere else (a pool root is refused, exit
3). It is idempotent and prints the resulting `zfs get -H sync,logbias` as its
last lines. Through the operator API: `hps-op --cred FILE hps-storage sch-001
zfs-set c1/enc/vm/probe-a sync=disabled logbias=throughput`.

## I/O budget

IPS-34 items 18 and 18a (owner 2026-11-13): the write caps come from what the
storage hosts measured, never from a number written down. Two cluster keys hold
**fractions** (a decimal above 0 and below 1, like `0.5`); the figures they
multiply are host registry keys written by `hps-storage`:

| Key | Default | Effect |
| --- | --- | --- |
| `image_write_fraction` | `0.5` | `vm-image-write` (the image of a workload create) is paced to this fraction of the lowest `storage_pool_write_mbps` of the boot disk's leg hosts. A disk whose leg hosts have no measurement is written at full speed, and the run log says so |
| `tenant_write_fraction` | `0.25` | `hps-workload define` fills a disk's `mbps_max` with this fraction of the lowest `storage_pool_write_mbps` of the disk's leg hosts when the definition leaves it unset (an explicit `mbps_max` wins) |

What is measured, where, and the keys it lands in (`docs/REGISTRY-KEYS.md`):

- **`hps-storage <host> create`** (the pool disks are about to be wiped; skip
  with `--no-measure`): `storage-pool-create --measure` reads 256 MiB from each
  disk (`iflag=direct`, 4 MiB blocks) and writes 256 MiB of incompressible data
  (from `/dev/urandom`, held in a tmpfs file) with `oflag=direct`, then 20
  writes of 4 KiB with `oflag=direct,dsync`; then, with the pool up and
  `<pool>/enc` unlocked, `storage-io-measure` writes 256 MiB to a temporary
  1 GiB zvol `<pool>/enc/hps-measure` (it takes the sync and logbias of the
  cluster keys above) and destroys it. The 256 MiB are random and prepared in RAM
  before the zvol is made, so the generation is not timed and no record repeats
  for the pool's compression to remove; the write is flushed (`conv=fsync`)
  before the clock stops, because a direct write to a zvol returns once ZFS
  holds the data in memory. The host key `storage_pool_write_method` records
  that (`random-fsync`). A failed measurement is a warning; the create stands.
- **`hps-storage <host> measure`**, for a host whose pool exists: the zvol test
  and a read test of the pool's disks. Needs the pool up; refused while
  `<pool>/enc` is locked or `<pool>/enc/hps-measure` exists (an interrupted
  run: `zfs destroy` it). `--dry-run` says what it would do. Its summary prints
  this run's figures (disk read, pool write, the zvol's fsync median and
  largest) under "I/O measured now", and the raw-disk write and fsync figures
  held from the create apart from them, under "Held from the create".
  `hps-storage <host> status` prints what the registry holds.
- A host measured before 28 November 2026 holds a pool write figure made
  without the flush (`storage_pool_write_method` `random-direct`, or the key is
  absent): measured again it shows a lower figure. Limits that
  `hps-workload define` derived from the old figure stay as they are; limits
  derived for workloads defined afterwards follow the new one (fractions of it:
  `tenant_write_fraction`, `image_write_fraction`).
- Several disks: the lowest speed and the highest latency are kept (the pool is
  as slow as its slowest disk). The raw write and fsync figures of `create` are
  not overwritten by a later `measure` (a disk under a pool cannot be tested
  raw); a host built before the measurement existed gets its fsync figures from
  the zvol test.
- The audit image is not used: it is strictly read-only (nothing in it may
  run `dd`, and its report is one JSON document stored whole, not registry
  keys), so the sequential read test of the disks is made by `create` (each
  disk, in the same pass as the write test) and by `measure` (the pool's disks).

A figure is a measurement of one moment, dated by `storage_measured_at`; run
`hps-storage <host> measure` again after a disk is replaced or a controller or
cache setting changes, and `hps-node resources <host>` shows what is held.
The owner verifies the discovery on the next hardware device added.

## Catalogue

Produced by `hps-cluster-config questions --json` (rows in menu order). The
rule is `text`, `regex:`, `enum:`, `int:MIN..MAX`, `bool`, `ip`, `cidr`,
`host` (address or host name), `dnsdomain`, `subnet_base` (`X.Y`), `iplist` and
`hostlist` (comma or space separated), `cidrlist` (IPv4 networks `a.b.c.d/n`, none shorter than /8, no host bits), `tenantfwd` (`<address>=<tenant>` entries) or `layout`. Optional
keys may be empty.

| Key | Group | Prompt | Rule | Default | Required |
|---|---|---|---|---|---|
| `DESCRIPTION` | description | Enter descriptive name for this cluster | `regex:.+` | - | yes |
| `network_dns_domain` | dns | Enter DNS domain name for this cluster | `dnsdomain` | `cluster.local` | yes |
| `network_dhcp_enabled` | dhcp | DHCP enabled | `bool` | `true` | no |
| `network_dhcp_iface` | dhcp | Select interface to listen on for boot requests | `regex:[A-Za-z0-9_.:@-]+` | - | yes |
| `network_dhcp_cidr` | dhcp | Address of the DHCP interface (IP/prefix) | `cidr` | - | yes |
| `network_dhcp_rangesize` | dhcp | DHCP range size (number of IPs) | `int:1..16777216` | `100` | no |
| `network_dhcp_range_start` | dhcp | DHCP range start (blank: from the range size) | `ip` | (empty) | no |
| `network_dhcp_range_end` | dhcp | DHCP range end (blank: from the range size) | `ip` | (empty) | no |
| `network_static_start` | dhcp | Static address range start (inside the DHCP network) | `ip` | - | no |
| `network_static_end` | dhcp | Static address range end (inside the DHCP network) | `ip` | - | no |
| `network_reserved` | dhcp | Reserved addresses (IPv4, comma or space separated; may be empty) | `iplist` | (empty) | no |
| `network_upstream_router` | dhcp | Address of the upstream router of the boot segment, which a lone boot server instance asks by ARP before it starts alone (`docs/BOOTSTRAP.md`, "The floating boot server"; empty: it starts after the wait and raises `ips-lone-no-router`) | `ip` | (empty) | no |
| `network_storage_count` | storage-networks | Number of storage networks to configure (1-10) | `int:0..10` | `2` | no |
| `network_storage_base_vlan` | storage-networks | Storage network base VLAN ID (2-4094) | `int:2..4094` | `31` | no |
| `network_storage_subnet_base` | storage-networks | Storage subnet base | `subnet_base` | from `network_storage_base_vlan` | no |
| `network_storage_subnet_cidr` | storage-networks | Storage subnet CIDR mask (16-28) | `int:16..28` | `24` | no |
| `network_storage_mtu` | storage-networks | Enable jumbo frames (9000 MTU) on storage networks? | `enum:1500,9000` | `1500` | no |
| `network_syslog_server` | services | Syslog server IP address | `ip` | from `network_dhcp_ip` | no |
| `network_name_server` | services | DNS server IP address | `ip` | from `network_dhcp_ip` | no |
| `network_time_server` | services | NTP server address | `host` | from `network_dhcp_ip` | no |
| `network_time_upstream` | services | Upstream time servers (host names or IPv4, comma or space separated; may be empty) | `hostlist` | (empty) | no |
| `network_dns_mode` | services | DNS mode of the cluster resolver: `root` (answers its own domain, forwards each segment domain to that segment's router, and the rest to `network_dns_upstream` when set) or `forward` (as `root`, and everything else goes to the one address of `network_dns_upstream`) | `enum:root,forward` | `root` | no |
| `network_dns_upstream` | services | DNS servers the cluster resolver asks for names that are not its own (IPv4, comma or space separated, at most 4; empty: the cluster answers its own names only; `forward` needs exactly one) | `iplist` | (empty) | no |
| `network_dns_permit` | services | Networks allowed to resolve through the cluster resolver besides the cluster's own networks and its routers (`a.b.c.d/n`, at most 32; empty: the cluster's own networks and routers only) | `cidrlist` | (empty) | no |
| `network_dns_listen` | services | Addresses of the boot server's host, besides the provisioning address, that the resolver also answers on (IPv4, at most 4; empty: the provisioning address only; an address is served only while the permit rules are loaded) | `iplist` | (empty) | no |
| `network_layout` | networks | Workload network layout (one-line JSON object) | `layout` | - | no |
| `network_min_link_mbps` | networks | Lowest audited link speed, Mb/s, of a node's boot NIC that `net-up` accepts for a storage or transit network (10-1000000; 0 = no check; an unknown speed is accepted) | `int0:10..1000000` | `1000` | no |
| `hold_retry_seconds` | onboarding | Seconds a held node with its audit stored waits at iPXE between requests (5-3600) | `int:5..3600` | `30` | no |
| `onboard_new_machines` | onboarding | What an unknown machine gets: `offer` waits to be adopted or ignored (`hps-onboard adopt`, `ignore`), `audit` audits it at once. Unset means `audit`; `cluster-bootstrap.sh` writes `offer` into a cluster it creates | `enum:offer,audit` | `audit` | no |
| `audit_max_concurrent` | onboarding | Audit boots the IPS serves at once (0-1000; 0 = no limit) | `int:0..1000` | `2` | no |
| `audit_timeout_seconds` | onboarding | Seconds after serving the audit image that an unfinished audit frees its slot (30-86400) | `int:30..86400` | `900` | no |
| `monitor_interval_seconds` | monitoring | Seconds between resource checks of the paired nodes (10-86400; 0 disables) | `int0:10..86400` | `60` | no |
| `monitor_ips_check_interval_seconds` | monitoring | Seconds between runs of the IPS self-check (`hps-ips-check`) by `hps-monitor`, whose FAILs open issues (60-86400; 0 disables) | `int0:60..86400` | `600` | no |
| `dhcp_guard` | monitoring | What the IPS does when it hears another DHCP server on the provisioning network: `report` (probe and open an issue), `off` (no probe) (docs/DHCP-GUARD.md) | `enum:report,off` | `report` | no |
| `dhcp_guard_interval_seconds` | monitoring | Seconds between DHCP guard probes (10-86400; 0 idles the guard) | `int0:10..86400` | `60` | no |
| `dhcp_guard_allow` | monitoring | DHCP servers expected besides the IPS (IPv4, comma or space separated; may be empty) | `iplist` | empty | no |
| `bmc_power_settle_seconds` | monitoring | Seconds a BMC is given to carry out a power-off it accepted: `hps-node power-off` polls the BMC this long after a force-off, and `hps-bmc on` waits this long after a power-off or force-off was issued before it trusts a read of on (0-600; 0 reads once) | `int:0..600` | `60` | no |
| `power_off_wait_seconds` | monitoring | Seconds `hps-node power-off` waits for a host to read off before it forces the power off, with no machine running on it (0-1800; with machines the allowance of `power_off_guest_stop_seconds` is added) | `int:0..1800` | `120` | no |
| `power_off_guest_stop_seconds` | monitoring | Seconds the node may need to stop one group of machines (same priority and storage role, stopped together) at power-off; `hps-node power-off` adds this once per group to `power_off_wait_seconds` (1-1800; the node bounds one machine at 120) | `int:1..1800` | `120` | no |
| `power_off_wait_max_seconds` | monitoring | Upper bound in seconds of the wait before `hps-node power-off` forces a power off, however many machines the host carries (60-7200; an explicit `--force-after` is not capped) | `int:60..7200` | `1800` | no |
| `boot_ready_wait_seconds` | monitoring | Seconds `hps-workload start` of a network-boot VM and `hps-bmc on`/`pxe-once` wait for the IPS boot services (DHCP, TFTP, HTTP) to answer before refusing (0-600; 0 checks once) | `int:0..600` | `60` | no |
| `boot_stall_window_seconds` | monitoring | Seconds after a netboot VM starts or a node is powered on with no iPXE init before it is boot-stalled, and the pause between resets (30-86400; 0 turns the watch off, the default: enabled per cluster on purpose, `docs/BOOT-RELIABILITY.md`) | `int0:30..86400` | `0` | no |
| `boot_stall_max_resets` | monitoring | Resets of a boot-stalled node or VM before the IPS gives up and opens an issue (0-20; 0 only reports) | `int:0..20` | `3` | no |
| `boot_stall_max_nodes` | monitoring | Circuit breaker: more than this many nodes judged boot-stalled in one scan and none is reset; one issue says so (1-100) | `int:1..100` | `1` | no |
| `boot_stall_metal_reset` | monitoring | Let the IPS power-cycle a boot-stalled metal node through its BMC (false: the issue only) | `bool` | `false` | no |
| `monitor_disk_warn_pct` | monitoring | Percent of a persistent filesystem or pool used (space or inodes) that is a WARNING (1-100, below `monitor_disk_crit_pct`; otherwise both defaults are used) | `int:1..100` | `80` | no |
| `monitor_disk_crit_pct` | monitoring | Percent of a persistent filesystem or pool used (space or inodes) that is CRITICAL (1-100); hps-monitor grades the nodes' `disk_*` and `zpool_cap` checks and the IPS's own disks with these, hps-ips-check its disk checks | `int:1..100` | `90` | no |
| `log_retention_days` | monitoring | Days the per-host and per-service day files and the catch-all day files are kept (1-3650) | `int:1..3650` | `7` | no |
| `log_events_retention_days` | monitoring | Days events.log and its rotated files are kept (1-3650) | `int:1..3650` | `365` | no |
| `log_metrics_retention_days` | monitoring | Days metrics.log and its rotated files are kept (1-3650) | `int:1..3650` | `30` | no |
| `log_audit_retention_days` | monitoring | Days audit.log and its rotated files are kept (1-3650) | `int:1..3650` | `14` | no |
| `run_records_keep_days` | monitoring | Days the ctrl-exec run records (one file per node call) are kept (1-3650; 0 keeps them for ever) | `int0:1..3650` | `7` | no |
| `ips_state_sync_seconds` | operator | Seconds between the passes of `hps-state-sync`, which queue a push of the IPS state to the disk hosts that are behind (5-3600; `docs/STATE.md`) | `int:5..3600` | `15` | no |
| `ips_warm_sync_seconds` | operator | Seconds between the passes of `hps-ips-warm`, which bring the container image, the code and the resources to the warm boot server instances that lack them (30-86400; `docs/BOOTSTRAP.md`, "The floating boot server") | `int:30..86400` | `300` | no |
| `ips_float_beacon_seconds` | operator | Seconds between the beacons of the float daemon of a disk host (1-60; `docs/BOOTSTRAP.md`, "The floating boot server") | `int:1..60` | `2` | no |
| `ips_float_takeover_seconds` | operator | Seconds with no active or starting beacon and no DHCP answer after which a warm boot server instance takes over (6-600; `docs/BOOTSTRAP.md`, "The floating boot server") | `int:6..600` | `20` | no |
| `ips_lone_wait_seconds` | operator | Seconds from its start that a boot server instance which has heard no other instance waits before it checks the upstream router and starts alone (10-3600) | `int:10..3600` | `120` | no |
| `ips_meeting_rule` | operator | What the loser of a meeting of two active boot server instances does after it has archived its `srv/`: `auto` (becomes warm) or `person` (becomes warm and stays held until `hps-bootstrap ips-float HOST --release --apply`; `docs/BOOTSTRAP.md`, "The floating boot server") | `enum:auto,person` | `auto` | no |
| `ips_state_keep_archives` | operator | Archives of a `srv/` (`archive/<time>-gen<N>`) that a disk host keeps (1-20): the oldest go first when a new one is made, the newest never; `hps-state archive` archives are not counted (`docs/STATE.md`, "After a split") | `int:1..20` | `3` | no |
| `held_reboot_after_audit` | onboarding | Reboot the audit image after the IPS accepts its audit (false keeps it up for inspection) | `bool` | `true` | no |
| `operator_api_listen` | operator | Address of this IPS where the ctrl-exec API listens with TLS for remote operators (empty: no remote operator; `docs/OPERATOR.md`) | `ip` | (empty) | no |
| `ips_admin_read_timeout` | operator | Seconds to wait for the IPS's own ips-admin agent to answer, so long jobs (publish, storage) return their output (60-3600; needs ctrl-exec 0.14.7; `docs/OPERATOR.md`) | `int:60..3600` | `900` | no |
| `syslog_forward_host` | operator | Collector to forward every syslog message to over TCP 514 (empty: no forwarding; set by `ips-syslog-forward`) | `ip` | (empty) | no |
| `syslog_forward_prefix` | operator | Host name prefix of the forwarded messages (`<prefix>.<hostname>`) | `regex:[a-z0-9][a-z0-9-]{0,31}` | (empty) | no |
| `syslog_tenant_forwarders` | operator | Tenant syslog forwarders, `<address>=<tenant>` entries separated by commas or spaces (at most 16; the tenant 1-32 of a-z 0-9 -); their lines are filed under `tenant/<tenant>/` and never reach the views (empty: none; `docs/LOGGING.md`) | `tenantfwd` | (empty) | no |
| `egress_proxy` | operator | HTTP proxy the image builder reaches the internet through, `http://<host>:<port>` (empty: none; `docs/BUILDER.md`) | `regex:http://[A-Za-z0-9][A-Za-z0-9.-]{0,252}:[0-9]{1,5}` | (empty) | no |
| `bootstrap_debian_mirror` | operator | The Debian archive `hps-bootstrap sync` fills the held package set from, through `egress_proxy` only, `http(s)://host/path` (empty: `https://deb.debian.org/debian`; `docs/BOOTSTRAP.md`) | `regex:https?://[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?(/[A-Za-z0-9._/-]{0,200})?` | (empty) | no |
| `bootstrap_debian_security_mirror` | operator | The Debian security archive for the same sync (empty: `https://security.debian.org/debian-security`) | `regex:https?://[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?(/[A-Za-z0-9._/-]{0,200})?` | (empty) | no |
| `bootstrap_debian_release` | operator | The Debian suite of the bootstrap image; its `-updates` and `-security` suites are read with it (empty: `trixie`) | `regex:[a-z][a-z0-9-]{1,30}` | (empty) | no |
| `bootstrap_extra_packages` | operator | Optional packages for the bootstrap image that are not Debian's, `NAME=DIRECTORY` entries (a directory under the resources; a vendor package is `NAME=vendor/VENDOR`, in `hps-vendor`'s directory) separated by commas or spaces, for example `ssacli=vendor/hpe`; taken from there, never from the network (empty: none) | `regex:[a-z0-9][a-z0-9.+-]{0,63}=[A-Za-z0-9_][A-Za-z0-9_./-]{0,200}([ ,]+[a-z0-9][a-z0-9.+-]{0,63}=[A-Za-z0-9_][A-Za-z0-9_./-]{0,200})*` | (empty) | no |
| `keyserver_recovery` | operator | The Tang key servers that are recovery key servers, `http://name` or `http://a.b.c.d[:port]` separated by spaces or commas; normally not running, so `hps-key-servers` marks one that does not answer as expected and the browser words it so, not as a fault. It marks only: what a volume is wrapped for is set with `hps-bootstrap deploy --key-server` (empty: none) | `regex:http://[A-Za-z0-9](?:[A-Za-z0-9.-]{0,252}[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[ ,]+http://[A-Za-z0-9](?:[A-Za-z0-9.-]{0,252}[A-Za-z0-9])?(?::[0-9]{1,5})?)*` | (empty) | no |
| `repo_host` | operator | The host that holds the site repository, its registry HOSTNAME or MAC (empty: none, `hps-repo` refuses; `docs/REPOSITORY.md`) | `regex:[A-Za-z0-9][A-Za-z0-9.:-]{0,62}` | (empty) | no |
| `repo_nix_pubkey` | operator | The site repository's Nix cache public key, `<name>:<base64>` (`hps-repo status` stores it when empty) | `regex:[A-Za-z0-9][A-Za-z0-9._-]{0,63}:[A-Za-z0-9+/]{43}=` | (empty) | no |
| `repo_upstream` | operator | Whether repo build may also substitute from upstream caches through `egress_proxy` (false: the repository alone) | `bool` | `false` | no |
| `ctrl_exec_cert_days` | operator | Days a renewed ctrl-exec agent certificate and the dispatcher's rotated certificate last (1-3650; empty: ctrl-exec's default; applied at the next boot server start; `docs/LOGGING.md`) | `int:1..3650` | (empty) | no |
| `ctrl_exec_cert_renewal_days` | operator | Days before expiry the dispatcher rotates its own ctrl-exec certificate (1-3650; empty: ctrl-exec's default; applied at the next boot server start) | `int:1..3650` | (empty) | no |
| `ctrl_exec_cert_overlap_days` | operator | Days after a rotation that unreachable ctrl-exec agents are kept before they are marked stale (1-3650; empty: ctrl-exec's default; applied at the next boot server start) | `int:1..3650` | (empty) | no |
| `host_reserve_cpus` | resources | Logical CPUs every node keeps from its guests for itself (0-1024; 0 = none; empty: 1, or 2 on a host with 16 or more) | `int0:1..1024` | (empty) | no |
| `host_reserve_mem_mib` | resources | MiB of RAM every node keeps from its guests for itself (256-16777216; empty: 10% of RAM, at least 2048) | `int:256..16777216` | (empty) | no |
| `bootstrap_reserve_mem_mib` | resources | MiB of RAM the bootstrap layer of a disk host keeps from its cluster VM (1024-16777216; empty: 8192, the figure host-reserve-apply keeps on a base host, a working default that is not established; `docs/BOOTSTRAP.md`, "The cluster VM") | `int:1024..16777216` | (empty) | no |
| `host_memory_max_ratio` | resources | How many times a compute host's guest memory the sum of its machines' memory maximums (memory_max_mib) may be (0 = no ceiling; default 2.0, a default the owner may change) | `regex:(?:0\|[1-9][0-9]{0,2}(?:\.[0-9]{1,2})?)` | `2.0` | no |
| `zfs_arc_max_pct` | resources | ZFS ARC cap on storage nodes, percent of RAM, at least 1024 MiB (1-90) | `int:1..90` | `25` | no |
| `storage_min_free_pct` | resources | `vm.min_free_kbytes` of a storage host as a percent of RAM (0-10; 0 = the kernel's value), at least 128 and at most 2048 MiB (`docs/STORAGE-FAULTS.md`) | `int0:1..10` | `2` | no |
| `vm_disk_error_policy` | resources | What QEMU does with an I/O error of a guest disk: `stop` (pause the guest) or `report` (hand the error to it) (`docs/STORAGE-FAULTS.md`) | `enum:stop,report` | `stop` | no |
| `iscsi_max_sectors_kb` | resources | Largest command, in KiB, of an iSCSI leg's block device on a compute node (64-4096; 0 = the kernel's limit) | `int0:64..4096` | `256` | no |
| `iscsi_replacement_timeout` | resources | Seconds an iSCSI leg queues I/O while its session is re-established before the error goes up to md (5-600) | `int:5..600` | `15` | no |
| `storage_zvol_sync` | resources | ZFS `sync` of new zvols: `standard` (every sync write journalled) or `disabled` (acknowledged at once, flushed per transaction group; a storage host crash loses its last transaction group, the other mirror leg has it) | `enum:standard,disabled` | `standard` | no |
| `storage_zvol_logbias` | resources | ZFS `logbias` of new zvols: `latency` (uses the log device) or `throughput` (writes go to the pool) | `enum:latency,throughput` | `latency` | no |
| `image_write_fraction` | resources | Fraction (above 0, below 1) of a storage host's measured pool write speed (host key `storage_pool_write_mbps`) that `vm-image-write` may use while it writes a guest image; no measurement, no pacing | `regex:0\.[0-9]{0,2}[1-9]0{0,2}` | `0.5` | no |
| `boot_server_wait_seconds` | monitoring | Seconds an autostart and `hps-workload start` wait for the boot server guest of a network-boot VM (VM field `boot_server`) to be ready before the VM is not started (0-3600; 0 checks once) | `int:0..3600` | `600` | no |
| `boot_server_settle_seconds` | monitoring | Seconds after a boot server guest started that it is taken as ready when the node cannot report its boot services (0-600) | `int:0..600` | `90` | no |
| `workload_autostart` | resources | Whether the IPS starts the guests recorded as running on a compute host when the host returns after a restart: `on` (after the host paired and its storage is up) or `off` (report only; `docs/WORKLOADS.md` "Guests after a host restart") | `enum:on,off` | `on` | no |
| `tenant_write_fraction` | resources | Fraction (above 0, below 1) of the lowest measured pool write speed of a disk's storage hosts that `hps-workload define` fills into `mbps_max` for a disk whose definition sets none | `regex:0\.[0-9]{0,2}[1-9]0{0,2}` | `0.25` | no |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | done |
| 1 | failed (registry error) |
| 2 | usage |
| 3 | refused: validation errors, nothing written |
| 4 | not found: cluster, input file, or an unset key with no default for `get` |

With `--json`, `apply` and `set` print one object (`ok`, `dry_run`,
`cluster`, `errors`, `changes`, `unchanged`, `missing_required`) on stdout,
also when they exit 3.
