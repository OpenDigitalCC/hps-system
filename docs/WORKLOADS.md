# Workloads

A workload is a named set of VMs whose disks are mirrors of two legs: a local
zvol on the compute node and a remote iSCSI LUN (or two remote LUNs on a
compute-only node). The mirror is across storage hosts: each SCH holds one
leg on its own pool, and a pool of one disk is the normal SCH shape
(`hps-storage create` with one `--disk`; two to four disks make a local
mirror as well). `hps-workload` (Perl, `HPS::Workload`) drives the node
scripts of `VM-LIFECYCLE.md` and the mirror scripts through `scripts/hps-run.sh`,
and records the outcome in the cluster registry. Placeholders in this page:
`$NODE` (a host: MAC or registry HOSTNAME), `$VM`, `$POOL`, `$MAC`.

## Definition

One file per workload: `workloads/<name>.json` under the cluster's config
directory (`HPS::Registry::workload_dir`, `<config base>/clusters/<cluster>/workloads`).

```json
{"name": "t0", "project": "lab",
 "access": {"ssh_keys": ["ssh-ed25519 AAAA..."], "console": true},
 "vms": [{"name": "t0-app", "memory_mib": 2048, "vcpus": 2,
          "image": "debian-13-generic-amd64",
          "disks": [{"name": "root", "size": "20G",
                     "legs": [{"host": "$NODE", "pool": "$POOL"},
                              {"host": "$NAS", "iqn": "iqn.2026-01.example:hpslab-t0-root",
                               "portal": "192.0.2.50"}]}],
          "nets": ["mgmt"], "priority": 3}]}
```

Checked before any node call; a refusal exits 3 and names the field:

| Field | Rule |
| --- | --- |
| `name` (workload, VM, disk, net) | `^[a-z][a-z0-9-]{0,31}$`; the workload name equals the file name; VM names are unique |
| `project` | non-empty string |
| `tenant` (workload, top level) | optional, a name of 1-32 of `a-z 0-9 -` starting with a letter, as a JSON string: the tenant that owns the workload (`docs/TENANTS.md`). A workload without the key belongs to no tenant. `null`, an empty string and any other type are refused. Changed later with `set --tenant`. See "The tenant label" |
| `apart_from` (workload, top level) | optional, a non-empty list of workload names (each 1-32 of `a-z 0-9 -`, starting with a letter, no duplicate, not this workload): no VM of this workload goes on a compute host that carries a VM of a named workload. In a tenant's define HPS chooses the hosts so that it holds (`docs/TENANTS.md` "Several compute hosts"); in an operator's define `define` checks it against the host each VM names and refuses when that host carries a VM of a named workload (a name no stored definition has carries nothing and gets a note). Checked at define and by `hps-workload move`; nothing else looks at it again |
| `needs` (workload, top level) | optional, a non-empty list of labels (`name` or `name=value`: a name of 1-32 of `a-z 0-9 -` starting with a letter, a value of 1-32 of `a-z 0-9 . _ -` starting with a letter or digit; no duplicate): every VM of this workload goes only on a compute host that carries every one (host labels are the audit's and the operator's, `docs/TENANTS.md` "Labels"). A need `name` is met by `name` or any `name=value`, a need `name=value` by exactly that. In a tenant's define each need must be listed by the allocation (`label <l> is not in the allocation`) and HPS chooses among the hosts that carry them; in an operator's define `define` checks the host each VM names and refuses when it lacks a need. Checked at define and by `hps-workload move`: changing a host's label later moves and stops nothing |
| `class` (workload, top level) | optional, a whole number 1-4, default 3: the workload's class (1 core, 2 customer-facing, 3 ordinary, 4 batch and test), which decides what `drain` does with it. See "Workload classes" |
| `flavour`, `egress` (top level) | optional: the kind of workload and the egress hosts it declares; see "Egress hosts". A declaration grants nothing |
| `dns` (top level) | optional, a list of at most 4 patterns; `"*"` is the one supported: the IPS's DNS answers `<vm>.<domain>` and `*.<vm>.<domain>` with the VM's reserved address. See "DNS for a workload's names" |
| `access` | optional; `ssh_keys` a list of at most 32 OpenSSH public key lines (`ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-nistp256`, `-nistp384`, `-nistp521`, `sk-ssh-ed25519@openssh.com`, `sk-ecdsa-sha2-nistp256@openssh.com`; one line of `<type> <base64> [comment]`, at most 2048 bytes, no options field); `console` a JSON boolean. The keys go into the seed of every VM that has one, and a `boot: disk` VM with none gets a seed made of the keys alone. See "Access keys" |
| `memory_mib` | 256-262144 |
| `vcpus` | 1-64 |
| `memory_max_mib` | optional, a whole number from `memory_mib` to 262144 (IPS-50): the most memory the machine can be given while it runs. `memory_mib` is what it starts with; `vm-define` writes `<memory>` as this maximum and `<currentMemory>` as `memory_mib` (the machine sees the maximum at boot and the balloon, which every guest has, leaves it the start figure). Absent: the maximum is `memory_mib`, as before. Refused for a storage host (a VM with disks of its own that netboots) and for a machine with a disk held in memory; `mem_hard_limit_mib` then counts the maximum. Adding or changing it on a machine that exists is NEXT START; nothing is restarted for it |
| `vcpus_max` | optional, a whole number from `vcpus` to 64: the most CPUs the machine can be given while it runs. `vm-define` writes `<vcpu current='vcpus'>vcpus_max</vcpu>`. Absent: `vcpus`, as before. The same refusals and the same NEXT START as `memory_max_mib` |
| `provides_network` (per VM) | `true` or `false`, default `false`. Marks a router or firewall VM that other guests' traffic passes through. Declared, never inferred from a name. Only `autostart` reads it: such a guest is started after the nodes and storage providers and before the ordinary guests, whatever its class. Recorded as `provides_network` in the VM's record at `create` (a record without it is `false`). A tenant's define accepts it per VM, as a JSON `true` or `false` only (`vms[0].provides_network must be true or false` otherwise), and stores it as an operator's define does; at the top level it is refused. It is a STORED field of `define --replace`: no stop, nothing on a running guest changes |
| `boot_server` (per VM) | optional, with `boot: network` only: the guest that serves this VM's network boot, when that is not this IPS (a node of a nested cluster boots from the inner IPS, which is another guest). A workload name, or `workload/vm` when that workload has several VMs; never the VM itself. Only `autostart` and `start` read it: the VM is started only after that guest is ready, and `start` waits for that guest instead of this IPS's own boot services. See "Guests after a host restart" |
| `boot_nic` (per VM) | optional, with `boot: network` only: the NIC the guest boots from, as an index into its `nets` list (0 is the first entry, the NIC numbers of `hps-workload reserve` and `status`; it must name an existing NIC). Unset: the firmware's own order, the first NIC. `vm-define --boot-nic` renders it as a per-device boot order (`<boot order='1'/>` in that NIC, the first disk second), in place of the OS-level boot list. Changed with `set --boot-nic`; see "Booting from a chosen NIC" |
| `priority` (per VM) | 1-5; 1 starts first and stops last. Default 1 for a storage provider (a `boot: network` VM with disks of its own: a nested SCH or IPS builds its pool on them), else 3. At one priority providers start first and stop last. See "Stop order on a node" |
| `image` | `^[a-z0-9][a-z0-9._-]{0,63}$`; `hps-resources/images/<image>.qcow2` and `<image>.sha256` must exist on the IPS (checked by `create`; `image-fetch` on the node checks the sum); absent when `boot` is `network` |
| `boot` | optional, `disk` (default) or `network`. `network`: the VM netboots from the first NIC like a metal node (a nested HPS node, CS-3.12a); `image` is refused, `disks` may be empty or absent, so `compute_host` is required; `create` runs `net-bridge-ensure` and `vm-define --boot network` only (no zvol, image, mirror or image write) and `start`, `stop`, `status` and `destroy` are unchanged |
| `disks[].size` | `^[1-9][0-9]*[MGT]$` |
| `disks[].host_disk` | optional, an operator's definition only (a tenant's define refuses the key): a name under `/dev/disk/by-id/` of the VM's compute host, a plain token (letters, digits and `_ . : + -`, no `/`, starting with a letter or digit), which hands that whole disk of the host to the VM as it is. It excludes `size`, `legs` and every key that belongs to a volume; `iops_max` and `mbps_max` are still honoured, and no throughput limit is derived for it. `compute_host` is required (the host it is a disk of). On a `boot: disk` VM the first disk cannot be one (the image goes there, and HPS never writes to a whole disk of the host). See "A whole disk of the host" |
| `disks[].memory` | optional, an operator's or a tenant's definition: a size like `size` (`^[1-9][0-9]*[MGT]$`), from `64M` to `64G`, which makes the disk a disk held in the memory of the VM's compute host: made when the machine starts, empty at every start, gone when the machine stops. It excludes `size`, `legs`, `host_disk` and `mbps_max_derived`; `iops_max` and `mbps_max` are honoured. On a `boot: disk` VM the first disk cannot be one (the image would be lost at the first stop); a `boot: network` VM may have memory disks only, and then `compute_host` is required. The size counts as MEMORY of the machine in every budget and as nothing of the disk figures. See "A disk held in memory" |
| `disks[].keep` | optional, `true` or `false` (default `false`), an operator's or a tenant's definition: the disk's volumes stay when the machine is destroyed, and `create` attaches them again. Refused on the first disk of a `boot: disk` VM (the image goes there; a machine is made again from a new image), on a `memory` disk and on a `host_disk`, with the reason. Adds nothing to `vm-define`, so the spec hash is the same as for the disk without it. See "A disk that outlives its machine" |
| `disks` | 1 to 8 per VM, names unique within the VM; none needed with `boot: network` (and for no other VM: a `boot: disk` VM needs its image disk). Each disk gets its own zvol (and mirror when it has two legs); the first disk is the boot disk of a `boot: disk` VM and the only one `vm-image-write` fills, the others are left empty for the guest to use (a storage VM builds its own pool on them) |
| `legs` | 1 or 2; `{host,pool}` is a local zvol, `{host,iqn[,portal]}` a remote LUN already exported by the storage side (an operator's leg), or, with `"managed": true`, a remote leg HPS makes (it carries the `portal` on a cluster with storage networks: the host's storage address, the one the export is made on and the compute host logs in to): `create` makes the zvol and the export on the leg's host (a tenant's mirrored disk; only the tenant define writes the mark, `docs/TENANTS.md` "Placement"); at most one local leg per disk; one leg only if it is local (the disk is then the zvol itself, no mirror) |
| `nets` | non-empty; every entry is a name in the cluster key `network_layout`, or an object `{"net": "<name>", "pvid": 1-4094, "tagged": [1-4094, ...], "model": "virtio\|e1000e\|rtl8139"}` (only `net` is required). One NIC per entry. `pvid` and `tagged` apply only to a fabric net (layout `kind: fabric`), whose NIC must have a `pvid`; `tagged` VLANs are distinct and not the pvid. Passed to `vm-define` as `--vlan-pvid`, `--vlan-tagged`, `--nic-model` after the `--net`. A vxlan net (layout `kind: vxlan`, `docs/CLUSTER-CONFIG.md`) is named like any other (`"nets": ["client"]`); its NIC sits on the layout bridge (`--net br-client`); its compute host must be a transit host (TYPE `TCH`, NixOS, with a transit address) |
| `hardware` | optional object: `disk_bus` (`virtio` default, `scsi`, `sata`; not `virtio` needs a disk) and `smbios` (`vendor` and `product` required, `serial` optional; each letters, digits, space, `.`, `_`, `-`, first character alphanumeric, at most 63). Passed to `vm-define` as `--disk-bus` and `--smbios` |
| `seed` | optional, `boot: disk` only: a cloud-init NoCloud seed `{"user_data": "...", "network_config": "...", "meta_data": "..."}`. Every value a JSON string (a number, boolean, null, list or object is refused), no NUL; `user_data` required and non-empty, at most 64 KiB; `network_config` optional, at most 16 KiB; `meta_data` optional, at most 4 KiB (default, written on the node: `instance-id: <vm>`, `local-hostname: <vm>`). Sizes count UTF-8 bytes. See "A guest seed" |
| `cpu_weight` | optional, 1-10000: the VM's CPU weight against the other guests on its host when the CPUs are contended (libvirt `<cputune><shares>`, cgroup v2 `cpu.weight`). Default (vm-define): 100 per vCPU. See "Resource limits" |
| `cpu_max_pct` | optional, 1-100: each vCPU may use at most this percent of one host CPU (`<cputune>` period 100000 µs, quota). Default: no cap |
| `mem_hard_limit_mib` | optional, at least `memory_mib` + 128, at most 1048576: the most the VM's QEMU process may hold, guest RAM and QEMU's own (`<memtune><hard_limit>`); over it the kernel kills that guest, never a neighbour. Default (vm-define): `memory_mib` + 256 + `memory_mib`/16 + the machine's memory disks. With memory disks the least is `memory_mib` + the disks + 128: their pages are charged to the guest's own cgroup |
| `io_weight` | optional, 10-1000: `<blkiotune><weight>`. Default: none. Best effort (see "Resource limits") |
| `disks[].iops_max`, `disks[].mbps_max` | optional, per disk: QEMU throttling of that disk (`<iotune>` `total_iops_sec`, `total_bytes_sec` = MiB/s × 1048576). `iops_max` 1-99999999, `mbps_max` 1-999999. Default: no throttle |
| compute host | the host of the VM's local legs (all on one host), else `compute_host`; neither: refused |
| unknown fields | refused |

### A VM on a vxlan network

With the layout entries `"transit": {"cidr": "10.11.2.0/24", "vlan": 112,
"bridge": "br-transit", "purpose": "transit"}` and `"client": {"kind":
"vxlan", "vni": 1100, "over": "transit", "bridge": "br-client", "purpose":
"workload"}`, a VM joins the client network with `"nets": ["client"]` and a
`compute_host` (or local leg host) that is a TCH. `create` and `start` run
`net-vxlan-ensure` on that host before the VM's `vm-define` / `vm-start`;
`hps-node net-up` (after every pairing) builds the same network on every TCH,
so VMs on different TCHs share one L2 segment. Each card is given the network's size when the machine is defined
(next section): 8950 by default, not the 1500 a guest would choose for itself.

A vxlan network made at run time, a segment (`hps-segment create`, `hps-tenant <tenant> segment create`; `docs/TENANTS.md`
"Segments"), is named in `nets` the same way, by its full name (`<tenant>-<name>` for a tenant's), which may have up to 40
characters. Net names in a definition take 40 characters; a VM's, workload's and disk's names keep 32. A segment has no address
range: a machine on it gets its address from the tenant's own router, not from HPS. `hps-segment remove` and a tenant's
`segment remove` are refused while a stored definition names the segment.

### Network cards and MTU

A frame larger than the MTU of a VXLAN segment's bridge (`br-s<vni>`, or the layout's own bridge) is dropped there. The bridge has the
MTU of the VXLAN under it, the transit network's MTU less the 50 bytes of VXLAN over IPv4 (1450 over a transit of 1500, 8950 over
9000), so a guest left at 1500 stalls a bulk transfer to another guest on the segment: the small frames pass and the large ones
vanish. HPS therefore tells each guest the size of the network it is attached to.

When `vm-define` defines a machine on a node, every card is given the MTU of the bridge it is attached to, read on the node at
that moment from the bridge itself (`/sys/class/net/<bridge>/mtu`), never passed by the boot server: an `<mtu size='N'/>` element
inside the card's `<interface>`. libvirt sets the tap to it and offers it to a virtio-net guest, which takes it by itself
(unproven on a real node for Linux and OpenWrt guests: see "Not verified here"). The element is written for every card, 1500 too, so the XML always states it. A bridge whose MTU cannot
be read refuses the define (exit 3) and names the bridge. Only a virtio-net card is offered the value; a card of another model (`e1000e`, `rtl8139`) has the tap set to it and the guest
keeps its own MTU.

`vm-status` shows it as the last field of each `NIC` line, `mtu=<n>`, from the defined XML; `mtu=-` is a guest defined before the
element existed. A segment's MTU is also shown by `hps-segment list` and `show` and by `hps-tenant <tenant> segment list`
(`docs/TENANTS.md`).

**When an existing machine gets it.** A machine defined before this change keeps its XML, with no `<mtu/>`, until it is defined
again; nothing migrates it. HPS defines a guest again in three cases: `create`; a `start` that finds no definition on its compute
host (the node runs from RAM and lost it in a reboot, or the workload was moved there); and a changed `boot_nic` or disk limit
applied to a shut-off guest. An operator can force it: stop the machine, then run `vm-define` on its compute host with the
arguments recorded for it (the `define` list of the workload record) and `--replace`. `vm-define` also redefines, under `--replace`,
a guest whose recorded MTU differs from its bridge's now. Without `--replace` the same call changes nothing and says so ("defined
without the NIC MTUs ..."). The element is not part of the spec hash, so the machine is never refused as "different" for lacking it.
The guest picks the value up at its next boot (a running guest keeps what it was started with).

### A guest seed (cloud-init NoCloud)

A `boot: disk` VM whose image carries cloud-init (the Debian generic cloud
image does) can be given its first-boot configuration in the definition:

```json
"seed": {"user_data": "#cloud-config\nwrite_files: ...",
         "network_config": "version: 2\nethernets: ..."}
```

`create` runs `vm-seed-write <vm> --disk <boot disk>` right after
`vm-image-write`, with the seed as the run's input (`input = raw` on the node:
stdin, never an argument, never logged; `--dry-run` shows only its sizes and
sha256). The node finds partition 1 of the freshly written disk read-only
(`partx -g`), checks it is ext4, mounts it through a loop device at its offset
and writes `/var/lib/cloud/seed/nocloud/user-data`, `meta-data` and
`network-config` (`docs/VM-LIFECYCLE.md`). The guest's cloud-init finds the
NoCloud seed there on its first boot. Its resume key is `seed:<vm>`: a
`create --resume` after a failure at or before it runs it (a second run
writes the same files). `create` records the seed's sha256 in the VM's record
(`seed_sha256`).

**A changed seed needs a re-create.** cloud-init applies a seed once, on the
guest's first boot (per instance-id), and the seed lives on the guest's disk,
so editing the definition changes nothing in a created workload. `status`
says so (`seed: changed since create`). To apply it: `hps-workload destroy
<name>`, `hps-workload define <name> --replace` (or edit the file), then
`create` and `start`; the disk is written fresh.

### Access keys

`access.ssh_keys` names the public keys that may log in to the guests of the
workload. It is one list for the workload, not one per VM. When `create`
composes the seed of a VM, it merges the keys into the top-level
`ssh_authorized_keys` list of the seed's `user_data`, which cloud-init installs
for the image's default user (`debian` on the Debian generic cloud image). The
seed document that reaches `vm-seed-write` is the one with the keys in it;
the keys travel on its stdin like the rest of the seed.

The merge adds to what `user_data` already says. A `user_data` that has an
`ssh_authorized_keys` list keeps its lines and gains the keys it is missing,
in that list; one without gets the list at its end. A key is the same key when
its type and base64 text agree, whatever its comment, so a flavour that puts
the same key in both places yields one entry. Every other byte of `user_data`
is as the definition has it. A definition with no `access.ssh_keys` (or an
empty list) composes the same seed as before, byte for byte.

The merge is a text edit, so `define` and the `create` of a workload that has no
record yet accept it only for a `user_data` it can edit with certainty, and
refuse the others, naming the workload and the VM. A definition stored before
the keys were read keeps loading with the check it always had, in every other
verb (`start`, `stop`, `status`, `autostart`, `destroy`, `set` and the rest):
the keys are checked as loose public key lines, and a seed the keys cannot be
merged into goes out as stored, with a note that the keys are not applied. The
refused forms are: a `user_data` that starts with anything but
`#cloud-config`, one with a top-level `users:` list (there is then no one
default user: put the keys in that list), and an `ssh_authorized_keys` that is
a flow list with items, repeated, or holds more than plain key lines.

Each key is checked at `define` as one line `<type> <base64> [comment]` with a
type from the table above, a base64 text whose own type string agrees with the
type, at most 2048 bytes, and a comment of printable ASCII. An options field, a
private key, two lines, a type outside the list or more than 32 keys is
refused with the workload name and the index of the key (`ssh_keys[1]`); the
refusal never repeats the value. Keys are added to `user_data` as quoted
YAML strings.

What reaches which guest:

| Guest | Effect |
| --- | --- |
| `boot: disk` VM with a `seed`, at its first boot | cloud-init installs the keys for the default user |
| `boot: disk` VM without a `seed` | `create` composes a seed of the keys alone and writes it; cloud-init installs the keys for the default user at the first boot. `define` prints a note naming the VM |
| `boot: network` VM | none, as it has no image and no seed; `define` prints a note naming the VM |
| a guest that exists already | none until it is created again, see below |

**A VM with no seed gets one made of the keys.** For a `boot: disk` VM whose
definition has no `seed`, and a workload whose `access.ssh_keys` is not empty,
`create` composes a minimal seed and writes it with the same `vm-seed-write` step
(key `seed:<vm>`, right after `vm-image-write`) that a seeded VM has. Its
`user_data` is `#cloud-config`, the `ssh_authorized_keys` list and, when the guest
sits on a network the boot server has an address on, the time service (below);
its `meta_data` is `instance-id: <vm>` and `local-hostname: <vm>` (the two lines
`vm-seed-write` writes for a seed with no `meta_data`), so the guest's hostname is
the VM's name. The guest keeps the network configuration its image gives it: the
seed has no `network_config`. A workload created before the hostname was set has
`instance-id: <vm>` only in its seed and `status` reads it as written. The seed is written
into the image's own filesystem, so `vm-define` needs nothing for it: a VM defined
without a seed has no seed disk to attach and none is added. The keys are for the
image's default login user (`debian` on the Debian generic cloud image), and for
no other account.

**The time service of that seed.** The seed `create` composes also carries
cloud-init's `ntp:` module: `pools: []` and `servers: ["<ip>"]`, the IPS address
(cluster key `network_dhcp_ip`) of each network of the VM whose `cidr` holds that
address, once. The guest then follows the boot server alone, not the image's
public pool, which is what an air-gapped cluster needs. A guest on networks the
boot server has no address on (a workload network of its own, a vxlan network, no
layout) gets no `ntp:` block. A seed the definition gives a VM is never changed
this way: only the keys are merged into it, as above. The servers written are kept in
the VM's record (`seed_ntp`) and `status` compares with those, so a record made before
this change reads `as written` and a later change of the IPS address is not a changed
seed. The cloud-init `ntp:` module configures the time client the image has (on the Debian
generic image: the client cloud-init finds installed); it does not clear a client's own
fallback list, which is not reached while a named server answers.

This happens at the first `create` of a workload, and at a `create --resume` of a
create that planned it (its record carries `seed_planned` for the VM, and the step
is run again unless it is recorded done). It never changes a workload that exists:
a record made before this behaviour has no `seed_planned` and no `seed_keys`, so
`status`, `start`, `stop`, `report`, `autostart` and a `create --resume` of it read
and do what they did before, whatever `access.ssh_keys` says now; the keys of such
a workload reach a guest at its next `create` (destroy and `define --replace`
first). A seed the definition gives a VM stays its own: the keys are merged into it
as above, and a seed with its own `users:` list is refused at `define` when the
workload has keys. A definition without keys, and a `boot: network` VM, get no
seed. `status` compares the seed composed from the definition with the one
written, so a key added or removed later shows as `changed since create` or
`written at create; the definition has none now`.

**A key added later needs a re-create.** The keys are part of the seed, and
cloud-init reads the seed at the guest's first boot only. `status` compares the
seed composed from the definition with the one written at create and says
`seed: changed since create (destroy and create to apply it)` once a key is
added or removed in the definition. HPS writes the seed at `create` and does
nothing else: it never logs in to a guest, edits its `authorized_keys` or asks
cloud-init to run again. A record made before the keys were read has no
`seed_keys` mark, and `status` compares the stored seed for it as before. To give a running guest another key, add it by hand,
or `destroy`, `define --replace` and `create` the workload (the disk is written
fresh). An edit of `access` or `seed` of a machine that exists is stored (`STORED`) and says so: it is used at the next create.

`hps-workload set` has no option for `access`. The definition of an existing
workload changes through `define --replace` (an edit); the keys are on the disk already, so an edit of them is stored and
reaches a guest at its next create.

HPS learns a guest's address from the DHCP lease (`hps-workload status` and
`list`, see "Finding workloads, images and addresses"); it reads no line of the
guest's serial console for it. The seed made of the keys alone has no unit that
prints one, so the guest's console carries no `HPS-READY` line: the address is
the `address` line of `status`. A flavour seed that prints `HPS-READY` does so
for the readers of the console (`hps-workload console`), not for HPS.

To check a guest (its address from `hps-workload status`): `ssh -i <private key> <default user>@<address> true`
exits 0 for a listed key, and `cat ~/.ssh/authorized_keys` on the guest shows
each key once.

### The proxy reaches services as well as login shells

The lab segment has no route out but the egress proxy (`lab/egress-proxy.pl`).
A flavour's seed, rendered with `--proxy URL` by the hps-workloads skill, hands
that proxy to everything that can need it, not only to a login shell:

| Where | What the seed writes | Reached by |
| --- | --- | --- |
| `/etc/environment`, `/etc/profile.d/hps-proxy.sh` | `http_proxy`, `https_proxy`, `no_proxy` and the upper-case names | ssh sessions (login or not) and login shells |
| `/etc/systemd/system.conf.d/hps-proxy.conf` | `[Manager] DefaultEnvironment=` with the same six variables | every system service and the jobs it starts (a ctrl-exec agent, a build) |
| `/etc/systemd/user.conf.d/hps-proxy.conf` | the same, for the user manager | rootless services of a user (rootless podman) |
| `/etc/gitconfig` | `[http] proxy = URL` (the file `git config --system http.proxy` writes; written directly, so it holds whether git is installed now or later) | `git fetch` and `git clone` over https from any process |
| `podman.service.d/hps-proxy.conf`, `docker.service.d/hps-proxy.conf` under `/etc/systemd/system/` | `[Service] Environment=` with the same variables; only in the container host flavours (`podman-host`, `odoo-test`) | podman's own service and a Docker daemon the project installs later (a drop-in for a unit that does not exist yet applies when it appears) |

The seed also runs `systemctl daemon-reexec` before it installs anything, so
the manager's `DefaultEnvironment` is in force for the first service that
starts. Without `--proxy` each of these files holds one comment line and the
guest stays offline. `video-edit` is not a container host and gets no podman or
Docker drop-in. A VM made from an older seed is changed by hand (or
re-created); a seed applies once, at the first boot.

### Writing and reading a definition

```
hps-workload define <name> [--replace] [--dry-run] [--json]   < <name>.json
hps-workload show-definition <name>
```

`define` reads the JSON definition on stdin (at most 1 MiB) and checks it with
the same code `create` uses to load a definition (the table above, the
`network_layout` nets included, and the workload `name` equal to `<name>`).
It refuses (3) an existing definition unless `--replace`. `--replace` of a workload that exists (a registry record
`workload_<name>`) is an edit of the machine: see "Editing the definition of a machine that exists" below. A symlink at the path is never replaced. The file is written as given
(a final newline added) through a temporary file in the same directory and a
rename: a new file is mode 0664 with the directory's group (the shared `hps`
group), a replaced one keeps its mode, owner and group. `--dry-run` checks
everything and writes nothing. Every define that writes, an operator's and a
tenant's, holds the define lock (`workloads/.define.lock`) from its first check
to the write, so `hps-segment remove`, which checks under that lock that no
stored definition names the segment, cannot interleave with it. A dry run takes
no lock. Exit 0 ok, 2 usage (a bad name), 3 refused.
`show-definition` prints the stored file as it is (4 when there is none).

`hps-workload forget <name> [--dry-run] [--json]` removes a stored definition that has no workload behind it (a leftover
of a `destroy` without `--forget`, or of a define that was never created). It is refused (3) when a registry
record exists for the name (the operator uses `destroy <name> --forget`) and when there is no definition. What a
definition alone holds is the file and the DHCP reservations of its NICs, with the DNS names published from them;
`forget` removes the file and releases the reservations (`hps-workload reserve` records them, `destroy --forget`
releases them the same way). The `workload_<name>_destroyed` audit key records an earlier destroy and stays.
It writes an event line (`forget <name> ok`), takes `--dry-run` (it lists what would go) and `--json`, and is open
through ips-admin like `destroy`; a tenant credential cannot run it (a tenant uses `hps-tenant ... destroy
--forget`). A forgotten definition no longer counts in `hps-workload capacity`.
Through the operator API: `hps-workload-define` (`docs/OPERATOR.md`).

### Finding workloads, images and addresses

```
hps-workload list [--project <P>] [--tenant <T>] [--defined] [--json]
hps-workload images [--json]
hps-workload capacity [--json]
hps-workload status <name> --json          (per VM: addresses)
```

`list --defined` adds the stored definitions that have no machine (never created, or destroyed without `--forget`), with the state `defined`, their project, class, VM count and tenant from the definition and no address or time of creation. The plain `list` shows machines only, as the browser reads it; `hps-tenant <tenant> list` shows the tenant's own definitions with no machine in its list, marked `defined` in the STATE column and in `--json`.

`list` shows every recorded workload (a `workload_<name>` key of the cluster
configuration; the `_destroyed` audit keys are not workloads): name, project
(from the stored definition; `-` and null when the definition is gone), state,
class, compute host(s), VM count, the first address, `created_at` and tenant (the last column,
`-` for none).
`--project P` keeps one project's; `--tenant T` keeps the workloads whose tenant is exactly `T` (a prefix
matches nothing). `--json` is `{"workloads": [{name, project,
state, class, hosts, vms, addresses, created_at, tenant}]}` with every address as `{vm, net, mac, ip,
source}`, and `tenant` null for a workload that has none.

An address is a DHCP lease: the IPS's dnsmasq leases file
(`/var/lib/misc/dnsmasq.leases`, or `HPS_DNSMASQ_LEASES`; lines `expiry mac ip
name client-id`) matched by the MAC of the VM's NIC (the recorded MACs, in NIC
order, with the layout network of each NIC's bridge). An expired lease is none.
`status --json` gives each VM `addresses: [{net, mac, ip, source:
"dhcp-lease"}]`, the empty list when no NIC holds a lease (a VM on a network
the IPS does not serve, or one that has not asked yet); an address is never
inferred from anything else. The text `status` prints one `address` line per
lease.

`images` lists the catalogue the IPS holds: each `hps-resources/images/<name>.qcow2`
with its size in bytes, modification time and the sha256 of `<name>.sha256`
(null, and `no checksum` in the text, when that file is missing or malformed;
such an image is not in the catalogue for `define` or `create`). `define`
refuses (3), also with `--dry-run`, a VM whose `image` is not in the catalogue,
and the message names `hps-workload images` and the images it holds.

The zvol of a local leg is `<pool>/enc/vm/<workload>-<vm>-<disk>` (guest disks
live under `<pool>/enc/vm`, where `leg-resolve` looks; `storage-zvol-create` makes
that dataset when absent); the mirror is
`<vm>-<disk>` (`/dev/md/<vm>-<disk>`). The portal of a remote leg is its own
`portal`, else the portal of the export recorded on that host (`storage_exports`),
else that host's registry `IP`.

### DHCP reservation per NIC

A project registers a VM's address with other things (an agent's pairing, a
helper script, its own notes), and a lease can change after a long stop or an
IPS rebuild. So a workload NIC on a network the IPS serves keeps its address:

```
hps-workload reserve <name> [--dry-run] [--json]
```

The NIC's current lease is reserved for its MAC when it is first recorded: an
existing workload keeps the address it has now. `status` and `list` only read
(IPS-33). The reservation is recorded by the verbs that change state: `create`,
`start`, `stop`, `suspend`, `resume` and `resume-paused` record that of a NIC that
holds a lease at that moment (a `start` often returns before the first lease: the
next such verb records it), and `reserve <name>` is the explicit verb, the one to
run for a workload that already exists (it touches no VM and needs none to be
running). The reservation is recorded with the workload, in the cluster key
`workloadnet_<name>`, by VM and NIC index (`{nic, net, mac, ip, since}`), and
`status` shows it: `address 10.100.1.162 (prov, 52:54:00:..., dhcp-lease,
reserved)`; a lease with no reservation reads `(..., dhcp-lease, not reserved:
hps-workload reserve <name>)`. `status --json` and `list --json`
mark the address `"reserved": true`, give `"reserved_ip"` instead when the NIC
still holds a different lease (the reservation takes effect at renewal), and
show `"source": "reservation"` for a NIC with a reservation and no lease now
(stopped, lease expired). An address that a registered host, the IPS or
another workload holds is never reserved; `reserve` says so.

- **A re-created VM keeps the address.** `destroy` keeps the reservation (and
  the definition, as it always has); the next `create` has new MACs and the
  reservation moves to them, so the VM comes up on the same address.
- **`destroy --forget` releases it.** The workload and its reservations are
  gone.
- **The path is the registered hosts' own.** The reservation is published as
  `services/workload_hosts` (rows `host <mac> <ip> <label> <dns|->`), and
  `dns_regenerate` (`build_dhcp_addresses_file`, `build_dns_hosts_file`) writes
  them to `dhcp_addresses` and `dns_hosts` beside the registered hosts, with the
  same duplicate checks: a MAC, address or name a registered host holds is not
  given again. `hps-workload` runs `scripts/hps-forget-hook.sh dns-dhcp` (the
  program `hps-onboard forget` uses; `HPS_WORKLOAD_DNS_CMD` overrides it, empty
  for none) whenever the published file changed, so dnsmasq re-reads its files
  at once. NIC 0 is known by the VM's name, the others as `<vm>-nic<i>`. A
  destroyed workload's name stops resolving; its reservation stays.

### DNS for a workload's names

A project tests flows that depend on names (an instance or an alias whose name
must resolve to the VM) without a public zone. The definition asks for it:

```json
{"name": "demo-pods", "project": "demo", "dns": ["*"], "vms": [...]}
```

`dns` is a list of patterns, and `"*"` is the one that exists (any other value
is refused, naming the supported ones; the check is one table in
`HPS::Workload::Net` so a further pattern is one entry, one case in the
publisher and one row type in the generator). With `"*"` the IPS's dnsmasq
answers `<vm>.<cluster domain>` **and every name below it**,
`*.<vm>.<cluster domain>`, with the address reserved for NIC 0 of each VM of the
workload ("DHCP reservation per NIC": the answer is the reserved address, so it
needs one; `status` or `reserve` makes it). On the lab, whose cluster domain is
`lab.hps`, `odoo-clustertest` answers `odoo-clustertest.lab.hps` and
`anything.odoo-clustertest.lab.hps`. The names are those of the IPS's resolver;
`10.100.1.1` is the DNS server the guests are given, and ai-dev's own resolver
is separate (`hps-workloads` skill, "The network").

The pieces: `hps-workload` publishes a `wild <label> <ip>` row for each VM of a
workload that exists, beside the `host` rows of the reservation in
`services/workload_hosts`; `dns_regenerate` writes each as
`address=/<label>.<domain>/<ip>` to `services/dns_wildcards`, which
`dnsmasq.conf` includes (`conf-file=`). dnsmasq reads `address=` lines only at
start, so when that file changed `dns_regenerate` writes `dnsmasq.conf` again and
restarts dnsmasq (`supervisor_restart_service`: a moment without DHCP and DNS,
then the leases file as it was), where every other regeneration is a reload.
The rows follow the workload: a plain `destroy` removes the wildcard (the
reservation stays), `create` brings it back, `destroy --forget` removes it with
the reservation. A name a registered host holds is never taken over, a label
that repeats is skipped, and every label and address is checked as a name and an
address before it is written.

### Egress hosts: allowed per workload, never by the definition

The lab egress proxy (`lab/egress-proxy.pl`) lets everyone reach its default
list and nothing else. A host that one kind of workload needs, and that is
not to be open to every machine, is allowed for that workload's address only
(owner 2026-11-13 and 2026-11-17: Docker Hub's blob CDN
`production.cloudfront.docker.com` for the docker and podman flavours, per
workload, not on the default list).

A definition declares what it needs, and the declaration grants nothing:

```json
{"name": "demo-pods-20261117", "project": "demo", "flavour": "podman-host",
 "egress": ["production.cloudfront.docker.com"], "access": {...}, "vms": [...]}
```

| Field | Rule |
| --- | --- |
| `flavour` | optional, `^[a-z][a-z0-9-]{0,31}$`: the kind of workload (the skill's renderer sets it to the flavour's name) |
| `egress` | optional, a list of at most 16 lower-case host names of two labels or more (no wildcard, no port, no address, no upper case); a repeat is dropped |

`hps-workload egress [--project <P>] [--json]` lists the recorded workloads
whose definition declares `egress`: name, project, flavour, state, the hosts
and the addresses (the DHCP leases of their NICs, see "Finding workloads,
images and addresses"). It reads and changes nothing. `--json` is
`{"egress": [{name, project, flavour, state, egress, addresses}]}`.

The proxy is on the dev host, not on the IPS, so the allowance is made there,
from that output, by `lab/egress-allow`:

```
lab/egress-allow --out /srv/projects/hps/lab/egress-allow.list
```

It runs `scripts/lab-op hps-workload egress --json` (or reads `--input FILE`)
and writes one `IP=host,host` line per workload address. It accepts a host only
when `lab/egress-approved`, the owner's plain list (`<flavour> <host>` per line;
it starts with the one CDN host for `podman-host` and `odoo-test`), has a line
for that flavour and that host. Anything else is refused: the message names the
workload, the host, the flavour and that file, the exit is 3, and the allowances
that are approved are still written. A definition that declares a host the
owner has not approved for its flavour therefore gets nothing, and a
definition cannot add a line to the list. A workload with no address yet is
noted and skipped; run the tool again once it has one.

`set` is the same idea for three fields, kept as it is (`define --replace` edits them too). The declarations of a workload that exists are changed with `hps-workload set <name> [--flavour F|none]
[--egress h1,h2|none] [--dns wildcard|none] [--dry-run] [--json]`. It changes
exactly those three fields of the stored definition (`flavour` is the label the
approved list is looked up by), checks the whole new definition as `define` does,
and changes nothing else: not the record, not a VM, no other field. `none`
removes a field; `wildcard` is `"*"` (the operator token filter has no `*`). A
changed `dns` takes effect at once (the DNS files are regenerated); `egress` is
for `lab/egress-allow`, which the hps project runs afterwards.

`set` also changes two fields of one VM: `hps-workload set <name> [--vm <vm>]
[--provides-network on|off] [--priority 1-5] [--dry-run] [--json]`. `--vm` names
the VM; it may be left out only when the workload has one VM (two or more: refused,
exit 2, `--vm <vm> says which`). `--provides-network` and `--priority` need a VM, and
`--vm` needs one of them. An unknown VM is refused (3, `has no VM`), a priority that
is not 1 to 5 or a `--provides-network` that is not `on` or `off` is a usage error
(2). Each writes only that field of that VM into the stored definition, which is
checked as `define` checks it; no node is called and no other field changes.
`off` removes the key. `provides_network` is kept in step in the record
(`vms.<vm>.provides_network`, written or removed); `priority` is not in the record.
When it takes effect: `provides_network` at the next autostart of the host.
`priority` when the VM is next started: `start` passes it to the node as `vm-start
--priority`, and `vm-start` writes it to `/run/hps/guests/<vm>`, where
`hps-shutdown-storage` reads it at the node's shutdown. `vm-start` on a guest that
already runs does nothing but rewrite that entry (and the VLAN settings), so a running
guest keeps its old stop order until `hps-workload start <name> --vm <vm>` is run on
it, which does not restart it. To make a router start first and stop last:
`hps-workload set router-s3 --provides-network on`, then `hps-workload set router-s3
--priority 1` (and `hps-workload start router-s3` to update a running guest). The
options are plain tokens and pass the `ips-admin` argument gate: through the operator
API, `hps-op --cred FILE hps-workload set router-s3 --provides-network on`.

`set --vm <vm> --boot-server <workload[/vm]|none>` writes the VM's `boot_server`
(`none` removes it). The value is a plain workload name, or `workload/vm`; because the
operator API passes no `/`, `workload:vm` is accepted too and stored as `workload/vm`. The VM must
boot from the network and must not name itself (refused, 3, by the same check as `define`). Like the
other per-VM fields it writes the stored definition only, honours `--dry-run`, touches no node, and the
record does not carry it. It takes effect at the next autostart of the host and the next `start` of the
VM. For the six nodes of the nested cluster `s1`, whose boot server is the workload `s1-ips`:
`hps-workload set s1-tch-001 --boot-server s1-ips`, and the same for each node.

Booting from a chosen NIC
: A network-boot VM with several NICs on one segment boots from the first, because that one is answered first.
  `set <name> [--vm <vm>] --boot-nic <n|none>` writes the VM's `boot_nic` (a number: 0 is the first entry of
  `nets`, as `hps-workload reserve` numbers them; `none` removes it). It must name a NIC the VM has and the
  VM must boot from the network (refused, 3, by the check `define` makes). It writes the stored definition only,
  honours `--dry-run` and touches no node. It reaches the guest at the next `start` after the guest is shut off:
  `start` compares the stored `boot_nic` with the one the guest was defined with (the record keeps create's
  `vm-define` arguments, and a re-define updates them) and, when they differ, re-defines the guest in place
  with `vm-define --replace` and its recorded MACs, then starts it. A plain `stop` and `start` of an unchanged
  guest re-defines nothing; a guest the host lost (its compute host rebooted) is re-defined as before, with
  the field. A running guest is left as it is and keeps its order until it is shut off and started. The node's
  `vm-define` must know `--boot-nic`: `create` and `start` ask first, change nothing and refuse naming the cause when
  it does not. A pinned node needs a new image pin for that; a starter node gets the script with the bundle.
  For the nested cluster `s1`: `hps-workload set s1-tch-004 --boot-nic 1`, `hps-workload stop s1-tch-004`,
  `hps-workload start s1-tch-004`; and back with `--boot-nic none` (or `0`), stop and start again.

Changing a disk's throughput limit
: `set <name> [--vm <vm>] [--disk <disk>] [--disk-mbps <n|derived>] [--disk-iops <n|none>]` writes the disk's
  `mbps_max` (a whole number of MiB/s, 1 to 999999, as `define` checks it) or `iops_max` (1 to 99999999) into the
  stored definition; `--disk-mbps derived` removes an explicit `mbps_max` and puts in its place the figure
  `define` derives (`tenant_write_fraction` of the lowest measured pool write speed of the disk's storage hosts,
  with its `mbps_max_derived` text; no figure measured: the disk has no `mbps_max`, and the verb says so);
  `--disk-iops none` removes `iops_max` (it is never derived). `--vm` may be left out when the workload has one
  VM, `--disk` when the VM has one disk (otherwise usage, exit 2, listing the disks); an unknown VM or disk is
  refused (3). It honours `--dry-run` and touches no node. It reaches the guest at the next `start` after the
  guest is shut off, the way `--boot-nic` does: `start` compares the limits in the definition with those the
  guest was defined with (the record keeps create's `vm-define` arguments) and, when they differ, re-defines the
  guest in place with `vm-define --replace` and its recorded MACs, then starts it; the record then holds the new
  limits. A running guest keeps its limits until it is shut off and started: nothing is applied to it live, and
  the verb says so. A guest the host lost is re-defined with the new limits as before. An unchanged guest
  re-defines nothing, and an edit of the definition other than these limits still refuses the re-define of a lost
  guest.

The proxy takes the file as `--allow-for-file FILE` and reads it at every
connection, so an allowance follows a workload without a restart of the proxy:
run `lab/egress-allow --out FILE` after a create, a destroy or a change of
address. `--allow-for IP=hosts` on the command line still works and is added.

### Running a script and copying an image: `hps-vm`

The hps-workloads skill's `bin/hps-vm` (on ai-dev, beside `hps-ssh`, which it
calls for the ssh) takes two steps a project otherwise writes for itself, so
that one permission rule on one binary covers every project:

```
hps-vm run <project> <vm> <script> [--as <user>]
hps-vm load-image <project> <vm> <image:tag>
```

`run` feeds the local file to `bash -s` on the VM (`sudo -u <user> -H bash -s`
with `--as`). `load-image` streams `docker save` (else `podman save`) of the
image on ai-dev into the VM's `docker load` (root, through sudo) when the VM has
docker, else its `podman load` (rootless). Project, VM, user and image are
checked against strict patterns before anything runs, and the remote commands are
fixed text: nothing a caller passes reaches a shell. It adds verbs only; `hps-ssh`
is as it was.

### Names and lifetime: the date suffix means "destroy me"

A workload's name is the definition's file name, the key of its record, the prefix
its zvols and mirrors were made with, and (through the seed) the guest's hostname
and any agent identity made from it. `hps-workload rename <old> <new>` changes it
for a workload whose machines are stopped, and only what HPS holds (the
definition, the record, the reservations, the machine names): the volumes keep the
names they were made with, and the guest's own host name is the guest's, which HPS
does not change (see "Renaming a workload"). The skill's naming rule is still to
get the name right the first time. A transient VM is `<project>-<purpose>-<YYYYMMDD>`, and the
date suffix marks "destroy me after this task", not "made on". A VM that may
live beyond one task is named without the date from the start
(`<project>-<purpose>`), with the reason in the request and in the project's
docs. A transient VM that turns out to be wanted for longer keeps its name and
its date, and is said to be persistent where the project records it; renaming it
is possible but leaves the guest's own host name and any identity made from the old
name as they were, so decide the name before the first create.

### The owner's key

`hps-flavour render` puts the owner's public key into the definition and the
seed by default, beside the project's, so the owner can log in to a VM on their
own hardware without asking the session: the key file named by `HPS_OWNER_KEY`,
else `~/.config/hps-workloads/owner.pub` (one public key line, never a private
key: the renderer refuses a file that looks like one). `--owner-key FILE`
(repeatable) names other keys instead, `--no-owner-key` leaves the owner out. When
neither file exists the render goes on without and prints `owner-key: owner key:
none ...` with the two ways to set one. No key path was recorded anywhere in the
tooling before this: the owner sets it once.

## Operations

`hps-workload create|start|stop|destroy|status <name> [--vm $VM] [--dry-run] [--json] [--resume] [--forget]`,
`hps-workload console <name> [--vm $VM] [--lines N] [--json]`,
`hps-workload report <name> [--vm $VM] [--no-probe] [--since N{m,h,d}] [--json]`,
`hps-workload grow-disk <name> <vm> <disk> <new size> [--dry-run] [--json]`,
`hps-workload drop-disk <name> <vm> <disk> [--dry-run] [--json]`,
`hps-workload rename <old> <new> [--dry-run] [--json]` (a stopped workload under another name, below),
`hps-workload release <name> [--dry-run] [--json]` (a stopped machine that becomes a host VM of a bootstrap host, "Releasing a workload" below),
`hps-workload list --kept [--tenant <T>] [--json]`
(and `define`, `show-definition` above, which make no node call).
Each operation is an ordered list of node calls (`--dry-run` prints it, changes
nothing). A node call that exits non-zero ends the run at once.

`create`
:   Per VM, in definition order: `storage-zvol-create` (through
    `HPS::Storage`, on the compute host) for the local leg; `image-fetch`
    (once per image and host; `--from http://<network_dhcp_ip>/images/<image>.qcow2
    --sha256 <sum> --dest /$POOL/enc/images`); `mirror-create <vm>-<disk>` with
    the two leg specs (`local:<zvol>`, `iscsi:<portal>:<iqn>`); `vm-image-write`
    (base image onto the first disk only); `net-bridge-ensure` when the host's `nets` key
    lacks a network of the VM (the key is extended first, because the node reads
    it; it is put back if the call fails; vxlan nets are never added to it);
    `net-vxlan-ensure <vni> <bridge> --local <ip> --peer <ip>... --mtu <mtu>`
    for each vxlan net of the VM, once per compute host and net (local and
    peers are the transit addresses, `HPS::Vxlan`; a compute host that is not a
    transit host refuses the plan, 3); `vm-define` (one `--disk <device>` per disk in definition order: `/dev/md/<name>` or `/dev/zvol/<dataset>`,
    one `--net <bridge>` per net from the layout, with that NIC's `--nic-model`,
    `--vlan-pvid` and `--vlan-tagged`, then `--disk-bus` and `--smbios`). A VM
    with a `seed` gets `vm-seed-write <vm> --disk <boot disk>` (the seed on
    stdin) right after its `vm-image-write`. Refuses (3) if the workload
    already exists. `--resume` continues a `creating` workload: steps already
    recorded in `done` are skipped. A create cut at any step is finished by `--resume`: the node steps that make a volume (`storage-zvol-create`,
    `iscsi-export`, `mirror-create`) answer success for what is already there as asked, so a cut before their record is only run again; a
    cut during the image write, or after it and before its record, is written again: the record says the image write was the step being attempted
    and the root volume was made by this create (its `zvol:` or `mirror:` step is in `done`), so `vm-image-write` is called with `--resume-own`, which
    the node script honours only for a disk its own earlier write marked (`/run/hps/image-write/<vm>`); the `note:` line says so. A disk of a machine
    that never started holds nothing of the tenant's. A disk that held data before this create (a kept disk attached, a host disk, a zvol that was
    there already) has no such record or no such marker and is refused as before, `has data in its first sector`; a node image older than this
    flag is run in the plain form and refuses as before (`--image-written` remains the operator's way on). The image write is recorded the moment
    `vm-image-write` returns. `create --resume --image-written` is an operator
    assertion that the image on the root disk is complete (the create was cut
    off after `vm-image-write` wrote it but before the step was recorded, and a
    plain resume is refused: `/dev/md/<vm>-root has data in its first sector`):
    the resume skips `vm-image-write`, records it as done with
    `image_written_by: operator` on the VM, and says what it skipped (a `note:`
    line; `--dry-run` shows it too). Refused when no image write is pending, and
    for a VM whose disk this create never made. The record also keeps each
    iSCSI leg (`vms.<vm>.disks.<disk>.remote`: `host`, `iqn`, and `dataset`, the
    zvol the storage host exports for that iqn); `create` does not make those
    zvols (the operator does, with `hps-storage <host> zvol-create` and `export`),
    so the record is what `destroy` removes. The exception is a leg marked `managed`
    (a tenant's mirrored disk): before the mirror and the VM, `create` runs on the leg's host
    `storage-zvol-create` (at the disk's size, in the host's pool) and `iscsi-export` (to the
    compute host's initiator only), keyed `rzvol:` and `rexport:` in the record's `done` list so
    `--resume` skips them; the record's `dataset` is set for it from the start, and `managed` is
    kept in it. The leg resolution itself happens on the node
    (`mirror-create` calls `leg-resolve`).

`start`
:   VMs in priority order (1 first; at one priority the storage providers first): `net-vxlan-ensure` for each vxlan net of
    the VM (once per compute host and net; idempotent, and the node runs from
    RAM, so a reboot lost the link; the call also brings the peer list up to
    date), `mirror-assemble` (mirrored disks only; a
    VM on local legs only has none), `vm-status` (read-only), then `vm-start`.
    Records `running`, `last_owner` (the compute host) and `started_at`.
    A node runs from RAM, so after its reboot libvirt no longer has the VM's
    definition while the zvols and legs are still there. When `vm-status`
    exits 4 (not defined), `start` re-defines the VM before `vm-start`:
    `vm-define` with exactly the arguments `create` used (the same builder:
    disks, nets with their `--nic-model`, `--vlan-pvid`, `--vlan-tagged`,
    `--disk-bus`, `--smbios`, `--image`) and the recorded MACs, one `--mac`
    after each `--net`. No zvol create, image fetch, mirror create or image
    write. A VM with no recorded MACs (a `boot: disk` VM whose MACs were never
    read) gets new ones from libvirt; a second `vm-status` reads them back into
    the record. A defined VM is started as before, and its `vm-status` MACs are
    recorded when the record has none, so a later re-define keeps them.
    The re-define is refused (3), and nothing is defined or started, when the
    definition no longer matches the record: another compute host, other disk
    names, devices or leg specs, a MAC count that is not the NIC count, or
    (records whose `create` stored them, `define`) other `vm-define`
    arguments; the message names the difference. Put the definition back, or
    destroy and create the workload. The re-define and the second `vm-status`
    are plan steps marked `only if vm-status reports <vm> not defined`: they
    appear in `--dry-run` (with `refused then: <why>` when a re-define would
    be refused) and are shown `(skipped, not needed)` when the VM was defined.
    After a restart of the compute host the IPS runs this `start` by itself for
    every guest recorded running ("Guests after a host restart").

`stop`
:   Reverse priority (consumers before providers at one priority): `vm-stop`, then `mirror-stop`. Records `stopped` and `stopped_at`. A VM that is itself a cluster node (the builder) is then stopped, not down: `hps-monitor` does not call it while its record says `stopped` or `suspended` (docs/MONITORING.md). `vm-stop` waits for the guest's own shutdown and never forces (a paused guest cannot shut down, so `vm-stop` refuses it with 3 and names `resume-paused` and `--force`; with `--force` it is destroyed at once); `stop --force` passes `vm-stop --force` (the graceful wait, then `virsh destroy`) for a guest that cannot shut down, such as one whose root filesystem went read-only.

`restart [--force] [--dry-run]`
:   `stop`, then `start`, of the whole workload: the two steps of `HPS::Workload::restart_steps`, which `hps-tenant <tenant> restart` runs too. Each half is the verb as it stands alone, with its own refusals and exit codes (a workload with no record is not found, 4, at the stop half and `start` is not run; `start` keeps its boot gate). `--force` is passed to the stop half. It stops at the first half that does not end 0, prints `restart <name>: stop failed (exit N); nothing was stopped or started; start was not run` (or `restart <name>: start refused (exit N); stop done`; `refused` stands for exit 3 and 4, `failed` for any other) and exits with that half's code. On success the last line is `restart ok: workload <name>`. `--dry-run` shows both halves. It takes no `--vm` (the halves are of the whole workload) and no `--json` (two outputs). The workload is down between the halves: a guest that has a boot gate waits for it as `start` does.

`suspend [--vm <vm>]`
:   Saves each VM's memory to a file and stops it, so a planned host reboot does not end a long job (see "Suspend and resume"). Per VM, consumers first like `stop`: `vm-save <vm> --state /<pool>/enc/state/<vm>.save`. Nothing else stops. Records `suspended` with `state_file`, `saved_at` and `size_bytes`. A suspended VM refuses `suspend`, `start` and `stop` (3), each pointing to `resume`.

`resume [--vm <vm>]`
:   Per VM in start order: the VXLAN links and `mirror-assemble` (a rebooted host lost both), `vm-status` and, when the host lost libvirt's definition, `vm-define` from the definition and the record (as `start` does, with the same refusal when the definition has changed), then `vm-restore <vm> --state <file>`, which removes the state file. Records `running`. A VM that is not suspended refuses (3). For a guest that is paused in memory (a disk I/O error), not suspended to a file, the verb is `resume-paused`.

`resume-paused [--vm <vm>] [--any-reason]`
:   Resumes a guest the hypervisor paused on a disk I/O error (`vm_disk_error_policy` `stop`, the default; `docs/STORAGE-FAULTS.md`). It is not `resume`: `resume` restores a guest that `suspend` saved to a state file and stopped (`vm-restore`, the guest is not running); `resume-paused` un-freezes a guest that is still in memory on its compute host (`vm-resume`, `virsh resume`). Per VM in start order, `vm-status` and then `vm-resume <vm>` for each VM that is paused (with `--vm`, only `vm-resume` for that VM, and its refusal is the answer). `vm-resume` checks every disk of the guest first (a mirror assembled with a leg in sync, a zvol pool ONLINE) and refuses (3) naming what is wrong, and refuses a guest paused by an operator unless `--any-reason`. A VM that is not paused is left alone and noted (`note: VM <vm> is running, not paused: not resumed`). Changes no record. A suspended VM and a draining host are refused (3). The healer does the same by itself for a `guest-paused` issue (`docs/ISSUES.md`), never for an operator's pause, a VM recorded `stopped` or `suspended` or a draining host.

`destroy`
:   Allowed in every recorded state (who may run it is ctrl-exec's decision, ADR 0007). From an unfinished create (`creating`) only what the create attempted (its `done` steps and the one running when it stopped, `attempting`) is stopped, undefined or destroyed; the other steps are skipped with a `note:` line. Reverse priority: `vm-stop` (a VM that is not
    defined is tolerated), `vm-undefine`, `mirror-stop`; then
    `storage-zvol-destroy` of every local leg (through `HPS::Storage`); then, for
    every iSCSI leg of every disk, on its storage host: `iscsi-unexport <iqn>` and
    `storage-zvol-destroy <dataset>` (from `vms.<vm>.disks.<disk>.remote`; a record
    from before that existed uses the zvol the host exports for the leg's iqn).
    A leg whose host is not in the registry (an external NAS) is left alone, with
    a `note:`. **A storage host that is down**: that leg is recorded as pending in
    the record (`destroy_pending`), `destroy` prints `destroy INCOMPLETE` with the
    leg and the reason and exits 1, and the record stays (the workload is
    'partly destroyed': only `destroy` and `status` are accepted) until a later
    `destroy` removes just the pending legs and completes; `--forget` given the
    first time is kept for then. `--dry-run` lists every call, the leg removals
    included. The
    registry record `workload_<name>` is removed last, only when every call
    succeeded, and replaced by `workload_<name>_destroyed` (`at`, `by`,
    `forgotten`) for audit; the next `create` removes that audit record. The
    refusals of `HPS::Storage` and of the node scripts hold: an exported zvol,
    a guest that is not shut off, a zvol in use.
    **The definition `workloads/<name>.json` is kept**: destroy removes the
    instance, not the operator's intent, so `create` runs again from the same
    file.

`destroy --forget`
:   As `destroy`, and the definition file is removed too (the audit record
    says `forgotten`). Same exit codes; `--forget` is refused
    (usage, 2) on every other operation. A `boot: network` VM onboards itself
    as a host of the registry, keyed by its MAC; `--forget` also forgets each
    host record whose key is one of the destroyed VMs' own MACs (`vms.<vm>.macs`
    of the workload record), by the code path of `hps-onboard forget`, and
    prints one `forgot registry host <mac> (<name>), the host record of VM <vm>`
    line per host. A MAC with no host record is skipped. A host that
    `hps-onboard forget` would not forget (a pool recorded, storage exports,
    a workload on it) is kept and named in a note; the destroy is done and
    `hps-onboard forget <mac>` finishes it. A host that merely lists the MAC as
    an alias is not touched. Without `--forget` the host record stays.

`status`
:   Per VM `vm-status` and per mirror `mirror-status`; reports the recorded and
    the node-reported state. A failing node call makes the exit status 1 but
    the report is still printed. A stopped (or only defined) machine's mirrors
    are stopped on its host, and `mirror-status` says so with exit 3 (`is not a
    mirror on this node`): that is its normal state, shown as `mirror <name>: not
    assembled (the machine is stopped)` and not a failed call; the same answer
    for a machine recorded running is a failure, and any other failed call still
    exits 1. For a VM with a seed (now or at create) a
    `seed:` line: `as written`, or `changed since create` / `none written`
    (destroy and create to apply it). Each VM also carries its latest
    utilisation, read (read-only, once per compute host) from the host's newest
    `hps-metrics last` `vms` perfdata (`docs/MONITORING.md`, "Per guest"):
    `--json` gives per VM `"utilisation": {"cpu_pct", "rss_mib", "mem_mib",
    "vcpus", "rd_bps", "wr_bps", "rx_bps", "tx_bps", "sampled_at"}` (`cpu_pct`
    of one vCPU, memory in MiB with one decimal, rates in bytes per second,
    `sampled_at` the check's time, ISO UTC), or `"utilisation": null` with
    `"utilisation_reason"` (the host has no monitor sample in the newest
    window, no `vms` check, or does not list the VM, e.g. it is stopped). The
    text output has one `utilisation` line per VM. The other fields are
    unchanged. A guest's history is `hps-metrics series <host> --guest <vm>`.

`console <name> [--vm $VM] [--lines N]`
:   Read-only: `vm-console-log <vm> [--lines N]` on each VM's compute host
    (start order), the tail of the guest's serial console log
    (`/var/log/libvirt/qemu/<vm>-serial.log`). `--lines` 1-10000 (default the
    node's 200). With `--vm` the log alone is printed, else each under a
    `== <vm> on <host>` heading; carriage returns, escape sequences and other
    control characters are removed (tab and newline stay). `--json`: `{vms:
    [{vm, host, rc, log, error}]}`. Works in every recorded state (also
    `creating`); no record is not found (4). Exit 0; 4 when the one VM asked
    for has no log (4 from the node); 1 when any VM's log could not be read
    (the others are still printed). The scale test's board reads the probe
    lines this way, through the operator API (`docs/OPERATOR.md`).

`report <name> [--vm $VM] [--no-probe] [--since N{m,h,d}] [--json]`
:   Read-only: for a VM that will not start, everything on one screen, per VM, in this order.
    Writes nothing (no registry key, reservation, job or state) and calls only read-only node
    scripts (`vm-status`, `storage-zvol-list`, `iscsi-status`, `mirror-status`).

    1. STORAGE. Per disk: mirror name, size, and per leg the storage host (name and address),
       pool, zvol path and iSCSI target name, plus the compute host. These come from the IPS's
       records alone (the workload record `workload_<name>` in `cluster.db`, the definition
       `workloads/<name>.json`, the host registry `IP` and `storage_exports`), so they print
       complete with every node off. Beside them, only when a node answers: the live state of
       the guest (`running`, `paused` with its reason, `shut off`), zvol exists, target exported,
       session logged in, device state, whether the leg is an active member of the array
       (`in-sync`, `rebuilding:37%`, `faulty`, `not-a-member`), mirror `array_state`. A node that
       does not answer reads `not reachable`; it is never an error of the command. The nodes are
       asked at once, one process per node, under one deadline of 10 s, so a node that is off
       costs the deadline once; the storage section is printed before any log is read.
    2. WHY IT WILL NOT START. What prevents a start now. `status` says which case it is (below);
       for a current failure: verb, step, time, the failure line verbatim (`REFUSED legs ...`,
       `FAILED ...`) and its source (the events view, a failed `jobs/` record, an HPS-ISSUE
       trail). A failure that has been fixed since, or a guest that is running, is not presented
       as current: it says that nothing currently prevents a start and the old failure appears
       under LAST ERRORS marked superseded, with the time and what superseded it. Then the open
       HPS-ISSUEs naming the VM, its workload or its mirror.
    3. LAST ERRORS. The newest error lines, newest first (at most 15) within a window (`--since`,
       default 24h, at most 7d; the heading states it, "last errors: newest 15 within 24 h"), each
       with time and source: events view, failed jobs naming the workload, issue trails, the IPS's
       own log, the compute host's syslog for the VM and its mirrors. A line that arrives on two
       paths (the same time and text, with or without its `[tag]` or event marker) is listed once,
       under the more specific source. A name matches only as a whole token (not inside a longer
       word, a hex string or a path). A displayed line has its runs of `#010` escapes collapsed to
       `[ctl]` and is cut at 400 characters with a `...[truncated, N more characters]` mark.
    4. TO RECONSTRUCT BY HAND, in two groups. As an operator (through the operator route):
       `hps-storage <host> up` per storage host and `hps-workload start <name> --vm <vm>`, which
       assembles the mirrors from the recorded legs and starts the guest. In a shell on the IPS,
       when the first group does not do it (`scripts/hps-run.sh` is not available to the operator
       route): `mirror-status <mirror>` and `mirror-assemble <mirror> --leg <spec> --leg <spec>`
       on the compute host, the reconstruction of last resort, with the legs `start` itself uses.

    A fact that is not on record reads `not recorded`; a fact not asked for (`--no-probe`, which
    calls no node) reads `not probed`; a node on an older image that does not print a line reads
    `not reported by this node image`. A key is never left out. Secrets never appear: a string
    that looks like one (the log reader's test) is shown as `[redacted]`. The logs are read from
    the files by `HPS::Workload::LogScan`: only the day files inside the window, one pass per file
    for every name at once, a plain file at most its newest 64 MiB; nothing is cached or indexed.

    `--json` carries everything the text shows; `schema` is 2. Top-level keys, pinned by
    `t/288`: `schema`, `workload`, `cluster`, `generated_at`, `state` (the record's), `probed`
    (boolean), `log_window` (`{since_seconds, hours, max_lines, text}`), `vms`, `notes` (list of
    strings; one says which node did not answer within the deadline). Each element of `vms`:
    `vm`; `compute_host` `{name, address, recorded_from}`; `recorded_state`; `live_guest`
    `{state, reason}` (`reason` is `not applicable` unless paused); `last_owner`; `storage` (a
    list, one per disk); `why_it_will_not_start`; `open_issues` (`{id, kind, state, severity,
    summary, opened_at, last_seen_at, heal_attempts, heal_last_at, heal_last_result, heal_cause}`; `heal_cause` is the healer's `away` (the host was away) or `refusal`, else `not recorded`);
    `last_errors` (`{time, source, line, status, superseded_at, superseded_by}`, newest first;
    `status` is `open` for a failure not fixed, `superseded` for one fixed since, `info` for any
    other line; the two `superseded_` keys read `not applicable` unless superseded);
    `reconstruct` (a list of `{where, command, comment}`; `where` is `operator` or `ips-shell`;
    `command` is `none` when a leg is not recorded and nothing may be guessed). A `storage` element
    is `{disk, mirror, mirror_name, size, mirrored, device, legs, live_mirror}`; `live_mirror` is
    `{host_reachable, mirror_state, array_state}`. A leg is `{index, kind (local or iscsi), spec,
    host, address, pool, zvol, target, portal, size, size_note, recorded_from, host_known, live}`,
    and `live` is `{host_reachable, zvol_exists, target_exported, session, device_state,
    array_member}`: the recorded and the live facts are separate keys. `size` of a leg is the
    disk's size (the leg zvol's own size is not on record; `storage-zvol-list` shows it).

    `why_it_will_not_start` is `{status, at, source, verb, step, line, last_failure, note}`.
    `status` is one of:

    `none-on-record`
    :   No failed or refused operation of the workload is on record in the window. `at`, `source`,
        `verb`, `step` read `not recorded`, `line` says so.

    `current-failure`
    :   A failed or refused operation is on record and nothing has fixed it. `at`, `source`, `verb`,
        `step`, `line` describe it; `last_failure` repeats them.

    `superseded`
    :   The newest failure was fixed since (a later success of the same operation, or its issue
        resolved, or a later heal attempt of it worked). `at` is when, `source` what fixed it,
        `verb` and `step` read `not applicable`, `line` says nothing currently prevents a start on
        record; `last_failure` has the old failure and `note` names it.

    `guest-running`
    :   The live `vm-status` says the guest is running. `at` is the report time, `source` names
        the live check, `line` says so; `last_failure` has the newest failure on record (if any),
        which is listed under LAST ERRORS as superseded.

    `last_failure` is `{at, source, verb, step, line}` and reads `not recorded` throughout when
    there is none. Schema 1 (the first release of the verb) differed in: `schema` 1; no
    `log_window`, `live_guest`, `last_failure`, `note`, `array_member`, `status`,
    `superseded_at` and `superseded_by`; `reconstruct` a list of strings; `why_it_will_not_start.status`
    the text `failed or refused operation on record` or `none on record`.
    Exit 0; 4 for an unknown workload or VM; 2 for a bad `--since`.

`grow-disk <name> <vm> <disk> <new size>`
:   Grows one disk of one VM, whatever its legs, with the machine running or stopped, and never to a smaller
    size (a smaller size is refused, 3, before any node is asked; the same size is accepted and finishes a
    grow that stopped). The size is the new size of the whole disk, like `64G`. A size is recorded only after
    the node has reported the array at it (`mirror-grow` reads the array size back, and exits 1 with a last line
    `MIRROR-GROW-FAILED` when it is not) and, on a running machine, the guest's disk at it (`vm-disk-resize`); the same
    `grow-disk` run again resumes, and heals a record that says a size the array does not have. The filesystem inside the
    guest is grown there (`cnh-disk-grow` on a container host, `docs/CONTAINER-HOST.md` "When the state disk
    fills"). The definition keeps its old size and so do `iops_max` and `mbps_max` (no `vm-define` is run);
    a `create` after a `destroy` makes the disk at the definition's size again (the run says so in a `note:`
    line). Needs the workload created (4 when it has no record), and the machine running or stopped (a
    suspended one is refused: resume it first).

    *A disk of one local volume.* `storage-zvol-grow` on the compute host (through `HPS::Storage`, the same
    as `hps-storage <host> zvol-grow`; the node only grows), then `vm-disk-resize <vm> /dev/zvol/<dataset>`
    (`virsh blockresize` to the zvol's new size; a shut off guest sees it at its next start).

    *A mirrored disk* (two legs: two remote LUNs, or one local volume and one remote). Per leg the volume
    grows on the host that holds it (the local one on the compute host, a remote one on its storage host),
    then the chain is, in this order:

    1. `storage-zvol-grow` of each leg's volume, on its host.
    2. `iscsi-lun-size <zvol> --iqn <iqn> --size <new size>` on each remote leg's host: read-only, it checks
       that the target presents the new size (a LIO block backstore answers READ CAPACITY from the
       volume's own size, so the target needs nothing done to it; the script is the one place to change
       if a lab run shows otherwise).
    3. `leg-rescan <leg> --size <new size>` on the compute host for each remote leg: the initiator rescans
       the session and the SCSI device until it reads the new size.
    4. `mirror-grow <mirror> --leg .. --leg .. --size <new size>` on the compute host: `mdadm --grow
       --size=max`, only when BOTH legs read the new size, the array is assembled, whole (both legs
       active and in sync) and not resyncing.
    5. A running machine: `vm-disk-resize <vm> /dev/md/<mirror>` (the guest sees the new size at once).
       A stopped machine: the verb runs `mirror-assemble` first and `mirror-stop` last, so the array is
       grown there and then (`mirror-assemble` refuses a diverged mirror and never forces; `mirror-grow`
       refuses a mirror that is not whole), and the guest sees the new size at its next start.

    Before ANYTHING changes the run does the read-only looks, which `--dry-run` lists with their hosts
    like every other step: `vm-status` (the machine is in the state the record says), `mirror-grow
    --check --size` (a degraded or resyncing mirror is refused here, with the reason: bring the missing
    leg back with `mirror-rejoin`, or wait for `mirror-status` to say clean), `--probe` of `mirror-grow`,
    `leg-rescan` and `vm-disk-resize` (a node whose image is older has no such script or no such
    form: the verb refuses, naming the host, and says to run `hps-node bundle-refresh <host>`, or
    `hps-run <host> bundle-refresh` as root on the IPS; nothing was changed), `iscsi-lun-size` and
    `storage-zvol-list` (each leg's volume is there and not already bigger than the size asked), and the
    capacity (below). For a stopped machine the degraded refusal comes after `mirror-assemble` (it stops
    the array again), before any volume grows.

    *Order, failure and what is recorded.* One leg grown and the other not is a legal resting state: md
    keeps the smaller size, so the mirror is whole at every step and the guest never sees a size the
    array lacks. A step that fails ends the run at once (a stopped machine's mirror is stopped again);
    run the verb again with the same size, it finds the volumes that are grown and carries on (every step
    is idempotent: `storage-zvol-grow` of the size a volume has is a no-op, so is `mirror-grow` of an
    array at the size). The machine's record (`vms.<vm>.disks.<disk>.grown_to`) and the record of what is
    kept (`grown_to`), which is what capacity counts, are written only after `mirror-grow` said the array
    has the size (after `storage-zvol-grow` for a disk of one volume), never before: they never claim a
    size the array lacks.

    *The resync.* The array's internal write-intent bitmap is resized by the kernel with the array; no
    leg is failed, removed or added, and the new region is resynced in the background (`mirror-status`
    says `resyncing` while it runs). Both legs stay active members, so the md monitor raises no `Fail`
    or `DegradedArray` event and `hps-md-event` writes nothing for the resync (it opens a `mirror-leg`
    issue only for those): no issue and no alert is opened by a grow. A second `grow-disk` while the
    resync runs is refused by `mirror-grow` (the kernel refuses a size change while a resync runs), or
    is a no-op if the array is at the size already.

    *Capacity.* Before anything changes the verb checks, for a tenant's workload, that the tenant's
    disk allocation holds the growth with EVERY leg counted (a mirror of 2G grown to 3G needs 2 GiB more),
    and that each pool the legs sit on holds it (the stored definitions' commitments on that pool, as
    `hps-workload capacity` counts them, plus the growth, against the pool's size from
    `storage-pool-inspect`; a pool whose size cannot be read refuses). Capacity counts a grown disk at
    its grown size, on every leg, for the tenant and for the pool.

    *Not covered.* A remote leg that HPS did not make (an operator's iqn on a host that does not list
    its volume in the registry) is refused with the reason: grow that LUN where it is and run
    `mirror-grow` on the compute host by hand. A whole disk of the host and a memory disk have no size
    HPS changes (refused, with the reason).

    What the lab's nodes need: the new node scripts `mirror-grow`, `leg-rescan` and `iscsi-lun-size`, and
    the `vm-disk-resize` that takes `/dev/md/<mirror>`, on every compute and storage host that holds a
    leg (`hps-node bundle-refresh <host>`); until then the verb refuses at its looks and changes nothing.

`--vm` selects one VM (start, stop, status, console). `--allow-any-pool-name` (create,
destroy) passes through to `HPS::Storage`: pools are named after the cluster.

## A whole disk of the host, and a machine with no disk

Two shapes a machine of the cluster itself takes (the storage hosts and the compute hosts of a cluster that runs on one base, "The base" below). Both are an operator's definition: a tenant's define takes `boot: disk` machines with `name` and `size` disks only, and refuses `host_disk`, a machine with no disk and one that boots from the network.

### A disk that is a whole disk of the host

```json
{"name": "sa", "project": "lab",
 "vms": [{"name": "sch-a", "memory_mib": 24576, "vcpus": 4, "boot": "network", "nets": ["prov"],
          "compute_host": "base-001",
          "disks": [{"name": "data", "host_disk": "ata-Samsung_SSD_870_QVO_1TB_S5RRNF0RC55647E"}]}]}
```

`host_disk` is a name under `/dev/disk/by-id/` on the machine's compute host, checked on the IPS as a plain token (letters, digits and `_ . : + -`, no `/`) and excluding `size`, `legs` and every other key of a volume. The disk is handed to the guest as it is: HPS never writes to it, with no image, no seed, no label and no wipe. `create` runs `vm-define --host-disk <id>` where a volume's disk has `--disk <device>`; there is no zvol, export, mirror or image write for it.

The node refuses, with the reason (exit 3, nothing defined), when the id is not there, is not a whole disk (a partition, a device-mapper, md, zvol or loop device, or a block device with no device behind it), has a holder, is mounted (or a partition of it is), is in use as swap, is a member of an assembled md array or of an imported pool, or when another defined machine of that host has it. When the check cannot be made (the mount table, the md status or the pool list cannot be read) it refuses: a doubt is a refusal. `vm-define` makes the check at create and again at any later define of the same machine; `vm-start` makes it again before every start (a disk pulled, mounted, put into a pool or given to another guest since the define stops the start with the reason). The IPS also refuses, at define, the same id of the same host in two definitions or twice in one (`define` names who has it).

The guest sees a raw virtio disk (the `<serial>` is `<vm>-d<N>` by position, as for every disk), cache `none` and I/O `native`: what a zvol or an md mirror, the other host block devices, already have; the device is opened with `O_DIRECT`, the guest's flushes reach the disk and the host's page cache holds nothing of it. libvirt gives the QEMU user the device node while the guest runs and gives it back after (an ownership change of the node, not a write to the disk). No throughput limit is derived for a host disk (it is not a tenant's disk, `tenant_write_fraction` does not apply); an explicit `mbps_max` or `iops_max` is honoured.

Whatever else follows from it: the machine is a storage provider (a `boot: network` machine with a disk), so it starts first and stops last by default (priority 1); capacity and an allocation do not count the disk (no size, no pool); `status` shows each such disk as `host disk <name>: <id>, the host has it` (`present` in `--json`, from `vm-status`'s `HOSTDISK <vm> <target> <id> present|missing` line; a node that says nothing gives no answer, never a guess); `destroy` stops and undefines the machine and touches nothing of the disk; `grow-disk` refuses it (it has no size HPS can change); `move` and `drain` refuse to take such a machine to another host, with the reason (a drained host stops it cleanly, as it stops every node). On a `boot: disk` machine the first disk cannot be a host disk, since the image goes there.

### A machine with no disk

A machine that boots from the network (`boot: network`) may have no disk: `disks` is absent or `[]`, and `compute_host` names the host. A `boot: disk` machine needs its image disk, and the message says that only a `boot: network` machine may have none. Where the code reached for a first disk it now handles none: `create` makes no image write, seed, zvol or mirror (the seed and the image write are for `boot: disk` machines, whose first disk is a volume); `start` and `stop` assemble and stop no mirror; `grow-disk` names the disk it was asked for and finds none; `status` has no mirror line; `capacity` and an allocation count its memory and vcpus and no disk; drain's node test reads the recorded `--boot network` and calls it a node (stopped cleanly, never suspended or moved); `move` finds no leg and no export to change and moves it; `destroy` has no zvol or leg to remove. It has nothing to mirror and nothing to export.

## A disk held in memory

For work that keeps nothing: the storage hosts of a short-lived nested test cluster, and scratch space for builds and tests. The lab's disks are slow and the heaviest writers of such work need none of it afterwards, so such a machine is given a disk whose contents live in the memory of its compute host.

```json
{"name": "scratch", "memory": "8G"}
```

**What is lost, and when.** Everything on the disk is lost when the machine stops, however it stops: `hps-workload stop` (also with `--force`), a shutdown from inside the guest, a crash of the machine, `destroy`, a restart or a crash of its compute host, a `drain` that stops or moves it. The disk is always empty at a start: a machine that is restarted comes back with a blank disk, so the guest must make its filesystem or pool again every time (a nested storage host builds its pool on it at each boot). Nothing of it is ever written to a disk of the host, and the host must have no swap: `vm-start` refuses a machine with memory disks on a host that has any, with the reason. A `reboot` from inside the guest keeps the disk (it is the same QEMU process); only the end of that process loses it.

**What it takes from the host.** The disk's size is memory of the compute host, taken as the guest writes to it (a disk that is never written takes nothing). So it counts as memory, never as disk. The machine's memory for every budget is its `memory_mib` plus the sum of its memory disks (`HPS::Capacity::vm_memory_mib`, the one function): a machine with 4 GiB of memory and an 8 GiB memory disk needs 12 GiB. That figure is what the host's guest memory limit is held to (`define`, `move`, `drain`'s choice of a host, placement of a tenant's machine), what a tenant's allocation of memory is used by (`hps-workload capacity`, `hps-tenant-admin show`), what `capacity` reports as committed and remaining for each host, what the `COMMITTED` line of `hps-node resources` and the `GUESTS` line of `host-resources` add up, and what `vm-start` holds the running guests to (`machine.slice`'s `memory.max`). The disk counts for nothing in `disk_gib` of an allocation and in a pool's commitment. `mem_hard_limit_mib` counts it too (see the table).

**The rules of the definition.** `memory` excludes `size`, `legs` and `host_disk`, and a memory disk has no `image`. It is one of `disks` like any other (the serial is `<vm>-d<N>` by position, `iops_max` and `mbps_max` apply). It cannot be the first disk of a machine that boots from its disk: the image is written there and would be gone at the first stop, so `define` refuses it with that reason. A machine that boots from the network may have memory disks only, such as the storage host of a nested test cluster, which is then a storage provider (priority 1, starts first, stops last). A tenant's define accepts `{"name": ..., "memory": ...}` (a tenant's disk is otherwise `name` and `size`); HPS gives it no legs, and a tenant's `status` shows `memory disk <name>: <size>` with no host detail.

**On the node.** `vm-define --mem-disk <MiB>` takes the place of a `--disk` and records each disk in the domain (`<hps:memdisk index= mib=/>`). `vm-start` makes the disk when the machine starts:

1. A store of the same machine found at this point is a leftover of a crash and is removed first.
2. The host is checked, changing nothing when it refuses (exit 3): no swap (`/proc/swaps`), the reserve known (`host_mem_mib` of `/run/hps/host-reserve`), and the available memory (`MemAvailable`) at least the disks plus that reserve. The stores of other machines that are shut off or no longer defined are removed, and the memory budget of `machine.slice` is checked with the disks counted, for this machine and for each running one.
3. The filesystem that holds `/run/hps` must be a tmpfs (read from the mount table) with at least the disks together free (`df`); otherwise `vm-start` refuses (3) and nothing is changed. Each disk then gets one new sparse file `disk.img`, exactly its size (the size is the cap: the guest cannot write beyond it), under `/run/hps/memdisk/<vm>/d<N>/` (directories mode 0711 so QEMU, which runs as `qemu-libvirtd`, can enter; the file mode 0660 and libvirt's dynamic ownership gives it to QEMU). Nothing is mounted: a node script runs in its service's own mount namespace, so a mount it made would not be seen by libvirt. Any file already there is removed first, so the file is all zeros at every start.
4. When the machine runs, each file and its directory is unlinked. The kernel keeps the pages while QEMU has the file open and frees them when the QEMU process ends, which it does for a stop, a shutdown from inside, a crash and a kill alike. Nothing has to run for the memory to come back.
5. One line is printed for each disk: `VM <vm> memory disk <target>: <n> MiB, empty and transient (gone when the machine stops)`. `hps-tenant start` prints the same in one line.

`vm-stop`, `vm-undefine` and a failed `vm-start` (also one that never reaches running) remove the files, directories and the size marker; `vm-stop` exits 1 saying so when something could not be removed. After a guest stopped on its own the size marker (holding no memory) remains until the next `vm-start`, `vm-stop` or `vm-undefine`; `vm-start` of any machine sweeps those of machines that are shut off or gone. `vm-status` prints `MEMDISK <vm> <target> <MiB> present|absent` for each disk: present while the machine runs (or is paused) and its size marker exists, absent otherwise.

**The guest's disk.** A raw virtio disk (a `<disk type='file'>` on a file on the tmpfs) with cache `writeback`, I/O `threads` and discard `unmap`. A tmpfs page is the host's page cache, so writeback caching holds nothing twice and the guest's flush costs nothing; direct I/O (`cache=none`) would need `O_DIRECT` on tmpfs, which only newer kernels have, so none is relied on. A guest `fstrim` (or a discard mount option) gives the freed pages back to the host at once. The pages are charged to the machine's own cgroup, which is why the hard limit counts them. QEMU runs as `qemu-libvirtd` (the node bundle's `qemu.conf`, `dynamic_ownership = 1`), so the directories are 0711 and libvirt sets the owner of the file; the lab proves it.

**Operations.** `create` makes nothing for it: no volume, export, image, seed or mirror (the plan is the bridge and the `vm-define` only). `destroy` removes nothing beyond what stop does. `start` and `stop` are as before. `move` of a stopped machine works: the disk is only a line of the definition and there is nothing to carry. `grow-disk` refuses it, with the reason. `suspend` refuses a machine that has one (the saved state would not hold the disk, and the guest would come back with an empty disk under a filesystem that expects its data); `vm-save` refuses it on the node as well. `drain` never suspends such a machine: it is stopped cleanly, and a machine of class 1 to 3 that is not a node is moved as on a host with no pool, even on a host with one; the plan (and `--dry-run`) prints on its line `its memory disks (<n> MiB) are lost: nothing on them is saved, and they are empty when the machine starts again`. A network-boot machine with a memory disk is a node, so drain stops it only with `--include-nodes`, and the line is there too.

## A disk that outlives its machine

A disk of a definition may say `"keep": true`. A machine can then be destroyed and made again from a new image while that disk keeps its contents. The first use is the site package repository, whose data disk must survive the rebuild of its machine. The key is allowed in an operator's definition and in a tenant's (`name`, `size`, `keep`), and is refused with the reason on the first disk of a `boot: disk` VM, on a `memory` disk and on a `host_disk`.

**What is kept.** `destroy` removes the machine and every disk that is not kept. A kept disk's volumes, exports and mirror legs stay where they are: nothing is stopped or removed for it but the machine's own use of it (`mirror-stop` still runs, so the mirror is not left assembled on a host with no machine). A record of what is kept stays with the stored definition, in the registry key `workloadkept_<name>` (not `workload_<name>`: nothing that scans workload records reads it as a machine). It has, for each disk, the VM and disk name, the size it was made at, the size it has after a `grow-disk`, its legs (host and pool and zvol for a local leg; host, iqn and zvol for a managed remote leg), the mirror name, when it was kept and by whom, and the owner label of the workload. `create` writes the entry once the disk's volumes exist (so a create that stopped part way and was then destroyed has it too); `destroy` writes it for a machine made before this change. `destroy` prints one line for each kept disk, `kept disk <vm>/<disk> (<size>): stays; ... drop-disk ... removes it`, and `--json` has them under `kept`.

**What `create` does with it.** A kept disk with no retained volumes (the first create) is made empty, like any disk. A kept disk with retained volumes is attached: no `storage-zvol-create`, no image, no seed, no wipe, and nothing is written to the volume (a mirrored disk is assembled with `mirror-assemble`, which writes nothing to the legs). `create --dry-run` prints `disk <vm>/<disk>: attach retained (...)` or `disk <vm>/<disk>: create (kept: ...)` for each. Before anything is recorded or made, `create` checks the retained disk against the definition and the node, and refuses (3), changing nothing, with the differences named, when:

- the size in the definition is smaller or larger than recorded (a `grow-disk` that was applied is recorded, and counts as the size; the definition may still say the size the disk was made at; a `grow-disk` that stopped between the legs of a mirror leaves `growing_to` in the entry, and the volumes may then be at either size);
- the legs or the hosts differ from what was kept;
- a leg is missing: the zvol is not in its pool, or an export of a mirrored disk is gone, exports another volume or is on another portal;
- the volume on the node is not the size that was recorded;
- the workload was kept under a different owner label (tenant), or the record was made for a different workload name;
- the definition no longer says `keep` for a disk that has retained volumes (put the definition back, or remove the volumes).

A kept disk's managed legs whose export is as it was but goes to another compute host's initiator (a release that `define` placed on another host, or an operator who changed `compute_host`) are not a refusal: the machine does not exist, so `move` cannot be used, and `create` points the exports at the new host's initiator itself, with the node calls `move` uses (`iscsi-unexport`, then `iscsi-export` for the new initiator alone, through `HPS::Storage`, before `mirror-assemble`; the zvol is never touched). `create --dry-run` prints one line for each export (`export of <iqn> on <host> moved from the initiator <old> to <new>`). The registry cannot say whether the old compute host still holds a session on the target; the machine's own `destroy` ran `mirror-stop`, so none is expected. If the unexport worked and the export did not (a storage host dropped out between them), the create is left `creating` with the unexport recorded as done, and the next `create` (a plain one or `--resume`, which are the same) makes the export alone, to the new initiator, from what was kept; an export that is missing without that record is a missing leg. An export that is not a managed leg's (an operator's own target) is never re-pointed: `create` refuses it. A kept disk with a local leg is tied to the host that holds the pool: `define --replace` and `create` refuse a definition that puts it on another compute host, saying so.

The node is asked only `storage-zvol-list <pool>`, which reads. The refusal names the verb that removes the volumes.

**What is counted.** The stored definition counts a kept disk against the tenant's disk allocation, in `capacity` and in the pool's commitment as long as the definition exists, which is as long as a kept disk exists (below). A grown kept disk counts at the size the definition says, as every disk does. `status` of a machine that exists marks the disk (`kept disk <name>: <size>, stays when the machine is destroyed`, and `kept_disks` in `--json`). `hps-workload list --kept` shows the retained disks of every workload (the machine that does not exist too), with `MACHINE` `exists` or `absent`, the legs and the owner; `hps-tenant <tenant> list --kept` shows a tenant's own, with no host or pool.

**How it is removed.** Only on purpose.

- `destroy --forget` and `forget` are refused (3) while a kept disk exists, naming `drop-disk`: forgetting the definition would leave volumes that nothing counts or names.
- `hps-workload drop-disk <name> <vm> <disk> [--dry-run]` works only when the machine does not exist (destroy it first; a workload with a record refuses, saying so). It removes the disk's export (`iscsi-unexport`) and zvol (`storage-zvol-destroy`) on each leg, through `HPS::Storage` as `destroy` does for any disk, so the zvol refusal of an exported volume holds. Each leg leaves the record as its calls work, so a run that stopped at a storage host that was down is finished by running it again; the last leg takes the disk's entry, and the workload's key goes with the last disk. A leg whose host is not in the registry, or an operator's own remote target that HPS did not make, is left alone and named. `hps-tenant <tenant> drop-disk <workload> <machine> <disk>` is the same for a workload the tenant owns, under the ownership check of every tenant verb.
- `define --replace` of a definition with a retained kept disk refuses (3) to rename the disk or its VM, to take `keep` off it, or to make it smaller than it was made; a larger size and any other change are accepted. `set-tenant` refuses to change the owner label while a kept disk exists.

**The other verbs.** `move` of a stopped machine treats a kept disk as any disk (its exports are changed to the new compute host's initiator, which is what `create` checks when the disk is attached later), and `move` of a machine that does not exist is refused as before; no test moves a machine that has a kept disk. `drain` moves and stops a machine with a kept disk as any other. `suspend`, `resume`, `start` and `stop` do not touch the record. `grow-disk` of a kept disk grows the volume and records the new size (`grown_to`) once the node has done it. The spec hash is that of `vm-define`, whose arguments do not mention `keep`. Autostart does not start a machine that does not exist, whatever it keeps.

A definition without `keep` behaves exactly as before: `create` asks the node nothing about a volume, no record is written, `destroy` removes every disk and prints nothing of kept disks.

## Volumes of the cluster

```
hps-workload volumes [--tenant <t>] [--no-probe] [--json]
hps-tenant <tenant> volumes [--no-probe] [--json]
```

`volumes` lists the volumes the cluster holds, one row for each. A row has the owner, the size, the number of copies, the host of each copy and the
state of each copy. The owner is the workload, machine and disk that a record names (`web/web-vm/root`), `kept, no machine` for a kept disk whose
machine has been destroyed, or `unowned` for a volume under `<pool>/enc/vm/` that no record names. An unowned volume is shown and never touched by any
verb. A memory-state volume (`-memstate`) is shown as scratch. The state of a copy is `present`, `missing` (the host answered and has no such volume),
`unreachable` (the host did not answer) or `not-probed` (`--no-probe`, which asks no node). The health of the row is `ok`, `degraded`, `missing` or
`unknown` from those states. `--json` has the same facts. `--tenant` limits the list to one tenant's volumes. The tenant's own verb lists the tenant's
own volumes only, with no host and no dataset name, and never an unowned volume.

## Snapshots of a stopped machine's disk

```
hps-workload snapshot <name> <vm> <disk> <snapshot> [--dry-run] [--json]
hps-workload snapshots <name> [<vm> <disk>] [--no-probe] [--json]
hps-workload snapshot-delete <name> <vm> <disk> <snapshot> [--dry-run] [--json]
hps-workload put-back <name> <vm> <disk> <snapshot> [--destroy-later] [--dry-run] [--json]
```

A snapshot is a ZFS snapshot of the volume of each copy of one disk, with the same name on every host. It is taken only while the machine is stopped:
no guest quiesce exists, and a snapshot of a disk that the guest is writing is not a consistent copy. A machine that runs, is suspended or is not
defined as shut off is refused with that reason before anything is taken. The record must say `stopped` and the compute host is asked (read-only) that
the guest is shut off and that the disk's mirror is not assembled. Snapshots of a running machine, clones and new machines from a snapshot,
replication and scheduled snapshots are not built.

**Take.** Both copies of a mirrored disk are one operation. The entry is written first, marked `partial`. Each copy is then snapshotted in order. If a
later copy fails, the copies already taken are destroyed again: the snapshot is rolled back, nothing is left of it, and the answer says so. If one of
those cannot be destroyed, the entry stays `partial` and the answer says that the snapshot is marked partial and unusable: put-back refuses it, and
`snapshot-delete` removes what exists of it. Only when every copy has it is the entry `complete`. A name is 1 to 32 characters of a-z, 0-9 and
hyphen, a letter first, and is unique for the disk.

**List.** `snapshots` reads each copy from its host (`storage-zvol-snapshot list`) and shows, for each snapshot, the state, when it was taken and the
space it holds, with the host of each copy and what that copy holds. A snapshot that is on a host and not in the record (taken by hand) is named under
the list and never touched. A host that does not answer keeps the recorded figure and is noted. `--no-probe` reads the record only.

**Space.** A snapshot counts against the tenant's disk allocation as the space it holds: the ZFS `used` of the snapshot on each copy, added over the
copies and rounded up to a whole MiB, as last read from the nodes (`snapshot`, `snapshots` read it and the record keeps it, as `held_mib`). This is the rule: a snapshot of an unchanged disk holds nothing, and holds more as the disk changes. The allocation counts the figure as disk in use. The request for a new machine or a grow is not changed by snapshots. A snapshot is refused (3) for a tenant
whose disk allocation has no room left for one more MiB. The pool commitment of a host is the disks' and is unchanged.

**Delete.** `snapshot-delete` destroys the snapshot on every copy (a copy that has none is nothing to do) and then removes the entry. A copy that
cannot be reached leaves the entry marked `partial`; run it again. A kept disk with no machine can have its snapshots deleted.

**Put back.** `put-back` rolls every copy of the disk back to the snapshot (`storage-zvol-rollback`). Everything written to the disk since is lost. It
is refused (3), with nothing changed, when:

- the machine is not stopped, in the record or on its host;
- the snapshot is `partial`;
- the disk is bigger than it was when the snapshot was taken (`grow-disk` since): the roll back would shrink it, and a volume is never shrunk;
- a copy cannot be read, or does not have the snapshot (it cannot be restored from the other copy alone);
- later snapshots exist on any copy, recorded or not. They are named, and `--destroy-later` says that they may be destroyed. ZFS refuses to roll back
  past a later snapshot, and destroys them when it is told to (`rollback -r`); HPS never uses `-R`, so clones are never destroyed.

`--dry-run` makes the same read-only checks and changes nothing. Before the first copy is rolled back the machine's record is marked
`putback_pending`. A copy that fails leaves the mark, says which copies are rolled back, and the machine does not start, move, migrate or change until
the same `put-back` has been run again (`status` names it). When every copy is rolled back the mark is cleared and the destroyed later snapshots leave
the record.

`--dry-run` is on every verb that changes anything. `status` names each snapshot of a machine's disks, its state and what it holds, from the record.
Exit 0 done or planned, 3 refused (nothing changed), 4 not found, 2 usage, 1 failed.

### Snapshots and the other verbs

No verb destroys a snapshot silently.

`grow-disk`
: Allowed. The snapshots stay, and the notes say that a put-back to a snapshot taken at the smaller size is refused once the disk is bigger. A snapshot
  taken after the grow is at the new size.

`rename`
: The record follows the new name (`workloadsnap_<new>`, with the workload and machine names); the datasets keep the names they were made with.
  A new name that already has snapshots is not available. Nothing on a node is touched.

`move`, `migrate`
: The snapshots are not touched: the volumes stay where they are.

`destroy`, `drop-disk`
: A disk that goes with the verb takes its snapshots with it, because a volume with snapshots cannot be destroyed and they cannot be got back. The verb
  is refused (3), naming each snapshot, unless `--with-snapshots` is given: `destroy <name> --with-snapshots`, `drop-disk <name> <vm> <disk>
  --with-snapshots`. With it the snapshots are destroyed first and their records removed. The tenant has no such flag: it deletes its snapshots with
  `snapshot-delete`, then destroys. `destroy` of a machine whose snapshots are of a kept disk leaves them with the disk and says so; `drop-disk` of that
  disk is the verb that needs the flag.

`destroy --forget`, `forget`
: Refused while snapshots exist, naming them.

**Registry.** The snapshots of a workload are in `workloadsnap_<name>` (`docs/REGISTRY-KEYS.md`).

**Not verified here.** No lab was used. The work relies on the OpenZFS manual pages: `zfs rollback` refuses to roll back past newer snapshots unless
`-r` is given, `-r` destroys newer snapshots and bookmarks and not clones, and snapshots are atomic. Not stated there and not observed: whether
`zfs rollback` works on a zvol that is exported over iSCSI with no session logged in (the machine is stopped, so the initiator's sessions are logged
out, and `storage-zvol-rollback` refuses when lsblk shows a holder or a mount); that `volsize` is restored by a rollback (HPS refuses a put-back after
a grow to avoid depending on it); the `used` of a snapshot as the figure of the space it holds; and `zfs snapshot` of an exported zvol. The lab step:
on a storage host with a test zvol exported and no initiator, run `storage-zvol-snapshot take`, write to the zvol, `storage-zvol-snapshot list` (`used`
rises), grow it with `storage-zvol-grow`, `storage-zvol-rollback` to the snapshot with `--destroy-later` given or not, and read `zfs get volsize`.

## The base

The base is the host that runs the machines of the cluster itself: a cluster whose storage hosts and compute hosts are machines of one physical host (the lab rebuild). Its registry `TYPE` is the role word `BASE`, which is the host's only word (`hps-onboard assign <mac> --type BASE --profile STARTER --os x86_64:nixos:26.05` works for the stock starter; `BASE,TCH` and every other list with `BASE` is refused).

- **It runs machines.** The node bundle gives it what a compute host (`TCH`) gets: the same packages (`lib/starter/<os>.roles`, a `BASE` line equal to the `TCH` one), libvirt and QEMU with AppArmor, the md and iSCSI tools, the bridges, the guests' stop order at power-off (`hps-shutdown-storage`) and the monitor's `vms` check. Nothing of the storage role: no target, no ZFS services, no pool checks.
- **It holds no pool and is never asked for one.** `hps-storage <base> create` is refused; no `storage_pool` is recorded. A guest on it has host disks or none.
- **Nothing chooses it.** `HPS::Placement::is_compute_host` is false for it; `host_state` says it is a base host, so placement, `move --to` and drain's choice of a new host leave it out; `hps-tenant-admin set` refuses it as `--host` or `--disk-host`.
- **Only the cluster's own machines.** `define` (and `create`, for a definition stored before the host had the role) refuses a machine whose compute host is a base unless it boots from the network (`"boot": "network"`: a node or infrastructure of the cluster; a machine that boots from a disk image has no MAC that can be a registered host before it exists, so it is refused). A tenant's machine never reaches it.
- **Capacity lists it apart.** `hps-workload capacity` has a "Base hosts" section and a `base` list in `--json`, with what its machines commit and what it gives guests; its machines are not in the total of the compute hosts.
- **Host reserve.** `host-reserve-apply` treats `BASE` as a compute role: the same `machine.slice` limits, with the host keeping 2 CPUs and 8192 MiB by default (the lab plan: 2 threads, 8 GiB; the rest to its machines). No ZFS cache cap and no `vm.min_free_kbytes` change apply, since it holds no pool. The cluster keys `host_reserve_cpus` and `host_reserve_mem_mib`, when set, apply to a base as to every host: they are cluster-wide, so a cluster that sets them for its compute hosts sets them for its base too.

### The machines start with the base

When a base has booted and paired, the pairing hook queues `workload-autostart <mac>` for it as for any host. A base has no `SCH` role, so no `storage-up` and no `net-up` is queued: the job names no job to wait for, and starts its machines with no storage host up (their disks are host disks or none). The order on a base is the definition's order key, `priority` (a storage host, a `boot: network` machine with a disk, is 1 by default and a compute host 3), storage before compute at one priority, then the workload name and the start order inside it; on any other host the order is as before (nodes and storage providers, network providers, then class 1 to 4). Each next machine is tried after the previous `vm-start` has returned, that is when libvirt says it runs, not when the guest has finished booting. A machine that fails to start does not stop the next from being tried: it opens one `guest-not-running` issue and the run ends with outcome `failed` (exit 1). A machine the operator stopped (`hps-workload stop`) is recorded `stopped` and is not started. `workload_autostart=off` and a drained host stop an autostart on a base as on any host.

A clean stop of the machines before the base powers off is what any compute host has: `hps-shutdown-storage` (the node bundle's unit) stops its guests in the priority order recorded at `vm-start`, consumers before providers, before the host goes down, and leaves the records `running`, so the next boot starts them again. It has not been proved on a real base.

## Suspend and resume

`hps-workload suspend <name> [--vm <vm>]` writes a running guest's memory and device state to a file on its compute host (`virsh save --running`) and stops it; `hps-workload resume <name> [--vm <vm>]` loads it back (`virsh restore`), and the guest carries on where it left off: a CPU job that was mid-computation continues, with open TCP connections timing out as they would in any pause. The use is a planned reboot of the compute host (an image update, maintenance) under a job that must not start over.

- **Where the state is.** The compute host's pool, dataset `<pool>/enc/state`, file `/<pool>/enc/state/<vm>.save`. `vm-save` creates the dataset on first use under `<pool>/enc`, so it inherits the pool's encryption (the saved memory is encrypted at rest) and is only readable while the pool's key is loaded. A pool is made with `mountpoint=none`, so `vm-save` gives the dataset `mountpoint=/<pool>/enc/state` and `recordsize=1M` (one large sequential file; compression, atime and sync are inherited from the pool) and mounts it; an existing dataset that is not mounted gets the mountpoint set. `vm-save` refuses (3), before touching the guest, when the pool is not imported, `<pool>/enc` does not exist or its key is not loaded (the message names the dataset and says to bring the pool up with `hps-storage <host> up`). The pool is the host's `storage_pool` identity, the same one the local disks use. A host with no pool of its own refuses `suspend` (3) with a message saying what to set. The state survives a reboot of the host (it is on the pool); it does not survive the loss of the pool.
- **Size and time.** The file is about the guest's memory. The dataset needs at least that much free (more than the memory is wise: the device state and the guest's growth add to it); `vm-save` reads the free space of the mounted dataset and refuses (3) with both figures when it is short, and the guest keeps running. `vm-restore` with no state file says whether the dataset is missing, not mounted (pool not imported or key not loaded after a reboot) or mounted and empty of that file. A 40 GB guest takes about 10 minutes to save and about 10 minutes to restore on the lab pool; the guest is stopped for all of it. `vm-save` refuses (3) when the state dataset has less free space than the guest's memory, naming both figures. Run `suspend --dry-run` and check `zfs list <pool>/enc/state` first for a large guest.
- **Mirrors stay assembled.** `suspend` stops nothing but the guest: a mirror stays assembled while the host is up, and its legs are not touched. The disks must not change while the guest is saved, or the restored memory disagrees with them. After a host reboot the md device is gone; `resume` assembles it again before restoring.
- **A reboot of the host.** `suspend`, reboot, then `resume`. The definition the host lost is defined again from the record (the recorded MACs), exactly as `start` does after a reboot.
- **While suspended.** `status` shows the VM as `suspended` with the state file, when it was saved and its size (`state_file`, `saved_at`, `size_bytes` in `status --json`; the node state is `shut off`). `start` and `stop` refuse and point to `resume`.
- **`destroy` of a suspended workload** removes the state file too (`vm-save <vm> --state <file> --discard`), after the VM is stopped and undefined and before the zvols go.

## Editing the definition of a machine that exists

The stand taken: a machine changes over its life, and its stored definition follows it. The definition is the current description of the
machine, not the record of how it was born. Nothing in HPS assumes that an existing machine equals what `create` would make from its
definition today: an edit never writes the image of an existing machine again. The design is that `status` describes the machine truthfully
from the definition, the record and the guest as libvirt has it, and reports a difference as a difference, never as an error; today it does
so for the seed, the cards and the vm-define arguments, and a pending `NEXT START` field is shown by name only in the edit's own output (a later slice).

```
hps-workload define <name> --replace [--dry-run] [--json]   < <name>.json
hps-tenant <tenant> define <workload> --replace [--dry-run] [--json]   < definition.json
```

`define --replace` of a workload that has a record (an operator's and a tenant's) computes the difference between the stored definition and
the new one and puts every changed field in exactly one class:

| Class | Meaning | Fields as built |
|---|---|---|
| `LIVE` | applied now, on the running guest with KVM's own tools and in its persistent definition, and in the record; applied directly when the machine is stopped | `nets` of each VM, a disk added to a running machine (below), and `memory_mib` and `vcpus` of a running machine within its maximums (`Live memory and CPUs`) |
| `NEXT START` | stored now; `start` defines a shut-off guest again (`vm-define --replace`, the recorded MACs kept) when what it was defined with differs from the definition; a running guest keeps its settings until it is stopped and started | `memory_mib` and `vcpus` beyond the maximums or of a stopped machine, `memory_max_mib`, `vcpus_max`, `cpu_weight`, `cpu_max_pct`, `mem_hard_limit_mib`, `io_weight`, `hardware`, `boot_nic`, a disk's `iops_max` and `mbps_max`, a disk added to a stopped machine |
| `STORED` | stored now; read from the definition where it is used (start order, autostart, placement, the DNS and egress declarations), or used only at the next create | `project`, `class` (the record follows), `flavour`, `egress`, `dns`, `apart_from`, `needs`, `access`, and a VM's `priority`, `provides_network`, `boot_server`, `seed` |
| `REFUSED` | a change that destroys or risks data, or that cannot be applied to a machine that exists; the field, the reason and what to do instead are named | removing, shrinking or growing a disk, a disk added before one the machine has, a disk with `host_disk` or `memory` added, a disk's `legs`, `keep`, `host_disk` or `memory`, `image`, `boot`, `compute_host` (the `move` verb), a VM added or removed, `tenant` (`set-tenant`), a card's model or VLAN port settings, a fabric network, another tenant's segment |

All or nothing: one refused field refuses the edit (3) and nothing changes; the message lists every changed field with its class. No step of an
edit touches a disk the machine has: no zvol, export, mirror, image or wipe call is made for it. The one disk step an edit may make is the volumes of a
disk it ADDS (below). Live changes of memory, vcpus and the limits (libvirt's `setvcpus`, `setmem`, `schedinfo`, `blkdeviotune`) are a later slice: today
they are `NEXT START`. The tenant's allocation and the capacity of the hosts are checked for the DIFFERENCE between the new definition and the stored
one, in every figure (disks, memory, vCPUs, workloads) and in the operator's room check of the compute host: the use holds the machine once and the request is
what the new definition adds to it (a disk costs its size times its copies, kept or not; an edit that gives back asks less than nothing and always fits).
A message names that request: adding 100G on two copies to a machine of 150G on two copies is `in use 300 GiB, requested 200 GiB`. The
stored definition of a tenant's edit keeps the machine's compute host and its disks' legs (a tenant sets neither). `--dry-run` prints the
class of every changed field and each step with its host, and says in one line that no disk is touched; it calls no node.

**A disk added to a machine that exists (`LIVE` or `NEXT START`).** A disk the new definition has and the stored one lacks is added, as one of
the edit's changes, with its own `size`, `keep` and `iops_max`/`mbps_max`. On the operator's path its `legs` are the definition's; on the tenant's the legs come from the allocation as
at define (`HPS::Workload::Tenant::legs_for`: the disk hosts of the allocation, on iqns of the new disk's own), while the legs of the disks the machine has are kept.

- It is appended. The disks the machine has keep their place in the guest: their position in `disks`, their name, their serial (`<vm>-d<N>`, N the 1-based place in the
  list) and their device (`vda`, `vdb`, ...). A disk listed before a disk the machine has, a disk with `memory` or `host_disk`, a ninth disk (`vm-define` takes eight) and a machine that is
  suspended or migrating are refused, each with its reason. Nothing is renumbered. Disk names count from 0 in what the lab reads and serials from 1; the code is as it was.
- Its volumes are made as `create` makes them, by the same steps (`HPS::Workload::_volume_steps`, `_mirror_steps`, `_kept_attach_plan`): the local zvol, the managed remote legs (zvol and export for the compute host's initiator only), the mirror.
  No image is written, no seed, no wipe, nothing to a disk the machine has.
- A machine that is running gets the disk now (`LIVE`): the node script `vm-disk-add <vm> <device> --position <N>` (`virsh attach-device --live --config`), asked first
  with `--probe` whether the script is there and the guest has a free PCIe slot, and followed by a READ-BACK: the node lists the guest's disks and the new one must be there under its
  serial; the answer of `attach-device` is not the evidence (`VM-DISK-FAILED`, exit 1, otherwise; so is an exit 0 without the line `VM-DISK <vm> <target> added`). A machine that is not
  running takes it at its next start (`NEXT START`): the volumes are made now, the record holds the disk, and the shut-off guest is undefined so that `start` defines it again from the record with the disk, its MACs kept.
- A guest with no free slot is refused before anything is made: `stop`, `define --replace`, `start` (the stopped machine takes the disk directly, and the disk is there when it starts). A node without the script is refused with
  `hps-node bundle-refresh <host>` named, before anything is made. Neither marks the record.
- A kept disk (`keep`) of that name that exists for the workload already (`workloadkept_<name>`) is ATTACHED by the rule `create` uses (`_kept_attach_check`: the size, the legs and the exports must be as kept; `mirror-assemble`, nothing made, nothing written to it) and the
  dry run says so. A new kept disk is recorded as `create` records it.
- The dry run lists the disk as `LIVE` or `NEXT START`, says that no existing disk is touched, and prints the steps (the storage calls, the node script calls); it sends nothing.

The order for disks: the nodes are asked (read-only); the networks are changed when the edit changes them; the record is marked `disks_pending` and holds the new disks' entries and the
`vm-define` arguments with them; the stored definition is written, so the volumes are counted from the moment they exist; the volumes are made; the disk goes to the guest; the mark is removed with the last write.
`disks_pending {at, by, vms: {<vm>: [{disk, position, serial, device, mirror, attach, legs: [{host, dataset, iqn}]}]}}` means: an edit that adds those disks stopped part way, their volumes may be part made, and the machine
is not described by its record until the edit is finished or backed out. `start` and the other verbs but `status`, `console`, `stop` and `destroy` refuse the workload. The same `define --replace` run again finishes it (every step is idempotent: a zvol of that
size, an export that is there, a mirror that exists, a disk the guest lists already; a running guest that cannot take the disk is stopped and the same edit run again). `define --replace` with the definition WITHOUT the disk backs it out: the mirror is stopped
and the volumes the edit made are removed; volumes it attached (a kept disk) are left as they were; a disk that a running guest already has is not backed out (stop the machine first). The record of what is kept loses the disk's entry only
when the edit made the volumes. A half-made volume is therefore never unnamed (the mark names it) and never uncounted (the stored definition is written before the volumes are made).

Not built: a disk removed by an edit, a disk grown or shrunk by an edit (`grow-disk` grows), legs or `keep` changed on a disk the machine has, a disk in memory or a whole host disk added, and moving a volume between machines.

**The networks of a machine (`LIVE`).** A card is its place in `nets`: card *i* keeps its MAC whatever network it is moved to. So:

- a card whose network changes is the cable swap: on a running guest `vm-nic-set <vm> move <mac> <bridge>` sets the link down, updates the
  card's own `<interface>` to the new bridge (`virsh update-device --live` with the live element, its `<target>`, `<alias>` and `<address>` kept
  because libvirt compares them with the live card, only `<source bridge>` changed; then `--config` without `<target>` and `<alias>`; the card is never
  removed) and sets the link up, so the guest's DHCP client asks again. The evidence is the kernel: the card's tap must be a port of the new bridge
  (`/sys/class/net/<tap>/master`). When it is not after `update-device`, the script moves the tap with `ip link set <tap> master <bridge>` (what
  `net-guest-replug` does) and says on its stderr which method ran (`VM-NIC-METHOD <vm> <mac> update-device|ip-link`). A card that is still not on the
  bridge is `VM-NIC-FAILED <vm> <mac> the card is not on <bridge>: tap <tap> is on <bridge|no bridge>, libvirt shows <bridge|no bridge>`, followed by libvirt's
  own error and `ip`'s when there were any; a stopped machine's guest is undefined and defined again from the record at its next start;
- cards past the old length are new: a new MAC in libvirt's range (`52:54:00:...`), hot-added with `attach-device --live --config`; a running guest
  with no free PCIe slot (`vm-define` leaves none spare: libvirt gives a q35 guest only the root ports its devices need; unverified on a real
  node) answers exit 5 from the script, nothing is changed, and the edit is refused with "stop the machine and run it again": a stopped
  machine is changed directly. `vm-define` could reserve spare root ports for machines defined from now on; it does not yet;
- cards past the new length are removed (`detach-device --live --config`, then a check that the guest no longer lists the card; a guest that
  does not release it is a failure, with the mark below), and their MAC, reservation and names go with them;
- a running guest keeps the MTU it was started with: a new bridge with another MTU is exit 5 as above; a stopped machine's card gets the MTU of its
  bridge when the guest is defined at the next start, as at create;
- the reservation of a card stays only while its network is the same; one that moved or was removed is released (as `destroy --forget` releases it for that
  card alone), and the DNS names, including the wildcard names of NIC 0, are published again from what remains. A moved card is reserved
  again when it holds a lease on its new network, as for any card;
- the new bridge or VXLAN network is ensured on the compute host (`net-bridge-ensure`, `net-vxlan-ensure`) before anything changes; one that other guests
  use is never removed; the tenant's own rules hold as `define` holds them: each network is in the allocation's `nets` (this is the whole of the
  rule for `prov` and every network the operator has not listed), and a segment of another tenant is refused even when the allocation lists it.
  The seed's `network_config` and anything inside the guest are not changed: the system disk is never touched.

The order of an edit that changes cards: the nodes are asked (`vm-status`, read-only: a running machine must be running there and a
stopped one shut off or not defined); the new bridges are ensured; the record is marked `nets_pending {vm, from, to, macs}`; the guests are
changed; the stored definition, the reservations and names and the record (with the mark removed) are written. A move of a card of a running guest is done only when the node reads the card back from the guest and says it is on the bridge asked for (`VM-NIC <vm> <mac> moved <bridge>`); a guest that did not take it is a failure (`VM-NIC-FAILED`, exit 1) and so is an exit 0 without that line. A failure leaves the mark: `start` and the other
verbs refuse until `define --replace` is run again with the same networks (a running guest is read as it is, so a card already moved is not moved
twice) or with the ones it had; `stop` and `destroy` still work. Renaming a segment is: create the new one, `define --replace` each machine
onto it, remove the old.

`vm-nic-set` finds a card by the MAC in `virsh domiflist` (the tap, the bridge libvirt names) and in the full `virsh dumpxml` of the guest, not by `virsh dumpxml --xpath`: that form prints the node through libxml, which writes its attributes in double quotes, where libvirt's own XML has single quotes. Every reader of the script takes either. `--probe` prints, for each card, `VM-NIC-CARD <vm> <mac> domiflist=<row> master=<bridge of the tap> xml-bridge=<bridge>` and `VM-NIC-XPATH <vm> <mac> <n> line(s), quotes <single|double|none>` before its last line, so one run shows what the node sees; a failed move ends with `VM-NIC-FAILED ... tap <tap> is on <bridge>, libvirt shows <bridge>; domiflist: <row>` and libvirt's and ip's own errors. The answer of a live edit shows the node's own lines (`node <host>: VM-NIC <vm> <mac> moved <bridge>`, `VM-NIC-METHOD <vm> <mac> update-device|ip-link`, `VM-DISK <vm> <dev> added <serial>`, and the probe's card lines above); the tenant's answer shows the same lines as `node: <line>` with no host (and as `node_lines` in `--json`), the probe's card lines too, in the answer of its dry run. The dry run of a live card edit asks the node the one read-only question the run asks first (`vm-nic-set --probe`: it changes nothing) and prints what it found, so the card lines are reachable without moving anything; it refuses, as the run would, when the node lacks the script or the guest has no free slot for a card to add. The dry run of an edit with no card change, and of an add-disk, calls no node.

Before anything changes, an edit of a running machine asks its node (read-only, `vm-nic-set --probe <vm>`) whether the script is there and how many
PCIe root ports of the guest have no device behind them (`free-slots`, a count from the guest's definition; `unknown` for a machine that is not q35).
A node without the script (an older image: the case until each node has had `hps-node bundle-refresh <host>`) is refused with the host named, that
command, and the way that needs no script (stop the machine, run the edit again, start it); too few free slots for the cards to add is refused the
same way. Neither sets `nets_pending` or changes anything. Where the count is `unknown` the add itself may still answer exit 5; the operations
are ordered adds first, then moves, then removes, so that a guest that cannot take the card fails before any other card of the edit was changed
(with two machines or two added cards the later one can still fail after the earlier was done: that failure leaves the mark and a re-run finishes it).
Absence of the script is read from the dispatcher's refusal wording by the helper migrate uses (`HPS::Workload::Migrate::_absent`): one place to correct
once the lab shows the real wording.

**A NEXT START field and migrate or drain.** A migration restores the guest as it runs: the machine settings the guest was last defined with (the
`define` argument list of the record, which an edit of the networks updates and an edit of memory, vcpus and the limits does not) are what the
destination guest is defined with, never the edited values of the definition. The edited values apply at the next stop and start, on whichever host.
The networks were applied live and the record follows, so a migrated guest has the edited cards with the MACs it had. `drain` plans its
migrations through the same code. `status` says what the guest has not taken yet, one line per field: `waits for next start: <field> <running> -> <defined>` (for example `memory 768 -> 1024`, `vcpus 1 -> 2`, `card 0 segment mgmt -> db`, `disk data size 5G -> 10G`), in the text and in `--json` (`drift`: field, running, defined, source; `waits_for_next_start` keeps the field names; the tenant's `waits_for_next_start` carries the objects, with no host). The running memory and vcpus are the node's own (`virsh dominfo`, in `vm-status`) and the cards are the node's `NIC` lines, so a machine whose guest was changed some other way shows it; the settings the node does not report (the cpu and io limits, the disk bus, smbios, a volume's size) are the record's, and the line says `(from the record: the node does not report it)`. When the node lists no card for a running machine whose definition has some, `not compared: cards and their segments (the node listed no card)` says so.

**Live memory and CPUs (IPS-50).** A definition may carry `memory_max_mib` and `vcpus_max` beside `memory_mib` and `vcpus` (the schema table). The start figures are what the machine has when it is defined; the maximums are what it can be given while it runs. What is counted, by the owner's ruling of 4 December 2026 ("it must not count max, it makes no sense then to baloon and gives no benefit; so count start size, over commit"):

- The tenant's allocation (memory and processors) and a host's room count the figure the machine has now: `memory_mib` and `vcpus`, which are the start figures and then whatever a live change made them. Never a maximum.
- One meaning, one function. While a `NEXT START` edit of `memory_mib` or `vcpus` is stored and the machine still runs the old figure, every sum counts the figure the machine has now (the `--memory` and `--vcpus` of its recorded `vm-define`; a machine with no record counts its definition): `HPS::Capacity::definitions` (through `as_running`) is the one place that makes the figures, and `hps-workload capacity`, `hps-tenant-admin show`, the tenant's allocation check, placement, the room of a host, `move`, `migrate` and `drain` all read it. The node's `hps-node resources` `COMMITTED` line reads the same recorded figures. The edit itself is checked against the allocation for the figure it stores, at the time it is stored (the stored figure less the figure now is what is asked), so a figure the tenant could never start is refused then; once stored, the machine counts at what it has until it is next started (a stopped machine until its start, a running one until it is stopped and started).
- So the sum of the maximums on a host may exceed the guest memory it gives. One ceiling bounds that overcommit: the cluster key `host_memory_max_ratio`, how many times a host's guest memory the sum of its machines' memory maximums (a machine with none counts its `memory_mib`; a memory disk counts in full) may be. Default `2.0`, a default the owner may change; `0` means no ceiling. It is checked at `define` (the operator's, with the host named, and the tenant's, where placement skips a host it would put over) and at `move` and `drain` for the destination, and the refusal states the figures: `compute host ca: memory maximums 16384 MiB committed and 8192 MiB requested exceed the 20000 MiB ceiling (cluster key host_memory_max_ratio)`. A tenant is told only that no host can take the machine; the figures are in the operator's log.
- Processors need no ceiling of their own: today nothing refuses a host for its CPU count; `hps-workload capacity` shows the committed CPUs against the guest CPUs as a ratio and the tenant's allocation limits `vcpus` by the figure the machines have now. A `vcpus_max` is therefore not counted anywhere.

The live change. `define --replace` of a RUNNING machine that changes `memory_mib` or `vcpus` is classed `LIVE` in the dry run when the new figure is within the maximum the running guest was defined with (the `--memory-max` or `--vcpus-max` of its recorded `vm-define`, else its own figure, which is no headroom), and is applied by the node script `vm-resources-set` (`profile=node`, allowlisted like `vm-nic-set`; `docs/VM-LIFECYCLE.md`):

- Memory: `virsh setmem --live --config`, a balloon (libvirt's manual: "perform a memory balloon of a running guest"; `<memory>` is the maximum at boot and `<currentMemory>` the figure the balloon leaves). The balloon's own figure is read back (`virsh dommemstat`, `actual`) for up to 20 seconds. A raise is expected to arrive; one that does not is exit 1 and the edit fails. A lower is a request to the guest, which gives back what it can: the answer says `lowered` (at the figure asked) or `requested` (the guest gave back only part, `actual` is shown), and nothing is forced. The record keeps the figure asked (`status` shows what the node says the guest has now) and the stored definition carries the figure asked. A figure under 256 MiB is not accepted in a definition at all.
- CPUs: `virsh setvcpus --live --config`, upward only, up to `vcpus_max`; the count the hypervisor reports (`virsh vcpucount --live --current`) is read back. The guest has to bring the added CPUs online itself (`VM-RES-NOTE` says so, and says "of which the guest has online: not known to HPS": the node reports the CPUs the hypervisor gave the guest, never how many the guest uses, and so does `status`: `vcpus 3 of 4 (of which the guest has online: not known to HPS)`). Observed on the lab (4 December 2026): a Debian 13 cloud image does NOT bring a hot-added processor online by itself. Three seconds after `VM-RES ... vcpus raised asked=3` the guest read `present=0-2` and `online=0`, and `nproc` stayed 1, until the guest wrote `1` to `/sys/devices/system/cpu/cpuN/online`. What runs inside a machine is the tenant's, so HPS puts nothing in a guest for this. A tenant who wants the processors used as they arrive carries a udev rule in the machine's own seed (for example a `write_files` entry in the `user_data` of its cloud-init `seed`, as `/etc/udev/rules.d/99-hotplug-cpu.rules`), one line:

  ```
  SUBSYSTEM=="cpu", ACTION=="add", TEST=="online", ATTR{online}=="0", ATTR{online}="1"
  ```

  The lab step that proved the file route seeded a unit that did the same after 45 s.
- Timings seen on the lab (from the command to the answer): a memory raise 11 s, a lower 30 s (the guest gave back all of it), vCPUs 7 s; the balloon of a machine just started stays at the maximum for about 75 s, until the guest's driver loads; a warm `migrate` after live changes paused the guest for 30 s (88 s in all) and kept both figures (`vm-define` on the destination with `--memory 1536 --vcpus 3 --memory-max 4096 --vcpus-max 4`).
- A CPU decrease stays `NEXT START`: libvirt's manual says a hypervisor "may refuse to disable certain vcpus such as vcpu 0" and that a live unplug waits for the guest to comply (`--async`); nothing documents it as safe for these machines.
- A definition whose `memory_mib` is above its own `memory_max_mib` (or `vcpus` above `vcpus_max`) is refused when it is read, before any dry run, naming both figures and which to raise: `memory_mib (8192) is above memory_max_mib (4096): raise memory_max_mib to at least 8192, or lower memory_mib to at most 4096`. The refusal is the same for the operator and the tenant. (The maximum the RUNNING guest was defined with is named by the dry run only when the edit leaves `memory_max_mib` out or equal to the figure.)
- Beyond the maximum stays `NEXT START`, and the dry run names the maximum and, for a machine with no headroom, says so. To have a larger maximum, set `memory_max_mib` (and `vcpus_max`) in the same edit: they are written when the guest is next defined.
- Before any node is called the allocation and the host's room are checked for the difference (the same checks `define` makes, the old figure of the machine taken out), so a raise with no room is refused with the figures and nothing is changed. The nodes are then asked the read-only `vm-resources-set --probe`, which the dry run asks too (the answer shows `VM-RES-PROBE ...`, in the tenant's answer without the host); a node without the script is refused with the way to update it.
- `status` shows both figures and what the balloon gives the guest now, for the operator and the tenant (no host): `memory 1024 MiB of 4096 MiB, balloon at 1024 MiB, vcpus 1 of 4`, and in `--json` `resources` (`memory_mib`, `memory_max_mib`, `balloon_mib`, `vcpus`, `vcpus_max`). The node's `vm-status` says it in a `RES` line (`memory-max`, `memory-now`, `balloon`, `vcpus-max`, `vcpus-now`); a node image without it leaves the definition's figures and no balloon. The line is shown for a machine with headroom, or whose balloon is not at the figure asked (a lower the guest answered in part: `the figure asked is 1024: the guest has not given it all back`). A live-changed figure is not drift: the `waits for next start` lines compare the figures the guest has now. An edit part way says `RESOURCES EDIT PART WAY`.
- Just after `start` the balloon sits at the maximum until the guest's own balloon driver loads, which happens with the guest's kernel (about 75 s on the lab), and the node's memory figure follows the balloon. `status` does not call that a difference of the definition and does not say the guest has been asked to give anything back: the figure is the one the machine was defined or last changed to, and the balloon is said as what it is, `memory 1024 MiB of 4096 MiB, balloon at 3347 MiB (settling to 1024 MiB since start)` (in `--json`, `resources.balloon_state` is `settling`; it always has a value: `settled` when the balloon is at the figure (or the node reports none), `settling` when it is above the figure since the start and the guest has not yet given it back, `partial` when it is not at the figure for any other reason, as a lower the guest answered in part). There is no `waits for next start` line for it. A lower the guest answered in part keeps its own words (`the figure asked is 1024: the guest has not given it all back`, `balloon_state` `partial` when the record says it was asked). A node figure below the recorded one is still the node's, so a change made outside HPS is still shown. `vm-start` does not ask the balloon for the start figure again: the lab showed a call of that kind to change nothing (the balloon began to fall about 25 s after the start, when the guest's driver loaded, and was at the figure at 70 s with it and 75 s without it), because the target is already set when the machine starts (libvirt starts a guest defined with `<currentMemory>` under `<memory>` at that target) and nothing moves the balloon until the guest's own driver is running. There is nothing to add to the start, and nothing waits in it.
- `migrate` and `drain` define the destination with the figures the guest has now (`--memory`, `--vcpus`, as recorded after a live change) and its maximums (`--memory-max`, `--vcpus-max`), so the saved state restores into it; `rename`, `grow-disk` and snapshots leave the maximums in the definition and in the recorded `vm-define` as they were.
- A failure leaves the record marked `resources_pending` and says so; the same `define --replace` finishes it (a figure that has arrived is `unchanged`). A figure that arrived is in the record at once (the recorded `vm-define`, and `live.memory`: asked, actual, result).

New node scripts: `vm-nic-set` and `vm-disk-add` (`profile=node`, allowlisted like `vm-disk-hotplug`). A node image without one is refused before any change (above); a stopped machine's edit does not need either script.

## Renaming a workload

```
hps-workload rename <old> <new> [--dry-run] [--json]
hps-tenant <tenant> rename <old> <new> [--dry-run] [--json]
```

A workload that has been created is given another name and keeps its data. This is for the name that was a mistake or has changed meaning; it is not
a copy and not a move: nothing on a storage host or a compute host is renamed, copied or moved, and no volume is written.

**The machine must be stopped.** Every machine of the workload is `stopped` in the record (or created and never started), and its host says so
(`vm-status`: shut off, or not defined). The name is carried by things that a running guest holds and that cannot be changed under it: its libvirt
domain, the name of its md array (`/dev/md/<machine>-<disk>`, which the guest's disks are), and the iSCSI initiator sessions of its legs. A running
workload is refused with that reason; stop it, rename it, start it. A host that does not answer is a failure with nothing changed, not a guess.

**Where the data stays.** The volumes keep the names they were made with (`<pool>/enc/vm/<workload>-<machine>-<disk>` and the iqns of the legs, which
are in the definition). The registry says which: `workloadstorage_<new>` holds, for each machine, the prefix its volumes are named by. Every place that
derives a volume name (`create` after a `destroy`, `status`, `destroy`, `drop-disk`, `grow-disk`, `move`, `migrate`, a disk added later) reads that
prefix, so all of them find the volumes. A disk added to the machine after the rename is named with the same prefix as the others. The key lasts as long as
the volumes do: `destroy` that keeps no disk, and `drop-disk` of the last kept disk, remove it. While it is there, `define` and `create` refuse a
workload whose volumes would be named by a prefix in it (two workloads would hold one volume); and the old name stays free to define again, for new volumes.

**What follows the name.** The machines are named after the workload: a machine called `<old>` becomes `<new>`, one called `<old>-<rest>` becomes
`<new>-<rest>`. If the workload has one machine that does not carry the workload name it keeps its own name. A workload of several machines of which any
does not carry the workload name is refused, naming the machine: HPS does not choose a name for it. The rename writes, under the new name: the definition
(`name`, the machine names, a `boot_server` that names the workload); the record (`workload_<new>`: the machines, the md devices and mirror names, the
recorded `vm-define` arguments; the MACs, the host, the state and the disks' legs are copied as they are); the record of kept disks; the DHCP reservations
(`workloadnet_<new>`: the MACs and the reserved address are kept, the DNS names become the new ones and are published again). It undefines the old shut-off
libvirt domain on its host, so that `start` defines it again from the record under the new name, with the MACs it had. The mirror is assembled at that start
under its new name from the same legs.

**The guest's own host name is the guest's.** HPS does not run the seed again and does not write into the guest. A guest that was given its host name by its
seed has the name it had. A guest that takes its name from DHCP has the new one at its next boot (the reservation carries the new name); one that
keeps the old name at boot has to be told its name from inside. A guest's DNS name from HPS is the new one at once.

**Refused, with nothing changed.**

- the new name is taken: by a workload (record), a stored definition, kept disks, reservations, or the volumes of a renamed workload; the operator is told
  which, a tenant is told only that the name is not available (and a machine name that another workload or host has is refused the same way);
- the name is not a workload name (1 to 32 of a-z 0-9 -, a letter first), or both names are the same (usage, exit 2);
- the workload does not exist, has no machine, or is part way through a create, a destroy, a move, a migrate or an edit (its mark is named);
- a tenant renames only its own workload; another tenant's, or none, is refused as a workload that does not exist;
- another workload names this one in `apart_from` or `boot_server`: define that one without it first;
- the workload has several machines and one does not carry its name (above);
- a machine runs, or its host says it does.

**An interrupted rename is finished by running it again.** The order is: the nodes are asked; the volume prefixes are claimed (`workloadstorage_<new>`); the
old record is marked `rename_pending` `{to, at, by}`; the new record (marked `renamed_from` `{workload, at, by, pending}`), the new kept record, the new
reservations and the new definition are written; the old guests are undefined; the old record is removed (the commit: from here the new record is the
workload); the old kept record, reservations, claim and definition are removed; the mark is cleared. Before the commit the old record is the workload and the
new one waits, marked pending: `start` and the other verbs refuse both (status and console work), so no machine runs under two names and no disk has two
owners. After the commit only the new record exists. `rename <old> <new>` run again finishes it from wherever it stopped (every step is repeatable);
`rename <new> <old>` (the names the other way round) puts it back while the old record is still there, removing what was made. A `--dry-run` says which of these
it would be.

**Operator API.** `rename` is an `hps-workload` and an `hps-tenant` verb like the others: the `ips-admin` wrapper passes plain tokens and logs them, a full
operator credential may run `hps-workload`, and a tenant credential reaches only `hps-tenant <its tenant> rename`. There is no list of verbs to extend.

**Not observed in this repository** (the tests run the real code against a simulated node, as for `move`): that `start` of a renamed machine assembles the
md array under the new name from the legs of the old one (`mdadm` names the array by what `mirror-assemble` gives it; the superblock still holds the old name,
and `--update=name` is not used); that libvirt defines the guest again under the new name with the same disks and MACs; and that `vm-undefine` of the old
shut-off domain leaves the disks alone. Lab step: create a two-leg workload, `stop` it, `rename` it, read `vm-status` on the compute host (no domain of the old
name), `start` it, and read `mdadm --detail /dev/md/<new machine>-root`, `virsh domiflist` (the MACs), and the guest's disks.

## Releasing a workload

```
hps-workload release <name> [--dry-run] [--json]
```

A machine that was a workload of a base becomes a host VM of its bootstrap layer host (`hps-bootstrap host-vm-add`, `docs/BOOTSTRAP.md` "Moving a
base host to the layer"). The workload record has to go first: two records of one machine start it twice. `release` removes the workload record and
the libvirt definition of each of its machines on the compute host. It touches no disk, no host record, no DHCP reservation and no reservation of
the machine's own host record, and it keeps the stored definition `workloads/<name>.json`.

**Which workloads.** Every disk of every machine is a whole disk of the host (`host_disk`), or the machine has no disk. A workload with any
volume-backed disk (a disk with legs) is refused (exit 3) with the disks named: its volumes, exports and mirrors belong to `destroy`, and a
release would drop them from view with the data in place.

**The machine must be stopped.** The compute host is asked (`vm-status`); a guest that is not shut off is refused with the line to stop it first
(`hps-workload stop`), and `vm-undefine` is called only for a machine that is defined. A machine the host does not have defined needs nothing there.

**A compute host that is off or gone.** When the host does not answer, the record is released all the same, in the registry only; the result
says so for each machine ("the libvirt definition is NOT removed"), the note `workload_<name>_destroyed` carries `registry_only` true, and the
definition left on the host is removed with `vm-undefine` when the host returns (or goes with the host's next RAM boot).

**What is left.** The note `workload_<name>_destroyed` with `released` true, who and when. The stored definition is the operator's intent: `hps-workload
create <name>` brings the workload back from it (and removes the note), as after a plain `destroy`. `release` writes an event line (`kind=workload`).
`--dry-run` makes the same checks, asks the host, and says what it would do.

**What the layer does about a record that was missed.** `hps-bootstrap host-vm-add` refuses a MAC that is the NIC of a machine of a workload that is
still recorded (exit 3, one line naming the workload and `hps-workload release`). A workload's autostart (`hps-workload autostart <host>`) skips
a guest whose MAC is a host VM of any bootstrap host, with one log line, and the host that runs the host VM starts it.

Exit 0 released or planned, 3 refused (nothing changed), 2 usage, 4 not found, 1 failed.

## Move a stopped workload

```
hps-workload move <name> [--to <host>] [--dry-run] [--json]
```

`move` takes a stopped workload whose disks are all on storage hosts to another compute host, so that the next `start` runs it there. It
is an operator's verb: a tenant has no such verb and is shown no host. It does not start the workload. After it `hps-workload start <name>`
is all that is needed: the guest is defined on the new host from the record, with the MACs it had.

**Why it needs the workload stopped.** The disks of a guest are exported over iSCSI to one initiator, the compute host. The node script
`iscsi-export` only adds an initiator to a target and nothing takes one away, so the move removes the target (`iscsi-unexport`) and exports
it again for the new host's initiator alone. A running guest would lose its disks at the first call. Every VM must be recorded `stopped`;
a `running`, `defined` (never started) or `suspended` VM refuses the move (a suspended VM's memory is a state file on the old host).

**Why it is not for a dead host.** `move` is not the restart of guests after a host dies (`docs/FEATURES.md`, "Guest restart on another
host", which is planned and needs a confirmed fence that is not designed). It refuses unless the old compute host answers and itself
confirms, read-only, that every VM of the workload is shut off (or not defined there) and that none of the mirrors of its disks is
assembled or has an iSCSI session. A host that does not answer is the fenced case and this verb does not handle it: there is no force
flag, no timeout after which it goes on and no other way round the ask.

What the old host can confirm, and what it cannot. `vm-status <vm>` says `shut off`, or exits 4 `is not defined`. `mirror-status <mirror>`
says `MIRROR <name> absent`, with the array `absent` and no leg with `session=logged-in`, or exits 3 `is not a mirror on this node`.
`mirror-status` reads the sessions of the legs a mirror's sidecar file names; `mirror-stop` removes that file only after it has logged every
leg out, and `mirror-assemble` writes it after the legs are resolved. A session that was opened by a failed assemble and left, with no
sidecar file, is therefore not shown by any read-only script. No other script lists the initiator's sessions (`iscsi-status` is the
target side). The move relies on what the stop path guarantees for that case.

**Refusals** (exit 3, nothing changed, each with its reason): no record; a VM not `stopped`; a suspended workload; the VMs on more than one
host, or the record and the definition naming different hosts; a disk with a leg local to the compute host (the disk cannot follow); the old
host not answering or not confirming; `--to` not a host in the registry, the current host, a host that `HPS::Placement` does not count as
usable (not paired, powered off, draining), a host with no room (the node's guest memory limit less what the other stored definitions commit;
a limit that cannot be read is no room), a host with no address on the storage networks the legs use, a host that holds a leg of the
workload's disks, a host that does not carry the stored definition's `needs` or carries a workload of its `apart_from`, and, for a tenant's
workload, a host that is not one of the allocation's compute hosts; an export of one of its disks that is not recorded as this workload's
(for another initiator than the old host's, for another zvol, a second iqn for the zvol, no export recorded, or a storage host that is not in
the registry): such an export is never adopted. Without `--to` a tenant's workload is placed among the allocation's hosts with the current
one left out, by the rule of define (the fewest of the tenant's VMs, then the most memory left, then the name), and an operator's workload
needs `--to`.

**What it does, in this order.** Everything above is checked first, then:

1. The old host is asked (`vm-status`, `mirror-status`). Anything but a clear answer ends the verb with nothing changed.
2. The new host gets what `create` gives a host and `start` does not: `net-bridge-ensure` for the nets of the VMs it has no bridge for (the
   host key `nets` is extended first and put back if the call fails). The VXLAN links are `start`'s own and are made at every start; the
   image cache is not needed, because the image path in the `vm-define` arguments is a record of where the guest was made from.
3. The record is marked `move_pending {from, to, at, by}`. From here `start`, `stop` and the other verbs refuse the workload; `status`,
   `console` and `destroy` still work.
4. `vm-undefine` of each VM on the old host, so that no stale domain with the same name and MACs is left.
5. Each export of each disk: `iscsi-unexport`, then `iscsi-export` for the new host's initiator, through `HPS::Storage`, so the storage
   host's `storage_exports` carries the new initiator and `hps-storage <host> up` re-exports it.
6. The stored definition (`compute_host` of each VM) and the record (`host` of each VM, the image directory of the recorded `vm-define`
   arguments, which differs between a host with a pool and a thin host, and `moved_from` and `moved_at`; `last_owner` stays as history) are
   rewritten and the mark is removed.
7. One event: `move <name> ok: moved from <old> to <new> by <user>`.

The define lock is held from the first read to the last write. After a successful move the workload's entries are taken out of
the old host's drain record (`drain` and `undrain` of that host), leaving the mark and the other entries, so that `undrain` does
not act on a guest that is no longer there; the move says how many it removed. `drain` itself moves a workload this way when its host has no pool
("Drain and undrain").

**One operation at a time on a workload.** Every verb that changes a workload's running state or its node-side objects (`create`, `start`,
`stop`, `restart`, `suspend`, `resume`, `resume-paused`, `grow-disk`, `destroy`, `move`, and what `drain`, `undrain`, `autostart` and the boot
watch do through them) holds the workload's lock, `<definitions dir>/.<name>.run.lock`, for its whole run. A move and a start of the same
workload therefore never overlap: the start's checks and its node calls happen under the lock, after the move has finished or before it began.
A verb that finds the lock held waits up to 120 s (`HPS_WORKLOAD_LOCK_WAIT`, whole seconds) and then refuses, exit 3, with
`another operation on workload '<name>' is running`; it never goes on without the lock. `status`, `console` and `--dry-run` take none.
`hps-workload restart` takes the lock once and passes it to its stop and start; `hps-tenant restart` runs the two halves as two
`hps-workload` verbs, each under the lock. The lock is taken before the define lock, never after it.

**A move that stops part way.** Every step can be run again. A failure before step 3 leaves the workload startable on the old host. A failure
after it says in what state the workload is, that the record is marked, and what to run: `hps-workload move <name> --to <new>` finishes the
move, `--to <old>` puts it back (the exports go back to the old host's initiator, the definition and record stay as they were). Another `--to`
is refused while the mark is there. A `start` meanwhile is refused and names both commands.

`--dry-run` prints the plan (the node calls in order, the changes to the registry) and calls no node. `--json` prints the result.
Exit: 0 moved (or the plan), 3 refused, 1 a step failed part way (the message says in what state it left the workload).

## Migrate a running workload

```
hps-workload migrate <name> [--to <host>] [--cold] [--dry-run] [--json]
```

`migrate` takes a RUNNING workload, its disks all on storage hosts, to another compute host with a pause: the guests are saved, their disks are handed to the other host, and they are restored there where they left off. It is warm, not live: the guests are off from the save to the end of the restore (seconds for a small guest, minutes for a large one, since the memory is written and read once), and open TCP connections time out as they would in any pause. The pause is measured and printed apart from the total (`paused 31 s, total 127 s`; `migrate_pause_seconds` in the record is the pause alone): it runs from the start of `vm-state-save` to the end of `vm-state-restore`, and only what needs the guest off is inside it (below). Every node and storage call is timed in whole seconds: the answer of a finished migration lists the steps with their seconds, and the text of a failure ends with `Per step: <script> on <host> <n> s, ...`, so the time of a pause can be read step by step. `move` is the verb for a stopped workload; `migrate` refuses a stopped one and says so. It is an operator's verb: a tenant has none (the tenant credential is denied `hps-workload` altogether) and is shown no host. A tenant's workload with no `--to` is placed by `HPS::Placement` as `move` places it; an operator's workload needs `--to`.

Everything is an ordinary component: the memory is libvirt's saved state (`virsh save` and `virsh restore`), the mirror is ordinary md assembled on the compute host, the legs are ordinary iSCSI. A disk is open on ONE host at every moment, and no export is ever open to every host.

**The order.**

1. Check everything, changing nothing: the record, the hosts, the disks, the exports, the destination's room, and the read-only questions to the nodes (below).
2. Mark the record (`migrate_pending`, phase `begun`). Outside the pause, with the guests running: make a scratch volume for each VM on a storage host and export it to the source's initiator and to the destination's; admit the destination's initiator to every disk leg as well (`iscsi-export`, the source's stays); make the destination's VXLAN links (`prepared`).
3. THE PAUSE BEGINS. The VMs are recorded `migrating`; each is saved onto its scratch volume with `vm-state-save` and stops (`saved`).
4. Every mirror is stopped on the source, and the source is asked, read-only, to confirm that no mirror is assembled and no session is logged in (`stopped`).
5. On the destination, per guest: every mirror assembled (`mirror-assemble`; the device `/dev/md/<mirror>` exists on a host only while the mirror is assembled there), then the guest defined with the MACs it had (`vm-define` refuses a `--disk` device that is not there), and so (`assembled`) `vm-state-restore` each guest (`restoring`). The dry run lists the same order. The guest defined on the destination has a uuid of its own (`virsh define` makes one), and the saved image carries the one the guest had on the source; libvirt restores into the XML of the image and refuses ("domain already exists with uuid") a persistent domain of that name with another uuid. So `vm-state-restore` first reads the image's uuid (`virsh save-image-dumpxml`) and, when the destination's definition has another, redefines it with the image's: the same XML as defined there (its disks, bridges and metadata are the destination's own), only `<uuid>` replaced, by `virsh undefine --keep-nvram` and `virsh define`; when the new definition cannot be made the old one is put back. The way back, onto the host that saved it, has the same uuid and changes nothing. A failed restore names libvirt's own error in its marked last line.
6. THE PAUSE ENDS with the restore; the guests run: the point of no return (`restored`). The definition and the record are rewritten (the host, state `running`, `moved_from`, `migrated_at`), then, outside the pause, the source's initiator is revoked from every disk leg (`iscsi-revoke`: the exports admit the destination alone), the source's shut-off definitions are removed, the scratch volumes are unexported (which takes their access lists with them) and destroyed, the mark is removed.

The mirror is never assembled on two hosts, and nothing is assembled on a host before the other host's mirror is stopped and confirmed. The save comes before the stop (the guest is writing until it is saved), the stop before the assemble. The destination is admitted to a disk before the save, which is not a second writer: an access-list entry is permission to log in, and the destination logs in only in its `mirror-assemble`, after the source's `mirror-stop` has logged the source out and the source has confirmed it holds nothing. The source's entry is removed only after the restore, once the destination runs on the disk. (Nothing on a compute host logs in by itself: `mirror-stop` deletes the node records, so no record of the destination can log in on a restart. A storage host that reboots meanwhile re-exports from its record, which names the destination since it was admitted; the source's guest would lose that path for the length of the reboot, as it would in any reboot of a storage host with one leg gone, and the other leg of a mirror carries it.)

**Where the memory goes.** The saved memory is on a scratch volume, not on a host: a zvol on the storage host of the workload's first leg (a storage host with a pool when the workload has no disk leg), `<pool>/enc/vm/<workload>-<vm>-memstate`, sized from the guest's memory plus a tenth and 512 MiB, exported over iSCSI to the source's initiator and (before the save) to the destination's, written by `vm-state-save` (log in, a fresh `ext4`, mount, `virsh save --running`, sync, unmount, log out), read and removed by `vm-state-restore` on the destination, then unexported and destroyed. It counts against nothing of the tenant's (it is in no definition and no allocation) and is destroyed on every path: after the migration, after a back-out. No compute host needs a pool: a host with no pool of its own (the lab's compute hosts) is the normal case, and nothing in this verb uses `vm-save` or a host pool. Compute nodes need `mkfs.ext4` (package `e2fsprogs`); `vm-compat` reports whether the node has it and `migrate` refuses, changing nothing, where it is missing. No node needs to trust or reach another.

**What the pause holds, and what it cost.** In the lab proof of 4 December 2026 a 768 MiB guest was paused 100 to 112 s of a 127 s run, because the five exports to the destination (8, 9, 8, 8, 8 s) and the five revokes from the source (5, 5, 5, 5, 4 s) ran one after another while the guest was off. An `iscsi-export` or `iscsi-revoke` takes 5 to 9 s because it is a node call that starts `targetcli` several times (a listing for each object, the create, `saveconfig`), not because it moves data; it is the same on every call and does not grow with the disk. Now the pause holds only what needs the guest off. By the measured figures: save 9, stop of the mirrors 1 + 2, assembly 5 + 5, define 2, restore 8, in all about 32 s, and the read-only confirmations of the source add a node call or two. The total stays about 127 s: every call is still made, only the ones that do not need the guest off moved out of the pause. The dry run marks the steps of the pause `[paused]`, and the answer marks them in the list of steps. The calls to the storage hosts and to the compute hosts are made one after another, as every verb makes them (HPS has no way to run node calls at the same time); made at the same time, the four grants to two storage hosts would take about 17 s instead of 33 s outside the pause, and the two assemblies about 5 s instead of 10 s inside it. That is not built.

**The guest's clock.** A restored guest's clock is behind real time by the length of the pause. libvirt's documentation says nothing of guest time after a restore (its `<clock>` and `<timer>` settings, `tickpolicy` among them, say what the emulated timers do with ticks missed while a guest is paused, not what the guest's wall clock reads afterwards), and `virsh domtime --sync` sets it from the host only through a guest agent ("some hypervisors may require a guest agent to be configured in order to get or set the guest time"; QEMU does). The product writes `<clock offset='utc'/>` with no timer settings and no agent channel (`vm-define`), and nothing steps the guest's clock after a restore: the guest's own time client (chrony or systemd-timesyncd, whichever its image has) steps it at its next poll, and a guest with none stays behind. Building the fix needs a guest agent in every image (a change inside the guest), which this verb does not ask of one, so it is a limit, not a feature. Its visible effect is on timers the guest runs against real time, a DHCP lease above all: the guest's renewal falls late by the pause, and a lease that has less left than the pause lapses on the server and is renewed afresh (the pinger gap of 131 s against 104 s in the lab proof). The shorter pause above is the mitigation. The lab step that shows it: after a `migrate`, `date -u` in the guest against `date -u` on the host at once, and again a minute later (the difference at once is about `paused N s`; whether it closes is the guest's time client), `chronyc tracking` or `timedatectl timesync-status` in the guest, and the lease line of the guest's DHCP client.

**What it refuses (exit 3, nothing changed).** A workload with no record; one not running (a stopped one is moved; a suspended one is resumed first); a partly destroyed one; one with an unfinished move; `--to` not a host, the current host, not placeable (draining, powered off, not paired), outside the tenant's allocation, or without room; a disk with a leg on the compute host itself or a whole host disk; a disk held in memory (a saved state would not hold it); the VMs on more than one host; no recorded MACs; a source that does not answer or does not confirm that each guest is running and each mirror clean and every leg an in-sync member ("A host that does not answer is the fenced case, which this verb does not handle", as for `move`); a node that lacks one of the scripts; a destination that cannot take the saved state (next). Each refusal is before any change on a node or in the registry.

**CPU and machine type.** A saved state is only as portable as the CPU and machine it was made on. The preflight asks both hosts (`vm-compat`, read-only) and refuses, with the reason, when the destination's QEMU is older than the source's, when it does not know the machine type the guest runs (the canonical `pc-q35-N`, as the running domain says it), or when the guest's CPU mode is `host-passthrough` and the CPU vendor, family or model differs or the destination lacks a feature of the source's. A `host-model` or named CPU is expanded by libvirt and is accepted with another CPU.

**A node that lacks a script.** (The dispatcher says `script not permitted: not in scripts.conf`; every verb reads it the same way.) `vm-state-save`, `vm-state-restore`, `vm-compat` and `iscsi-revoke` are new node scripts. A node whose image is older than this release does not have them: `migrate` asks each node it will use, with `--check`, before the first change, and refuses with `the node <host> has no node script <name> (an older node image: bring it up to date with hps-node bundle-refresh <host>, then run this again); nothing was changed`. `bundle-refresh` delivers the scripts to a running node without a reboot (the allowlist is rewritten and the agent reloads it); a node that boots from the new image has them already. On the lab, run `bundle-refresh` on the compute hosts and the storage hosts first, and check that `mkfs.ext4` is on the compute hosts (`vm-compat` says).

**Kept, mirrored, one-copy and several disks; several VMs.** A mirrored disk is stopped on the source and assembled on the destination from its two legs. A one-copy disk is the same with one leg. A kept disk (`keep`) is a disk like another: its legs are handed over with the rest, and it is kept when the workload is destroyed as before. Every disk of every VM goes over together; the workload is the unit. The VMs are saved consumers first, and every save comes before any mirror stop; they are restored providers first (the order of `start`).

**Where the memory is saved.** `virsh save` and `virsh restore` are carried out by libvirtd, in the host's mount namespace, not in the private namespace of the node script. `vm-state-save` and `vm-state-restore` therefore mount the scratch volume under `<run dir>/vmstate/<vm>` through the init system (`systemd-run --wait --pipe`, as `hps-node bundle-refresh` leaves the executor) and check that it is a mount of the host namespace before the guest is touched (refused, 3, the guest running). A failure after `virsh save` has stopped the guest brings it back from the file just written. A node without `systemd-run` is refused by `--check`.

**What a failure says.** A node script that fails ends its error output with one marked line (`VM-STATE-SAVE-FAILED`, `VM-STATE-RESTORE-FAILED`, `MIRROR-GROW-FAILED`, `VM-NIC-FAILED`, then the subject and the reason, no secret). The message shows that line, else the last line that is not a `+` trace line. After a back-out the message names the host the workload was put back on.

**A migration that stops part way.** Every step can be run again, and the way back is the mirror image of the way forward.

- Before the guests run on the destination (any phase before `restored`) the saved memory is intact and the disks are untouched since the save, so a failure BACKS OUT BY ITSELF: from the stop on, the destination's mirrors are stopped and confirmed and any guest defined there removed; the mirrors are assembled on the source and the guests restored there (the source's access was never removed before the restore, so nothing waits for the storage hosts while the guests are off); then, outside the pause, the source's initiator is admitted again (which makes the record name it) and the destination's removed, the scratch volumes are destroyed, the record says `running` on the old host again and the mark goes. The error says it was put back. What the back-out does at each step of a migration that fails there:
    - the scratch volume or a grant to the scratch volume or to a disk leg (before the save): nothing ran away; the destination's grants made so far are revoked, the scratch volume destroyed;
    - the save: the guest runs on (a failed `virsh save` leaves it running, one that failed after saving brings it back from the file); the grants are revoked, the scratch volume destroyed;
    - the stop of the mirrors, or the read-only confirmation after it: the guests are off, the saved state is intact; the mirrors are assembled on the source again, the guests restored there;
    - the assembly or the define on the destination: its mirrors are stopped and confirmed, the guest it defined removed, then as above;
    - the restore on the destination: the state is kept by the restore; the destination is emptied and the source restores it;
    - the revokes, the source's definition and the scratch volumes after the restore: no back-out (the guests run on the destination); `migrate <name>` again finishes the clean-up, every step of which is safe to repeat.
- If the back-out fails too, the mark stays (`migrate_pending`, with its phase) and every other verb refuses the workload except `status` and `console`: `hps-workload migrate <name> --to <old host>` runs the back-out again (and `migrate <name>` with no `--to` does too once a back-out has begun). A migration whose process died before it could back out is gone forward with `migrate <name>` and no `--to`. Another `--to` is refused while the mark is there.
- `--cold` with `--to <old host>` is the last resort when the saved state cannot be read on the source either: the guests are started from their disks (`vm-start`), as after a power cut. The memory is lost, and the event says so.
- After `restored` the way back is closed (refused, saying so): the guests run on the destination. A failure of the clean-up (the old host's shut-off definitions, the scratch volumes) leaves the mark at `restored`; run `migrate <name>` again to finish it.
- The point of no return is the destination's successful `vm-state-restore`: a restore consumes the saved state.

**Events and audit.** As `move` writes them: a notice `migrate <name> ok: migrated from <a> to <b> by <who>, paused N s` (`done`), `refused` and `failed` events for a refusal or a failure with the reason, and the audit line of the operator's call. A drain migration writes `drain <host>: migration of <workload> (class N) ...` events.

`--dry-run` asks the nodes the read-only questions (the compatibility, the guests' state, the mirrors) and prints the plan, the node calls in order with the reason for each and the changes to the registry; it changes nothing and takes no lock. `--json` prints the result. Exit: 0 migrated (or the plan; also a put-back), 3 refused, 1 a step failed part way (the message says in what state it left the workload).

## Workload classes

A definition may carry a top-level `class`: the workload's class, a whole
number 1 to 4, default 3. The class decides what happens to the workload when
its compute host must go down (`drain`, below). It is another field than a
VM's `priority`, which orders start and stop inside one workload.

| Class | Meaning | `drain` does |
| --- | --- | --- |
| 1 | Core: IPS, DNS, syslog, dispatcher, edge firewalls | migrates it to another host with a pause (`migrate`); when none can take it, suspends it; on a host with no storage pool, stops it cleanly, moves it and starts it elsewhere |
| 2 | Customer-facing services | migrates it, else suspends it; on a host with no pool, as class 1 |
| 3 | Ordinary workloads (default) | migrates it, else suspends it; on a host with no pool, as class 1 |
| 4 | Batch and test | stops it cleanly |

`define` and `create` refuse (3) any other value, a string or a fraction
included, and the message names the classes. `create` writes the class into
the record (`class`); `list` shows it in the `CLASS` column and `status` in
its first line, and both carry `class` in `--json`. A record made before the
key existed has none: it reads as 3 and is not rewritten by a read. A recorded
value that is not 1 to 4 shows as `?` in `list`, and `drain` refuses until it
is set.

```
hps-workload set-class <name> <1-4> [--dry-run] [--json]
```

`set-class` changes the class after `define` or `create`: in the stored
definition (rewritten as canonical JSON, so a later `create` keeps it) and in
the record of a created workload. Either may be absent, not both (4). It makes
no node call and the guests are not touched. It is logged as one event line (kind `workload`, subject the workload, state
`done`, notice): `set-class <name>: class 3 -> 2 by <operator> (definition,
record)`.

## The tenant label

A definition may carry a top-level `tenant`: the name of the tenant that owns the workload, a JSON string
matching `^[a-z][a-z0-9-]{0,31}$`. `define` refuses (3) anything else. A workload without the key belongs to no
tenant. The label is a name and carries no key and no encryption (`docs/TENANTS.md`). `create` writes it into the
record (`tenant`), and `list`, `status` and `hps-tenant` read the record, never the definition. A record whose
`tenant` is not a valid name reads as no tenant.

```
hps-workload set <name> --tenant <T> [--dry-run] [--json]
hps-workload set <name> --tenant '' [--dry-run] [--json]
```

`set --tenant` writes the label after `define` or `create`: in the stored definition (rewritten as canonical
JSON, so a later `create` keeps it) and in the record of a created workload. `--tenant ''` removes it. Either may
be absent, not both (4). It stands alone: combined with another `set` option it is a usage error (2). It makes no
node call and the guests are not touched. It is logged as one event line (kind `workload`, state `done`, notice):
`set-tenant <name>: tenant none -> acme by <operator> (definition, record)`. It is an operator act: a tenant
credential reaches `hps-tenant` and `hps-tenant-define` only.

`define` and `set --tenant` hold the tenant's allocation (`docs/TENANTS.md`, "The allocation"): a definition that
carries a `tenant` with an allocation is refused (3) when it would exceed the tenant's workloads, memory, vcpus or
disk (every leg of every disk counted, so a tenant whose disks are mirrored by the allocation's two disk hosts uses twice its disk size),
or when a VM is on a network that is not in the allocation's list; the text
names the figure, the limit, the use and the request. `define --replace` counts the replaced definition out. A
tenant with no allocation is not held, and `define` says so in a note. Every `define` also refuses a definition whose
memory, with what the other stored definitions commit on the same compute host, exceeds the host's guest memory
(`guest_mem_max_mib` of its `host-resources` RESERVE line); a host whose limit cannot be read is not checked for an
operator.

## Capacity

```
hps-workload capacity [--json]
```

The cluster's capacity and what the stored definitions commit of it, read-only: per compute host and in total the
guest memory (limit, committed, remaining) and the vcpus (guest CPUs, committed, ratio), per storage pool the size,
what the workload disks commit and what remains, and per tenant its allocation and use. A workload counts once it is
defined, created or not, running or not; every leg of a disk counts, so a mirrored 20G disk is 40 GiB. Each tenant is stated as
`mirrored` (the hosts of its two copies), `single-copy` or `NOT CHOSEN` (text column DISKS; `placement` in `--json`). The compute hosts of an allocation are listed, comma-separated, in the column HOST (`allocation.hosts` in `--json`). The limits
come from the nodes (`host-resources`, `storage-pool-inspect`); a host or pool that cannot be read is named as
unreadable, the limits of the total are left out and the exit status is 1. `--json` is `{ok, errors, hosts: [{host,
id, ok, workloads, mem_mib: {committed, limit, remaining}, vcpus: {committed, guest_cpus, ratio}}], pools: [{host,
pool, ok, committed_mib, size_mib, remaining_mib}], total: {complete, mem_mib, vcpus}, tenants: [{tenant,
allocation, placement: {mode: mirrored|single-copy|unchosen, hosts}, used: {workloads, mem_mib, vcpus, disk_mib}, exceeds}]}`; an unreadable host or pool has `error` and no
limit. `hps-node resources` still shows the figures of one host and counts the created guests of its records
(`COMMITTED`); `capacity` counts the defined workloads.

A base host (`BSL,BASE`, "Base hosts" section and `base` list) has its limits from the same `RESERVE` line: its RAM
less `host_mem_mib`, and its CPUs less `host_cpus`. `host-reserve-apply` reads the host's registry `TYPE` from the boot
server (`hps.ips=` of the kernel line, else `IPS_ADDRESS` of `bootstrap.conf`) and applies the `BASE` reserve for
`BSL,BASE`. The boot server tells a caller by its source address; a layer host that runs the boot server itself, in a
container, reaches it from an address that is not the host's registered one, and would get no `TYPE`. So the script
names itself with `mac=` (`hps.mac=` of the kernel line, else `BOOT_NIC_MAC` of `bootstrap.conf`) on the read of `TYPE`.
The boot server honours `mac=` for that read only, and only when the address named no registered host; `TYPE` is not a
secret, and a write over this channel is refused as before. When the `TYPE` is not read the roles are the image's
(`BSL`), the `RESERVE` line carries no guest limit (`guest_mem_max_mib=-`), and `capacity` names the host as unreadable
(exit 1) until the reserve is applied again: `hps-reserve-refresh.service` does that again 45 s after a run that did not reach the boot server (up to 12 starts), then `hps-reserve-refresh.timer` every 30 minutes, and `hps-node
bundle-refresh` brings a newer `host-reserve-apply` to the host. The boot server's `boot_manager.sh` is part of the
IPS image, so the layer's boot server needs the new image (or its `boot_manager.sh`) as well.

## Drain and undrain

```
hps-workload drain   <host> [--include-nodes] [--migrate | --no-migrate] [--dry-run] [--json]
hps-workload undrain <host> [--dry-run] [--json]
```

`drain` empties a compute host before a planned reboot; `undrain` brings its
guests back afterwards. `<host>` is a MAC or a registry hostname.

**What drain does.** It marks the host not placeable, then handles each guest
the workload records say is running there, lowest class first: class 4 is
stopped (`stop`, never forced); a running guest of class 1 to 3 is MIGRATED (`migrate`, action `migrate`) to another host
only when `--migrate` is given and one can take its workload; without it, and when none can, it is handled as drain did before migrate existed: class 3 suspended (`suspend`),
class 1 and 2 suspended as well, or on a host with no pool stopped and moved (below). The migration is checked first
(a dry run of `migrate`, the host chosen as drain chooses for a move) under the workload's lock; when it cannot be done
the note says `not migrated: <reason>` and the old action follows, so a drain is never refused for want of a migration. `--migrate` asks for the migration (a drain
migrates nothing otherwise); `--no-migrate` is accepted and is what a drain does without `--migrate`; giving both is a usage error (2). `--dry-run` asks the nodes the read-only questions of `migrate --dry-run` (it sends nothing that changes anything) to say, for each such workload, `would migrate to <host>` or `not migrated: <reason>` with the action that follows. A migration that fails is backed out by `migrate` itself and the guest is `left` running
on the draining host (the error says so), which counts as guests left and exit 5; one whose clean-up of the old host did not finish is
done, with the error as a note, and `hps-workload migrate <workload>` finishes it. The workload is the unit: all its guests on the host go together. Inside a class the order is by workload name,
and inside a workload its stop order. Guests that are stopped, suspended or
only defined are listed as `left as it is` and not touched. The actions are the
`stop` and `suspend` of this page, one VM at a time, so their node calls,
refusals and records are the same. A guest that cannot be suspended because its
host has no storage pool is not suspended but moved ("A host with no pool").

**A host with no pool.** `suspend` saves a guest's memory to the pool of its
compute host (`<pool>/enc/state`), so on a host with no pool of its own (no host
key `storage_pool`, and no local disk leg of the VM) there is nowhere to put it,
and `suspend` refuses. For a running guest of class 1 to 3 on such a host `drain`
therefore stops its workload and moves it, with action `move`:

1. The move is checked first, changing nothing (`hps-workload move --dry-run`, with
   a running VM counted as stopped). A workload that cannot be moved is left running
   and is never stopped.
2. The workload is stopped cleanly, never forced (`stop`).
3. It is moved with `hps-workload move` ("Move a stopped workload"), which chooses
   the host: for a tenant's workload `HPS::Placement` among the allocation's hosts, the
   draining host left out, never a host marked `drain` or one that is powered off or not paired,
   honouring the definition's `needs` and `apart_from` and the memory room of each host.
4. It is started on the new host (`start`).

The workload is the unit: all its VMs on the draining host go together, and the whole sequence
runs under the workload's run lock, taken once and passed to the stop, the move and the start
(none of them waits on it). A workload with a node or infrastructure VM is not moved: the rule for
nodes above holds and its other guests keep the `suspend` action (which then says why it cannot be done).
A workload with no tenant (an operator's) has no allocation, so drain (and only drain) chooses its host among every host of the
registry that has the compute role (host key `TYPE`, a comma list of roles, has `TCH`; a converged `SCH,TCH` host qualifies, a storage-only, container or builder host does not and is reported `is not a compute host`) and that `HPS::Placement` counts as usable (paired, not powered off, not marked `drain`), not the draining host, with the layout
networks the VMs name attached (host key `nets`), with no registry problem for it (storage addresses, a leg of its disks on the host) and
with memory room by the rule of `move`; of those the one with the most guest memory left, then the name. A tenant's workload is unchanged:
its allocation's hosts, `needs`, `apart_from`. When no host qualifies the workload is left running and never stopped, and the entry names
the reason for each host (`no host of the cluster can take workload '<name>': <host>: <reason>; ...`). The plain `hps-workload move <name>`
without `--to` still refuses an operator's workload: drain passes the option, the verb's default is not changed.
A host with a pool behaves as before.

What is left, and where. A workload that cannot be moved (a disk with a leg on the compute host,
no host with room, no host in the allocation, a lock held by another operation) is left running, never stopped.
One whose clean stop did not complete is left as it is. One that was stopped and whose move then
failed is left stopped on the draining host (the error says so, and when the move is part done, what state it
is in). One that moved and whose start on the new host failed is on the new host, stopped; its entry has result
`moved-stopped` and `moved_to`, and the error names the new host and the command to start it. Each of these makes
the outcome `guests-left` and the exit 5, as for a failed suspend; nothing is forced. The text and the event line say what state each
is in: `still running` (with `NOT ready for reboot`) only for a guest that runs on the draining host, `stopped on <host>, not moved` (`not_moved`
in `--json`, entry field `running` 0) for one stopped there, and `moved to <host>, not started` (`not_started`) for one that moved. Only a guest
still running on the draining host sets `ready_for_reboot` to false: one stopped there, or already moved away, does not block the reboot.
A dry run of `move`, and drain's check before it stops anything, write no event saying a workload was placed.

`--dry-run` shows each such workload with action `move` and, below it, either `would go to <host>` (`move_to`
in `--json`) or `cannot be moved now: <reason>` (`move_error`), read without changing anything.

**The mark.** Host key `drain`. While it is there `create`, `start` and
`resume` refuse (3) that host: `compute host <host> is draining (host key
drain) ... Run hps-workload undrain <host>`. `stop`, `suspend`, `status`,
`console` and `destroy` are not placement and still work. There is no
scheduler: a definition names its compute host, so a draining host is refused,
never skipped.

**Node VMs.** A guest that is itself a cluster node or infrastructure is never
suspended: a VM one of whose recorded MACs is a registered host (a nested
node, the IPS's own host), or a `boot: network` VM. While one runs on the host
`drain` refuses (3), lists them and changes nothing. Stop them yourself, or
give `--include-nodes`: they are then stopped cleanly after every other guest,
whatever their class.

**A guest that cannot be handled.** When a `suspend`, `stop` or `move` fails (no room
for the state file, a node refusal, a definition that no longer loads, no host to move to) the
guest is reported and left where it was, and the rest are still handled. `drain`
then exits 5 and says the host is NOT ready for reboot, with what still runs.
Put the cause right and run `drain` again: it handles only what still runs.

**Records that cannot be read.** `drain` reads every workload record of the
cluster. One that cannot be read, has no `vms`, a VM with no host or an unknown
state, a running VM on a host the registry does not know, or a class that is
not 1 to 4 is a refusal (3) naming it, and nothing is changed: an unreadable
record is never taken as "nothing running".

**`--dry-run`** prints the plan and changes nothing: per guest its class,
action, memory and the estimated size of the state file (the guest's memory;
`vm-save` needs that much free on `<pool>/enc/state`).

**What undrain does.** It reverses exactly what `drain` did, from the record in
the host key: it resumes what `drain` suspended and starts what `drain`
stopped, nodes first (they were stopped last), then class 1 to 4. A guest that
was stopped or suspended before the drain, and one `drain` left running, are
not in the record and are not touched. A guest that is no longer as `drain`
left it (destroyed meanwhile, or in another state) is skipped with a note. A
workload `drain` moved is not brought back: its entry is dropped, the output says
`drain moved the workload to <host>, where it now runs`, and it counts as done (an entry
of `moved-stopped` says it is stopped there and how to start it). An entry whose workload is
no longer on the host (an operator moved it with `hps-workload move`) is nothing to do:
it is skipped with `the workload is no longer on <host>; it now runs on <other>`.
When every guest is back the key is removed and the host is placeable again. A
guest that cannot be brought back stays in the record, the mark stays, and
`undrain` exits 5; run it again. `undrain` of a host that is not drained says
so and exits 0.

| Outcome (`outcome` in `--json`) | Exit | Meaning |
| --- | --- | --- |
| `drained` | 0 | Every running guest handled; the host is marked and ready for reboot |
| `guests-left` | 5 | Some guests still run (`still_running`); marked, NOT ready for reboot |
| `nothing-to-do` | 0 | No guest was running; the host is marked and ready for reboot |
| `refused` | 3 | A node VM without `--include-nodes`, or a record that cannot be read; nothing changed |
| `undrained` | 0 | Everything `drain` did is reversed; the mark is cleared |
| `not-drained` | 0 | `undrain` of a host with no mark; nothing changed |
| `incomplete` | 5 | `undrain` could not bring back some guests (`failed`); the record keeps them |
| `plan` | 0 | `--dry-run` with something to do (`nothing-to-do`, 0, with nothing) |

`--json` also gives `host`, `mac`, `key` (`drain`), `guests` (per guest:
`workload`, `vm`, `class`, `action`, `node`, `memory_mib`,
`state_file_bytes_estimate`, `note`, `result`, `error`, and for a move `move_to`, `move_error`, `moved_to`), `idle`,
`still_running`, `not_started` (moved, not started) and `ready_for_reboot`. A host the registry does not know is not found (4).

**The record.** Host key `drain`: `{"state": "draining|drained|guests-left|undrain-incomplete",
"started_at": "...", "finished_at": "...", "by": "operator", "guests":
[{"workload": "...", "vm": "...", "class": 3, "action": "suspend", "node": 0,
"seq": 1, "result": "done", "at": "..."}]}`. `action` is `stop`, `suspend` or `move`
(with `moved_to`, the host the workload went to). `result` is `attempting` (written
before the node call), `done`, `left` (the action failed, with `error`) or `moved-stopped`
(a move that finished and a start that failed, with `moved_to` and `error`). An
entry still `attempting` belongs to a drain that died mid-call; the next
`drain` or `undrain` settles it from the workload record.

**Events.** Every drain and undrain, and each guest action, is one event line
(`docs/LOGGING.md`, `hps-log events`). What happens to the host is kind `node`
with the host as subject; what happens to one guest is kind `workload` with the
workload as subject. The text after the marker fields is:
`drain <host>: host marked not placeable (host key drain) by <operator>; N
guest(s) to handle` (notice, `started`), `drain <host>: suspend of
<workload>/<vm> (class 3) ok` (info, `done`), `drain <host>: ... failed; the
guest is left running: <reason>` (warning, `failed`), `drain <host>: N guest(s)
handled; ready for reboot` (notice, `done`), `drain <host>: NOT ready for
reboot, ...` (warning, `failed`: shows in `hps-log attention` until the
`undrain` that follows), `drain <host> refused: ...` (notice, `refused`),
`undrain <host>: resume of <workload>/<vm> (class 3) ok` (info, `done`),
`undrain <host>: mark cleared (host key drain removed); the host is placeable
again` (notice, `done`). The terminal output carries the text alone.

**Limits.** Migration is warm, not live: a migrated guest is off for the pause (the save, the stop and assembly of its mirrors and the restore), not for the
length of the reboot; a guest that is suspended, stopped or moved is off for the reboot. A suspended guest resumes on the same host only (its
state file is on that host's pool). `drain` acts on what the records say, not
on what the node reports: a guest running outside the records is not seen.

## Guests after a host restart

Owner ruling 2026-11-27: when a compute host returns after a restart, the IPS
starts the guests the workload records say are running on it. A node runs from
RAM, so after its restart every guest on it is shut off (a nested guest is no
longer even defined there) while the record still says `running`; `hps-workload
status` shows `recorded running ... node shut off`. Before this ruling nothing
started such a guest and each needed `hps-workload start <name>`.

```
hps-workload autostart <host> [--after-net-job <id>] [--after-job <id> [--on-storage-arrival]] [--dry-run] [--json]
```

`<host>` is a MAC or a registry hostname. The verb is the one code path: the
IPS runs it by itself after a pairing, and by hand it shows what it would do.

**When it runs by itself.** The pairing hook (`http/api/api.sh`, after
`ctrl_exec_pair_request` is approved) queues the job `workload-autostart
<mac>` for every host that pairs, whatever its `TYPE` (a storage host can carry a
workload VM; a host with no guest recorded running has nothing to start), behind the net
and storage jobs it already queues (the job runner takes one job at a time in its work lane,
oldest first). When the hook queued a `net-up` for the host (a NixOS host whose
`TYPE` has `SCH` or `TCH`), the job names it (`--after-net-job <id>`); when it
queued a `storage-up`, the job names that too (`--after-job <id>`). The verb
starts nothing unless each job it names finished with exit 0, and the runner
holds the autostart back until each of them has run, whatever the order of the
files. The net-up comes first because a guest's start needs the host's transit
address, which `hps-node net-up` sets (without it `net-vxlan-ensure` refuses the
start: "local address ... is not on this host"). A `net-up` or `storage-up` that
failed starts no guest (outcome `net-not-up` or `storage-not-up`, exit 1, a
warning event naming the job); a `storage-up` the hook could not queue queues no
autostart. A `net-up` the hook could not queue, or did not queue because it had
nothing to do for the host (not NixOS, or neither `SCH` nor `TCH`), leaves the
autostart with nothing to wait for on that side, as before. A host with no pool
of its own has no storage-up and nothing to wait for on that side. The
retry job below is not behind a net-up, and the autostart jobs it queues name only
the storage-up of the arriving storage host: they run on hosts that are already up.
The hook cannot tell a pairing that follows a boot from one that does not
(an agent that restarted); it does not need to: the verb starts only a guest
whose node state is not running, so a run that finds nothing to do is harmless.

**Retry on storage arrival.** Owner ruling 2026-11-29. A guest whose disk is a
mirror of two iSCSI legs, one on each storage host, is refused by `mirror-assemble`
while a leg is missing (exit 3, the `guest-not-running` issue is opened). It is never
started on one leg unasked, and autostart never passes `--peer-gone`. When the missing
storage host pairs later, the autostart queued for it covers only the guests hosted on
that storage host. So the pairing hook also queues, for a host that has a `storage-up`,
the job `workload-autostart-retry <mac> --after-job <id>` (the storage-up job). When
that storage-up has finished with exit 0, the verb `hps-workload autostart-retry <host>
--after-job <id> [--dry-run] [--json]` finds every other host that has a guest recorded
`running` whose definition has an iSCSI leg (`iqn`) on the arriving storage host, and
queues one `workload-autostart <mac> --after-job <id>` for each of them, once per host,
behind the same storage-up. A host that is not paired (no `ctrl_exec_paired_at`) is
skipped: its own pairing runs its autostart. So is a host that is booting: its
`last_boot_at` (written when it fetches its boot script) is newer than its
`ctrl_exec_paired_at`, so the pairing on record is from an earlier boot. The log line
reads "booting: paired before its latest boot; its own pairing runs autostart". Both keys
are epochs; a pairing in the same second as the boot counts as after it, and a host with
no `last_boot_at` (or one that is not an epoch) is retried when paired. The registry
cannot tell a powered-off host from a paired one (a power-off leaves `ctrl_exec_paired_at`
in place until the host's next boot script), so the autostart jobs queued by the retry
carry the flag `--on-storage-arrival` (`workload-autostart <mac> --after-job <id>
--on-storage-arrival`; the flag is accepted only there, and only with `--after-job`).
Such a run checks the host once, before its guests, with the runner's ping (the
dispatcher's ping of the agent; the exit status says whether it answers, no message is
read). A host that does not answer is skipped as a whole: no start attempt, no alert,
no `guest-not-running` issue, exit 0, and one info event "autostart <host>: not
answering; not retried on storage arrival: its own pairing runs autostart". Everything
else in such a run is the ordinary autostart: a guest that fails to start on an
answering host alerts and raises its issue, the mirror refusal stands, and a guest
recorded stopped stays stopped. The ordinary autostart after pairing has no such
check. A guest recorded stopped, suspended or in
any other state than `running` is not counted, and nothing is queued when the
storage-up failed. Each queued retry is one event line naming the storage host, the
host retried and the guests waiting. The retry is event-driven: no poll and no timer.
Autostart is idempotent: a guest the node says is running is left, and a guest
that starts closes its open `guest-not-running` issue (as does a guest seen running).

**What it starts.** Each guest recorded `running` on the host whose
`vm-status` is neither `running` nor `paused`: `shut off`, `crashed`, not
defined (exit 4), or no answer. The start is `hps-workload start <name> --vm
<vm>` itself (the readiness gate of a network-boot VM, the VXLAN links, the
mirror assembly, the re-define from the definition and the record of a guest
the host lost, `vm-start`, the record), so it has the same refusals and the same
records. A guest the node says is running is left (and its issue, below,
resolved); a paused guest is left to the healer (`docs/ISSUES.md` "A paused
guest").

**Order.** Guests that are cluster nodes (a recorded MAC that is a registered
host, or a `boot: network` VM) or provide storage first; then network providers
(a VM whose definition says `provides_network: true`: a router, a firewall that
other guests' traffic passes through); then class 1 to 4; inside a class by
workload name, inside a workload in its start order (`priority`, storage providers
first). The dry run says `node or storage provider` or `network provider` per
guest. `undrain` orders nodes, then class 1 to 4, with no network tier, and
`start` of a workload orders by `priority` and storage providers only: a router
that shares a workload with its clients needs a lower `priority` number there.
To mark an existing workload use `set` (below): `hps-workload set <name> --vm <vm>
--provides-network on` (`--vm` may be left out when the workload has one VM).
`set` changes it without a replace of the whole definition. Autostart reads the
definition at run time, so a router created before the flag existed is a network
provider as soon as `set` has written the flag; `set` keeps the record's copy in step.

The node's own stop order (`hps-shutdown-storage`) knows only the VM's
`priority` and `--provides-storage`; it has no network flag, so a router in a
workload of its own stops with the other priority 3 guests. Give a router
`priority` 1 to have the node stop it after them: `hps-workload set <name> --vm <vm>
--priority 1` (below).

Boot server
: A VM whose definition names a `boot_server` (`set --boot-server`, above) boots from another
  guest, not from this IPS: the nodes of a nested cluster boot from the inner IPS, itself a guest
  (`s1-ips`, registered on the lab as the container host `cnh-001`). Started before that IPS
  serves, such a node gets one PXE pass, fails and stays in the firmware shell for ever (lab
  2026-11-27: six nodes of `s1` after a restart of `sch-001`). So autostart starts every guest
  that has no `boot_server` first, in the tiers above (the boot servers are among them), and
  only then the guests that boot from another guest, grouped by boot server, each group after one
  wait for its boot server, the members of a group in the order above. The unrelated guests
  therefore never wait for a boot server. On the lab: the builder, `s1-ips`, the router,
  `demo-podman`, `odoo-clustertest`, then (wait for `s1-ips`) `s1-sch-001`, `s1-sch-002`,
  `s1-tch-001` to `s1-tch-004`. A boot server that itself names a boot server comes after the
  group that holds its own boot server (a chain); a chain that loops back is a cycle: those guests
  come last and are not started (an event and the issue say the chain loops). A dependent is
  started only when the boot server is READY, waited for up to the cluster key
  `boot_server_wait_seconds` (default 600, 0 to 3600, 0 looks once). The wait is made once per boot
  server per run, at the first dependent that needs starting, and its answer is kept for the
  rest. The bound counts from the moment the first dependent is reached (the boot server was
  started earlier, among the unrelated guests, so the time spent on them is not added on top of
  the bound: the readiness check is simply taken then, with the full bound still available).
  A boot server on another host, or one this run did not start, is looked at all the same
  (it may be up already, which costs no wait). A dependent the node says is running is left alone
  and costs no wait.

Ready
: "Ready" means the inner boot services would answer a booting node, not that the guest's
  process runs. The check, strongest first, and the line in the log names which was used.
  The node script `cnh-ips-status` (`docs/CONTAINER-HOST.md`), run through ctrl-exec on the registered
  host the boot server is, says `IPS ready`: `hps-ips.service` is active, UDP 67 and 69 are bound on
  the inner address and the HTTP boot path answers 200 with a body there. When the node cannot
  say (its image predates the script and ctrl-exec still answers, or the boot server is a
  plain VM that is not a registered host) the check falls back to the guest running for
  `boot_server_settle_seconds` (default 90, 0 to 600) since the record's `started_at`: this proves
  the guest is up and, for a host, that pairing answers; it does not prove dnsmasq serves. A node
  that does not answer ctrl-exec at all, or a guest the node does not report running, is not
  ready. A boot server the records cannot find (a wrong name, a workload not created, several VMs
  and no `workload/vm`) is not waited for: it fails at once.

Timeout
: When the bound passes the dependents are not started (starting them is known to be useless). For each, a
  warning event (`autostart <host>: <workload>/<vm> not started: its boot server ... did not
  become ready`) is logged and the issue `guest-not-running` is opened with a detail naming the
  boot server and what the last look found; the unrelated guests go on, and the exit status is
  that of a failed guest (1, `autostart INCOMPLETE`). The issue resolves when the guest is
  started, by a later run or by hand. `--dry-run` shows the order and, under each dependent, the
  boot server it would wait for.

`hps-workload start` of a VM with a `boot_server` makes the same wait (the same two keys, the same
check) instead of the check of this IPS's own boot services, and refuses (exit 3) naming the boot
server when it is not ready; `--no-boot-wait` skips it. When it starts a whole workload, a boot server
that is a VM of that same workload is not waited for: the start order brings it up first.

**What it never starts.** A guest recorded `stopped`, `suspended` or in any state
but `running` (each is logged as left as it is); anything on a host carrying the
host key `drain` (`undrain` owns those guests; `start` refuses that host too);
anything when the cluster key `workload_autostart` is `off`. The drain mark and
the record are read again before every guest, so a drain started, or a guest
stopped, while autostart runs is respected.

**The boot-mode move.** `hps-onboard boot-mode` takes effect at the host's next
boot (`docs/STARTER.md`); its runsheet is `drain`, `hps-node power-off`, the
move, `hps-bmc on`, `undrain`. The host pairs again in the middle, while it still
carries the `drain` mark and its guests are recorded `stopped` or `suspended`:
autostart finds the mark and starts nothing, so it cannot race the ordered
starts of `undrain`. The only window is an `undrain` that clears the mark while an
autostart job is queued: by then `undrain` has started every guest it handled
(the mark is removed last) and the autostart finds them running. A boot-mode move
without a drain, on a host whose guests are recorded `running`, is a restart like
any other: the guests are started when the host pairs.

The host may also be powered off with its guests left running: the node's
shutdown unit stops them in order, and they come back by autostart after the
host has paired and its storage is up, because they stay recorded `running`.
This was run on the physical DL360 on 28 November 2026 in both directions of
image: power-off on the pinned image with eleven guests took 137 s, power-off on
the starter with eleven guests took 103 s, and autostart started 11 of 11 both
times. The runsheet above stays the conservative procedure.

**The cluster key.** `workload_autostart` is `on` (the default) or `off`
(`docs/CLUSTER-CONFIG.md`). A value that is neither is logged (a warning event,
kind `workload`, subject `autostart`, state `bad-setting`) and `on` is used. It
is read at each run. With `off` nothing is started, but a guest recorded running
and found shut off is still reported (below).

**A guest that cannot be started.** One guest failing does not stop the rest. It
opens an issue (`docs/ISSUES.md` "A guest that is not running": kind
`guest-not-running`, warning, key workload and VM) naming the workload, the VM,
the host and the failure. The issue resolves when the guest is started by a later
run or by hand, or is seen running (the `vms` sample of its host, or `vm-status`).
Exit 1 and `autostart INCOMPLETE: not started: <workload>/<vm>`.

**By hand.** `--dry-run` prints the guests it would check, in order, what is left
as it is and any record it could not read, and sends nothing (not even a
`vm-status`); with `workload_autostart` off it still shows the order and says a
real run starts nothing. A real run by hand honours the key and the drain mark
like the job. `--json` gives `{op, host, mac, dry_run, mode, outcome, exit,
guests, idle, problems, warnings}`; `guests` carry `workload`, `vm`, `class`,
`node`, `provides_storage`, and after a run `result` (`started`, `skipped`,
`failed`), `reason` or `error` and `node_state`. A record that cannot be read
(`problems`) is reported (a warning event, state `unreadable`) and its guests are
not started; the rest of the host is still handled.

| Outcome | Exit | Meaning |
| --- | --- | --- |
| `started` | 0 | Every guest recorded running was handled (started, or skipped because it runs) |
| `nothing-to-do` | 0 | No guest is recorded running on the host |
| `off` | 0 | `workload_autostart` is `off` |
| `draining` | 0 | The host carries the host key `drain` |
| `plan` | 0 | `--dry-run` with guests to check |
| `failed` | 1 | A guest could not be started (its issue is open) |
| `storage-not-up` | 1 | `--after-job` names a storage-up that did not finish with exit 0 |
| `net-not-up` | 1 | `--after-net-job` names a net-up that did not finish with exit 0 (checked before the storage-up) |

Event lines (kind `workload`, subject `<workload>/<vm>`, `docs/LOGGING.md`):
`autostart <host>: <workload>/<vm> is recorded running but the node says '<state>';
starting it` (notice, `requested`), `... started` (notice, `started`), `...
skipped: <why>` and `... left as it is: recorded <state>` (info, `done`), `...
start of <workload>/<vm> failed: <reason>` (warning, `failed`); for the host
(subject `<host>`) `autostart <host>: nothing started: <why>` (warning, `failed`),
`... the host carries the host key drain` (notice, `done`), and the summary.

**Not verified.** The pairing hook, the job and the verb are proved against
fixtures and a shim; the lab has not seen a real host restart through them.

## Resource limits

Owner, 2026-11-12: "can we set some limits inside the vm's so that they dont
interfere with the base and neighbours. these can be declared in the config.
vm host must be protected primarily so it has enough resource to manage the
raid, on storage so they can run the zfs, and on vm host so it can manage its
vm's." (Lab: a builder VM compiling a NixOS image drove the nested storage
VMs to LOAD CRITICAL and the DL360 to 7-9 % memory available.)

Two layers, both on by default:

1. **The host first** (every node, at boot; `docs/CLUSTER-CONFIG.md` "Host
   reserve"). `host-reserve-apply` keeps the first `host_reserve_cpus`
   logical CPUs and `host_reserve_mem_mib` of RAM for the host and, on a
   storage host (the node's registry `TYPE` contains `SCH`; the image's
   roles only when the host has no `TYPE`), caps the ZFS ARC at
   `zfs_arc_max_pct` of RAM. Every libvirt
   guest lives in `machine.slice`, which gets the other CPUs
   (`AllowedCPUs`), `CPUWeight=50` and `IOWeight=50` (the host's
   `system.slice` keeps 100) and `MemoryMax` = RAM - host reserve - ARC cap.
   md resync, ZFS, iscsid, libvirtd, ctrl-exec and rsyslog always have
   their CPUs and memory; the guests share the rest.
2. **Per VM** (the definition fields above). Every VM gets a CPU weight in
   proportion to its vCPUs and a memory hard limit a little above its RAM,
   so one guest cannot take the others' share. A noisy guest (an image
   builder, a batch job) is capped further by hand.

`vm-start` refuses (3) to start a guest whose memory, with the memory of the
guests already running on the host, is over `machine.slice`'s memory limit:
the slice's OOM killer would otherwise kill a running guest. The check is at
start, not at create, because a defined but stopped guest holds no memory;
the way to fit more guests is a smaller `host_reserve_mem_mib` or a bigger
host, never an override.

A builder, capped (half a host CPU per vCPU, a quarter of the default weight,
its disk at 200 MiB/s and 2000 IOPS):

```json
{"name": "bld-001", "memory_mib": 8192, "vcpus": 4, "image": "debian-13-generic-amd64",
 "nets": ["mgmt"], "priority": 5,
 "cpu_max_pct": 50, "cpu_weight": 100,
 "disks": [{"name": "work", "size": "200G", "legs": [{"host": "$NODE", "pool": "$POOL"}],
            "iops_max": 2000, "mbps_max": 200}]}
```

What each lever does, and what it does not:

- `cpu_max_pct` is a hard cap (CFS bandwidth): the guest never gets more,
  even on an idle host. `cpu_weight` only matters when the CPUs are
  contended. The host's reserved CPUs are outside the guests' cpuset either
  way.
- `mem_hard_limit_mib` too low kills the guest when QEMU grows (libvirt
  warns of this); the default leaves 256 MiB plus 1/16 of the RAM.
- `iops_max` / `mbps_max` are enforced by QEMU itself and work on any disk.
  `io_weight` and the slice's `IOWeight` are cgroup weights: the kernel
  applies them only on a device whose scheduler is BFQ or with io.cost
  configured, and the I/O of a zvol is issued by ZFS's own threads, not by
  the guest. Treat them as best effort; throttle with `iops_max` /
  `mbps_max`.
- A limit is part of the vm-define arguments `create` records: changing it
  on a created workload makes a later re-define refuse (the definition no
  longer matches the record). Destroy and create to change it.

`hps-node resources <host>` shows what a host applied and holds (node
script `host-resources`, read-only). It then prints, computed on the IPS from the
workload records placed on that host (running or not), one line:

```
COMMITTED vcpus=<n> mem_mib=<n> guests=<n> free_mem_mib=<n> running_guests=<n> running_mem_mib=<n>
```

the sums of the recorded `--vcpus` and `--memory` of every defined guest on
the host, and `guest_mem_max_mib` (the `RESERVE` line) less the committed
memory (`-` when the node reported none; negative when over-committed). A VM
sized to `free_mem_mib` is accepted by `vm-start` when the others are not
started beyond their own sizes; `running_mem_mib` is the part held by guests the
records say are running.

### The write caps come from discovery

Owner ruling 2026-11-13 (IPS-34 items 18 and 18a): the caps are never fixed
numbers, "so we don't set the live systems too low". Each storage host
measures what its pool can take (`hps-storage create`, or `hps-storage <host>
measure` on a host that has a pool; `docs/CLUSTER-CONFIG.md` "I/O budget",
host keys `storage_pool_write_mbps` and the others in `docs/REGISTRY-KEYS.md`),
and two cluster keys hold fractions of that figure:

- **The image write of a create** (`vm-image-write`) is paced to
  `image_write_fraction` (default 0.5) of the lowest `storage_pool_write_mbps`
  among the hosts of the boot disk's legs. The IPS works the figure out
  (the VM's compute host does not know its storage hosts' figures) and passes
  it as `vm-image-write --mbps-max N`; the run log says `image write of <vm>
  paced to N MiB/s: <fraction> x <figure> of <host>`. A disk none of whose
  leg hosts has a measurement is written unpaced, and the log says so
  (`image write of <vm> is not paced: ...`).
- **A tenant disk's `mbps_max`**: when `hps-workload define` finds a disk with
  no `mbps_max` it writes one into the stored definition, `tenant_write_fraction`
  (default 0.25) of the same lowest figure, whole MiB/s, at least 1, and a
  text `mbps_max_derived` naming the source (fraction, figure, host, date of
  the measurement). `define` (and `--dry-run`) prints the figure and its source
  per disk; `show-definition` shows both in the stored JSON. An `mbps_max` in
  the definition always wins and is never changed. A definition that holds an
  `mbps_max_derived` (it was derived earlier) is derived again at the next
  `define --replace`; when no leg host has a measurement any more the earlier
  figure is kept, not dropped. Do not write `mbps_max_derived` yourself: it
  is refused without an `mbps_max`.

A disk's `mbps_max` is part of the `vm-define` arguments `create` records, so
the derived figure is what a create uses; a definition defined before any
measurement exists has no cap until it is replaced with `define --replace`
(after a destroy) once the hosts are measured, or with `hps-workload set <name>
--disk-mbps derived` for a disk of an existing workload (see "Changing a disk's
throughput limit"). `iops_max` is not derived.

The pool write figure is measured with random data, flushed before the clock
stops (`storage_pool_write_method` `random-fsync`). A host measured before
28 November 2026 holds a higher figure, made without the flush; measured again
it shows a lower one. Limits already stored in a definition do not change.
Limits derived for workloads defined afterwards follow the figure held at that
time.

`hps-node resources <host>` prints the host's figures as an `IOBUDGET` line;
`hps-storage <host> status` prints them in full.


## Stop order on a node

A compute host stops its guests when it powers off or reboots, however that
was asked for (`hps-node <host> power-off` / `node-poweroff`, `systemctl
reboot`, the power button): `hps-shutdown-storage.service` runs
`hps-shutdown-storage`, which stops the guests group by group before
the mirrors, the iSCSI exports and sessions, and the pools. The order:

1. priority 5 first, 1 last (the reverse of `start`);
2. at one priority, the storage consumers before the storage providers;
3. otherwise the order `virsh list` gives.

Guests of the same priority and the same storage role form a group. The members of a
group are stopped at the same time (every `vm-stop` is started, then all are waited
for) and the next group starts only when every member of the group before has stopped, so
the order above holds between groups and a group takes as long as its slowest guest, not
the sum (a clean stop for up to 60 s, then forced; 120 s at most per guest). A stop that
fails is reported as a fault of its own (`FAULT: guest <vm> did not stop`) and neither hides
another's nor ends the sequence. The mirrors, targets, sessions and pools follow only when
every guest has stopped. This reaches a host with a new node image (it is node code);
until then a host stops its guests one after the other.

`hps-node power-off` waits for the host to read off before it forces the power off. That
wait follows the machines: `power_off_wait_seconds` (120) plus `power_off_guest_stop_seconds`
(120) per group of the machines the workload records say are running on the host, at most
`power_off_wait_max_seconds` (1800). A base host with two storage hosts (priority 1,
providers) and three compute hosts (priority 3, one of them 2) has five machines in three
groups: 120 + 3 x 120 = 480 s. The boot server side takes effect at once; it needs no
new node image. The node's own unit limit (`TimeoutStopSec`) is 1800 s, room for 10 groups
of 120 s and 600 s for the storage steps.

A storage provider is a VM that serves storage to other guests: a `boot:
network` VM with disks (a nested SCH, or a nested IPS). Everything else
consumes: a `boot: disk` VM whose disks are md mirrors over iSCSI legs, and a
diskless nested node (a nested TCH, whose storage is the nested SCHs').
Stopping a provider first takes the legs from under its consumers' mirrors
(2026-11-12: s1's SCH VMs stopped before its TCH VMs, and the probes' mirrors
lost both legs).

`start` passes the order to the node: `vm-start <vm> --priority <n>
[--provides-storage]`, which `vm-start` records in `/run/hps/guests/<vm>`
(`<priority> <0|1>`, tmpfs: the node runs from RAM) once the guest runs. A
guest started any other way has no record and counts as priority 3, a
consumer. A guest started before this change gets its record at its next
`start`.

The rule works within one compute host. Across hosts (a nested TCH on one
host using a nested SCH on another) the order of the hosts' own shutdowns is
the operator's: power the consumers' hosts off first.

## Losing a leg: an outage, not a stall

Owner ruling 2026-11-12: a storage host that does not answer for 15 seconds
is an outage of that leg. Guests (and the applications in them) handle a
failed or degraded disk; they do not handle I/O that blocks for minutes.
open-iscsi's default queues I/O for 120 s (`replacement_timeout`) before md
sees an error, so a lost leg stalled every guest on it for about two minutes.

Initiator timeouts
:   Before each leg login `leg-resolve` writes four values into the node
    record (`iscsiadm -m node -T <iqn> -p <portal> -o update -n <key> -v
    <value>`; the constants `ISCSI_TIMEOUTS` at the top of the script):
    `node.session.timeo.replacement_timeout=15`,
    `node.conn[0].timeo.noop_out_interval=5`,
    `node.conn[0].timeo.noop_out_timeout=5`,
    `node.conn[0].timeo.login_timeout=15`. A dead connection is noticed by
    the NOP-Out ping within about 10 s, and I/O fails up to md 15 s later.
    The compute profile appends the same four lines to `iscsid.conf`
    (`services.openiscsi.extraConfig`), so every record discovery creates
    starts with them. `iscsi-login-test` logs in through `leg-resolve` and
    gets the same values.

md failfast
:   `mirror-create` puts both legs in with `--failfast` (kept in the 1.2
    superblock); `mirror-assemble` sets it on every member after assembly
    through sysfs (`echo failfast > /sys/block/<mdX>/md/dev-<member>/state`;
    `mdadm --assemble` has no per-device flag), which also covers mirrors made
    before this change; `mirror-rejoin` re-adds with `--re-add --failfast`.
    With failfast md fails a leg on its first I/O error instead of retrying.
    md never fails the last working leg. `--write-mostly` on the remote leg is
    unchanged.

Logout on stop
:   `mirror-stop`, after `mdadm --stop` (or when the mirror is not assembled),
    logs out each `iscsi:` leg in the sidecar and deletes its node record
    (`--logout`, then `-o delete`; exit 21, nothing there, is fine). A local
    leg is untouched. A logout that fails keeps the sidecar and exits 1, so a
    second `mirror-stop` retries it. `mirror-detach-leg` logs out the leg it
    detached the same way; `mirror-rejoin` logs it in again through
    `leg-resolve`. Before this, a destroyed workload's initiator retried its
    targets forever (each storage host logged about 70 "iSCSI Login
    negotiation failed" / "Unable to locate Target IQN" lines).

Issue markers
:   The mdadm monitor's `PROGRAM` is `hps-md-event` (`/etc/hps/hps-md-event`
    on compute nodes; not a ctrl-exec script, only mdadm runs it). It writes
    one syslog line with tag `hps-issue`, which the node forwards to the IPS
    (`docs/LOGGING.md`):

        HPS-ISSUE open kind=mirror-leg host=<host> mirror=<name> component=<dev> event=<Event> [leg=<iqn>@<portal>]
        HPS-ISSUE resolve kind=mirror-leg host=<host> mirror=<name> event=<Event>

    `open` on `Fail`, `FailSpare` and `DegradedArray` (`component=-` when
    mdadm names no device, as for `DegradedArray`); `leg=` when the component
    is the disk of an iSCSI session (`iscsiadm -m session -P3`), left out
    otherwise. `resolve` on `RebuildFinished`, `RecoveryFinished` or
    `SpareActive` when `/sys/block/<mdX>/md/degraded` reads 0. `<host>` is
    the short hostname, `<name>` the mirror (`/dev/md/<name>`). Other events
    get no marker; mdadm logs them itself.

## Registry

Cluster key `workload_<name>`:

```json
{"state": "created", "class": 3, "tenant": "acme" /* only when the workload has one */, "created_at": "...", "by": "operator",
 "vms": {"$VM": {"host": "$NODE", "state": "defined",
                 "disks": {"root": {"md": "/dev/md/$VM-root", "legs": ["local:...", "iscsi:..."]}},
                 "last_owner": "$NODE", "started_at": "...",
                 "seed_sha256": "<hex, only for a VM with a seed>",
                 "seed_keys": 1, "seed_ntp": ["192.0.2.1"]}}}   // seed_sha256 covers the seed with access.ssh_keys merged (absent in older records: the stored seed); seed_ntp: the time servers of a seed create composed (absent: it names none)
```

After `destroy`, cluster key `workload_<name>_destroyed` is
`{"at": "...", "by": "operator", "forgotten": false}`; the next `create` removes it.
Host key `drain` ("Drain and undrain"): present while the host is drained.
All registry keys, with their types: `docs/REGISTRY-KEYS.md`.

A `boot: network` VM has `"disks": {}` and `"macs": ["$MAC", ...]`, the MACs
`vm-define` reported (`VM $VM defined mac=$MAC`, one per NIC), which are the
identity the IPS sees when the VM netboots. A `boot: disk` VM gets `macs` from
`vm-status` at its first `start` (or its first re-define). Every VM created
since the re-define landed also has `"define": [...]`, the `vm-define`
arguments `create` used, against which a re-define checks the definition.
A moved VM also has `moved_from` and `moved_at` (the last move; `last_owner` is the host that last started it). A move that
stopped part way leaves `"move_pending": {"from": ..., "to": ..., "at": ..., "by": ...}` on the workload record ("Move a stopped workload").

States. VM: `creating`, `defined`, `running`, `stopped`, `suspended` (with `state_file`, `saved_at`, `size_bytes`). Workload: `creating`
(an unfinished create; carries `done`, the finished step keys), `created`,
`running`, `stopped`, `suspended`, or `partial` when the VMs differ. `start` and `stop` refuse (3) a workload still `creating` (finish it with `create --resume`, or remove it with `destroy`); a workload with no record
is not found (4).

## Authorisation

Authorisation is ctrl-exec's alone (ADR 0007, owner ruling 2026-11-11): who may
run `hps-workload` is decided there. An operator reaches it through the
`ips-admin` allowlist and the operator API's auth hook (`docs/OPERATOR.md`), or
runs it as root on the IPS. A tenant credential reaches only `hps-tenant` and `hps-tenant-define`,
which call `hps-workload` for the workloads that carry its tenant label
(`docs/TENANTS.md`).

## A guest paused by a disk error

`vm_disk_error_policy` `stop` (the default) makes libvirt pause a guest whose disk I/O fails, instead of giving it EIO that would remount its filesystem read-only. A paused guest is down until something resumes it. `hps-monitor` shows it (`check_vms` is WARNING, `paused=<n>`), the register opens a `guest-paused` issue per guest and the healer resumes it with the node script `vm-resume` once its disks are healthy (`docs/ISSUES.md`). By hand: `hps-workload resume-paused <name> [--vm <vm>] [--any-reason]`. `hps-workload status` shows `node paused (ioerror)` and `pause_reason` in `--json`. Stopping a paused guest: `vm-stop` refuses without `--force`; resume it first for a clean stop. Event lines: kind `workload`, subject `<workload>/<vm>`, states `paused` and `resumed` (`docs/LOGGING.md`).

## Exit codes and logging

`0` ok, `1` failed (a node call failed), `2` usage, `3` refused (definition,
policy, node refusal, existing workload), `4` not found (definition, record, VM,
host). `drain` and `undrain` add `5` guests left (still running after `drain`,
not brought back by `undrain`). `drain` of a host with no running guest exits `0`:
the host is marked and ready, and `--json` `outcome` says `nothing-to-do`.
Every node call, its exit status and every refusal is logged to stderr and, via
`logger -t hps -p local0.<level>`, to syslog (`HPS_WORKLOAD_NO_SYSLOG=1` turns
syslog off). No log line carries a key, secret or signature.

## Jobs

The root job runner (`hps-jobs`, ADR 0006) accepts `workload-create <name>
[--resume]`, `workload-start|stop|status <name> [--vm $VM]` and `workload-autostart $MAC [--after-net-job <id>] [--after-job <id> [--on-storage-arrival]]`
(the pairing hook's, "Guests after a host restart"). Destroy is not a
job kind (owner ruling 2026-11-11, ADR 0007): run `hps-workload destroy` as root
on the IPS or through the operator API. `workload-status` runs `hps-workload status <name> --json`.
Environment: `HPS_WORKLOAD_CMD` (default `bin/hps-workload`), `HPS_RUN_CMD`
(`hps-run.sh`), `HPS_RESOURCES` (default `$HPS_BASE/hps-resources`).

## Not verified here

The disk held in memory ("A disk held in memory") has run only against shims and fake `/run`, `/proc/meminfo`, `/proc/swaps` and mountinfo. That an unlinked file on the tmpfs of `/run` frees its memory when QEMU ends, that libvirt gives `disk.img` to `qemu-libvirtd` and QEMU opens it through the 0711 directories on a real node, that writeback caching with I/O threads and discard `unmap` behaves on a tmpfs file, the speed of such a disk, and that a nested storage host builds and keeps a pool on one for the length of a test, are the lab's to prove.

The unit tests of this page do not run against libvirt, mdadm, ZFS or ctrl-exec;
they use a recording runner or a shim `hps-run`. The real runs are the lab's.
`drain` and `undrain` have not run against a host: their guest actions are the
`stop`, `suspend`, `start` and `resume` above.

The card MTU (`<mtu size=/>`, "Network cards and MTU") has run only against shims: that libvirt sets the tap to it, that a Linux
guest and an OpenWrt guest on virtio-net take the offered value as their own MTU, and that a bulk transfer between two guests on a
segment then completes with no setting made in either guest, are the lab's to prove.
