# HPS and tenants

The reference for the line between HPS and the tenants that use it: what each
side is, what HPS offers, what is built and how the scoped control works.
Contract version 1.

## The split

HPS provisions hosts and gives them management. The hosts are metal, and
sometimes nested. On those hosts HPS provides highly available virtual machines,
the networks between them and the control over them. That is the whole of HPS.

A tenant runs applications. A tenant consumes what HPS provides and decides for
itself what runs inside. A tenant's applications may run on HPS virtual
machines, on metal, or on virtual machines that HPS knows nothing about.

The cut between the two is clean. HPS never looks inside a guest. A tenant never
touches a host, the registry or the boot server. Everything that crosses the line
crosses through the HPS operator API (`docs/OPERATOR.md`).

## Terms

HPS
: The platform that provisions hosts and provides virtual machines, networks,
  capacity and control.

Workload
: A virtual machine, or a set of them, that HPS provisions (`hps-workload`,
  `docs/WORKLOADS.md`).

Tenant
: The consumer of HPS. A tenant holds an allocation, owns workloads and runs
  applications on them. In HPS a tenant is a name.

Application
: What a tenant runs, such as Odoo or Hestia. HPS has no knowledge of
  applications.

Segment
: A network that connects a tenant's machines. On HPS a segment is a VXLAN
  network carried over the HPS transit VLAN.

Allocation
: The share of the cluster a tenant may use.

## The contract

HPS offers a tenant four things.

| Offer | What the tenant gets | What stays with HPS |
| --- | --- | --- |
| Virtual machine | A machine of a stated size, image, disks and availability level, with its lifecycle: define, create, start, stop, destroy | Placement on hosts, disk mirroring, restart after a host failure, start order |
| Segment | A named network. A machine joins it by name and sees an ordinary network card | The VXLAN itself, its number, its endpoints on the hosts, the transit VLAN beneath it |
| Allocation | A stated amount of processor, memory, disk and disk throughput | Knowledge of the cluster's total capacity and of what remains to be provisioned |
| Scoped control | Power and lifecycle actions on the tenant's own machines | Every action on a host, on another tenant's machine and on the cluster |

Capacity
: HPS is responsible for knowing its overall capacity and what can still be
  provisioned. A request that exceeds the tenant's allocation, or what the
  cluster has left, is refused when the machine is defined. The allocation is held to first: a definition it cannot hold is refused with the tenant's own
  figures (the limit, what is in use and what is asked, for memory, vCPUs and disk) and nothing of a host; only a definition the allocation holds and no host can
  take is refused as `no room for the machine now`.

Usage inside an allocation
: A tenant sets its own usage limits within what it has been given. HPS enforces
  the allocation and takes no view on how the tenant divides it.

Control planes
: The HPS control plane and a tenant's control plane may be linked. The link is
  the operator API with a credential bound to the tenant.

The crossover
: A tenant's application may need to restart the machine it runs on. That is an
  action on HPS from inside a tenant. It is allowed through the scoped
  credential: the tenant may act on its own machines and on nothing else.

Containers
: HPS provides virtual machines. A tenant that runs containers runs them inside a
  machine HPS provides. HPS manages no tenant containers.

## What is built

| Part of the contract | State |
| --- | --- |
| Virtual machines | Built: define, create, start, stop, destroy, mirrored disks, through `hps-workload` and the operator API |
| Segments | Built: a network of kind `vxlan` over the transit VLAN is made on every transit host, and a machine joins it by name. The operator makes and removes one with `hps-segment`, a tenant with `hps-tenant <tenant> segment`, within the `segments` figure of its allocation ("Segments") |
| Disk throughput limit per machine | Built: a write fraction per tenant disk and a limit per disk |
| The owner label | Built: the `tenant` key of a workload, `hps-workload set --tenant` |
| The tenant credential | Built: `hps-operator issue <name> --tenant <t>`, the third field of `hps-operators`, the hook rule; and remotely, by a full operator, `hps-tenant-login-issue`, `hps-tenant-admin login-list` and `login-revoke` |
| `hps-tenant` verbs | Built: `list`, `status`, `start`, `stop`, `restart`, `create`, `destroy`, `show-definition` on the tenant's own workloads, `define` (the definition as the run's input, through `hps-tenant-define`) `labels` (the labels the allocation lets the tenant ask for), `console` (the serial console text of an own machine), `rename` (a stopped workload under another name, its disks, MACs and address kept; `docs/WORKLOADS.md` "Renaming a workload"), `volumes` (the tenant's own volumes, no host), `snapshot`, `snapshots`, `snapshot-delete` and `put-back` (snapshots of the disks of the tenant's own stopped machines; `docs/WORKLOADS.md` "Snapshots of a stopped machine's disk") and `images` (the names and sizes of the images a definition may name) |
| Allocation per tenant | Built: `hps-tenant-admin set|show|list|unset`, the cluster key `tenant_allocation_<tenant>`, held at `define` and at `set --tenant` |
| Cluster capacity report | Built: `hps-workload capacity [--json]`, per compute host, per storage pool and per tenant |
| Define, create and destroy for a tenant | Built: the definition is held to an allow list and to the allocation; the disks are placed by HPS on the disk hosts the allocation names: two copies (a local leg on a disk host that is the compute host, a remote leg on any other) or one when the operator chose single copy |
| The remote legs of a mirrored disk | Built: `create` makes the zvol on each remote disk host and exports it to the compute host, `destroy` removes both; no operator step |
| Segment verbs | Built: `hps-segment create|remove|list|show` for the operator, `hps-tenant <tenant> segment create|remove|list` for a tenant. HPS supplies the bare network; addresses, DHCP and every other network service on it are the tenant's |
| Placement across hosts | Built: an allocation may name several compute hosts, and HPS chooses the host of each machine at the tenant's define (the host with the fewest of the tenant's machines, then the most free memory, then the name), keeping apart from the workloads the definition names in `apart_from`. The choice is made at define; only the operator moves a stopped machine afterwards, with `hps-workload move` ("Placement") |
| Labels on hosts | Built: a host carries labels, derived from its audit (`gpu=<model>`, one for each model of display-class device of a GPU vendor) and set by the operator (`hps-onboard label-add`). An allocation lists the labels its tenant may ask for (`--label`), a definition names the labels it needs (`needs`), and placement picks only hosts that carry them ("Labels") |

## The owner label

A workload records the tenant it belongs to. The label is a name matching
`^[a-z][a-z0-9-]{0,31}$`. It carries no key and no encryption. A workload without
the label belongs to no tenant, and no tenant credential reaches it.

The label is the optional top-level `tenant` key of the definition, validated by
`define`, and is copied into the workload's record at `create`. Reads (`list`,
`status`, `hps-tenant`) use the record. `hps-workload set <name> --tenant <t>`
writes both the stored definition and the record; `--tenant ''` removes the
label. Both are operator acts (`docs/WORKLOADS.md`, "The tenant label"). A record
whose label is not a valid name reads as no tenant.

## The tenant credential

```
hps-operator issue <name> --tenant <t>
```

The credential is a random token like any operator credential (`docs/OPERATOR.md`).
The tenant is kept with the digest in the keysafe record and is not secret; the
credential file printed at `issue` has a `tenant = <t>` line. The hook's
`hps-operators` file has one line per credential: two fields (`<name> <sha256>`)
for a full operator, three (`<name> <sha256> <tenant>`) for a tenant credential.
`hps-operator list` shows the tenant, and `hps-operator export` rebuilds the
third field from the keysafe.

### Logins for a tenant, through the operator API

`hps-operator` runs only as root on the IPS, and is deliberately not an `ips-admin`
script: no operator can mint another full operator remotely. A tenant login can
be issued remotely, because it can do less: a FULL operator (a tenant login cannot)
issues, lists and revokes logins bound to a tenant, through `hps-op`:

```
hps-op --cred ops.cred hps-tenant-login-issue <tenant> <name> > <name>.cred   # chmod 0600
hps-op --cred ops.cred hps-tenant-admin login-list [<tenant>] [--json]
hps-op --cred ops.cred hps-tenant-admin login-revoke <tenant> <name>
```

The verbs are `login-issue`, `login-list` and `login-revoke` of `hps-tenant-admin`
(the allocation tool: its verbs `set`, `show`, `list`, `unset` already name the
tenant first; `login-` keeps them apart from `list`, which lists allocations).
They call `HPS::Operator`, the code `hps-operator` uses, through `HPS::TenantLogin`,
which only adds the fences:

- A login is always bound to a tenant: the tenant is the first argument and must be a
  tenant name. No spelling of an argument (empty, `-`, `none`, an option) issues a login
  without one, and `login-issue` takes no option.
- The tenant must have an allocation (`hps-tenant-admin set`), so a login is never
  issued for a tenant the operator has not set up: without one a tenant cannot define
  anything through its login. `login-revoke` and `login-list` need none, so a login
  outlives `unset` only until it is revoked.
- `login-list` shows tenant-bound logins only (name, tenant, issue time and who issued it);
  never a full operator's, a digest or a token.
- `login-revoke <tenant> <name>` removes the login only when it is bound to exactly
  `<tenant>`. An unknown name, a full operator's name and another tenant's login give
  the same answer (`No login <name> for tenant <tenant>`, exit 4); nothing is
  revoked.
- The printed login is secret. Issuing is a script of its own, `hps-tenant-login-issue`
  (it takes exactly the tenant and the name, no option), which the IPS's agent
  allowlists `output=confidential` (docs/OPERATOR.md): ctrl-exec returns the file to the
  caller and stores and logs none of it, and `ips-admin-exec` and HPS's own log lines
  carry the tool and its arguments only. The plain `hps-tenant-admin` wrapper refuses
  `login-issue`, whatever stands before it. Run the issue synchronously (`hps-op` does).
- Who issued and who revoked is recorded: in the event line (`HPS-EVENT pri=notice
  kind=auth subject=<tenant> state=done login <name> issued for tenant <tenant> by
  <operator>`) and, for an issue, in the stored record (`by`). The name comes from
  ctrl-exec 0.14.9 (`ENVEXEC_CALLER_NAME`); it is a record, never an authorisation.
- A tenant login is denied both scripts by the auth hook (it may run `hps-tenant` and
  `hps-tenant-define` only), and so cannot mint or revoke any login.

On the IPS itself `hps-tenant-admin login-issue <tenant> <name>` runs as root and
prints the same file.

## The scoped call

The auth hook is the only place that knows which credential is calling; a script
the agent runs learns nothing about its caller. The scope therefore has two
halves.

1. The hook binds the caller to its tenant. A tenant credential may pass the API's
   pre-route check, ping the IPS's own agent, and run two scripts, `hps-tenant` and
   `hps-tenant-define`, on that agent, and only when the first element of
   `ENVEXEC_ARGS_JSON`, decoded as JSON, equals its tenant exactly and every element
   is a string. Anything else is denied with code 3 and a `DENY` line naming
   operator and tenant. `hps-tenant-admin` (the allocation) and every other script
   are denied.
2. `hps-tenant` authorises each workload by its label.

```
hps-tenant <tenant> list [--json]   (the machines, and the tenant's stored definitions with no machine, state `defined`)
hps-tenant <tenant> status <workload> [--json]
hps-tenant <tenant> start <workload> [--json]
hps-tenant <tenant> stop <workload> [--force] [--json]
hps-tenant <tenant> restart <workload> [--force] [--json]
hps-tenant <tenant> create <workload> [--json]
hps-tenant <tenant> destroy <workload> [--forget] [--json]
hps-tenant <tenant> show-definition <workload>
hps-tenant <tenant> define <workload> [--replace] [--dry-run] [--json]   (the definition on stdin)
hps-tenant <tenant> console <workload> [--vm NAME] [--lines N] [--json]
hps-tenant <tenant> images [--json]
```

Through the operator API: `hps-op --cred FILE hps-tenant <tenant> status web-1`.

Before any verb on a named workload, the workload's recorded tenant must equal
`<tenant>` (for `create`, `destroy`, `show-definition` and `define --replace`, the
record's tenant and the stored definition's tenant: each one that exists must name
`<tenant>`, and at least one must exist). A workload of another tenant, a workload
of no tenant and a workload that does not exist give the same refusal text and exit
status 3, so a tenant cannot learn which names exist:

```
hps-tenant: no workload <name> of tenant <tenant>
```

`list` shows only the workloads whose tenant is exactly `<tenant>`; a tenant that
is a prefix of another (`acme` and `acme-evil`) matches only itself. An unknown
verb or any other argument is a usage error (exit 2). There is no `set`, no
`grow-disk` and no other verb. Exit 1 means the action was not done; the text
says so in one line and the operator has the detail in the syslog.

`start`, `stop`, `create` and `destroy` run `hps-workload` with the same verb, with
their readiness gates and record keeping, and the tenant sees one short line, never
`hps-workload`'s node-level text. `restart` is `stop` and then `start`, the two steps
`hps-workload restart` runs too (`HPS::Workload::restart_steps`); it does not start when the stop
failed, and the label is checked again before each step. `--force` (`stop` and `restart` only; a usage error
(exit 2) on any other verb) gives `hps-workload stop --force` for the tenant's own workload, under the same
ownership check: the machine is powered off when it does not shut down in its time. `restart --force` forces
its stop half. The ips-admin gate and the auth hook pass the option as a plain token and need no change; the
gate lets any plain token through, and `hps-tenant` itself refuses (exit 2) every option a verb does not list, so
`--force` is the only way to a forced stop and nothing else (no timeout, no machine, no dry run) can be passed.

A guest that does not answer the shutdown (stuck in its firmware, or never booted) makes a plain `stop` fail
after the wait. The tenant is told so, with the seconds `hps-workload` waited and the way out, instead of the
generic line:

```
hps-tenant: stop vm1: the machine did not shut off within 60 s; stop vm1 --force powers it off
```

(`restart` names `restart vm1 --force`.) Any other failure keeps `stop failed; the HPS operator has the detail`.
`destroy` needs no `--force`: `hps-workload destroy` forces the stop itself after the graceful wait, so a tenant
can destroy a guest that never shut down, and then create it again.

A refusal of the tenant's own request (a definition that is refused, a verb the node refuses with exit 3) is
logged at notice with the tenant and the workload; a failure (exit 1, a check that could not be made, a node
call that failed) is logged at error. A tenant removes its own definition with `destroy --forget`; the operator
removes a definition that has no workload behind it with `hps-workload forget <name>` (`docs/WORKLOADS.md`).

What a tenant sees is limited to its own machines: for each VM its name, its
recorded state and the node's state, its addresses (network and IP) and its
latest utilisation. A tenant sees no host, no storage, no mirror, no seed and no
text of `hps-workload`.

`console` prints the last `--lines` lines (1 to 500, default 200, the default of `hps-workload console`; another value is
a usage error, exit 2, and the usage text states the range) of the serial console of the workload's machines, as `hps-workload console` reads them, and only what the guest itself printed: the
heading that names the compute host, the node call lines and a node's own words are left out, and what the guest
printed (its own host name included) is passed through unchanged. A workload of one machine prints the text alone; one of
several prints each machine's text under `== <machine>`, and `--vm NAME` narrows it to one (a name the workload does not
have is refused, exit 3, `hps-tenant: console <workload>: no machine <name> in it`). `--json` gives
`{workload, tenant, lines, machines: [{vm, log}], ok}`. The ownership check and the refusal are those of `status`: a
workload that is another tenant's, of no tenant or missing gives the one refusal. A machine that is not running, or whose
console cannot be read, gives one line, `hps-tenant: the console of <workload> cannot be read now; the HPS operator has the
detail` (exit 1), naming no host; the detail is in the operator's event log (priority error, `console <workload> failed for
tenant <tenant>`). A machine that did print is still shown. It changes nothing and takes no workload lock.
The operator's console verb has no `--grep`, so the tenant's has none; the way to find a line in a chatty boot is a
larger `--lines` (up to 500; the operator's top is 10000).

Text from a node (the console, a stored definition) is decoded from UTF-8 once on input and written as UTF-8 once on
output by every verb of `hps-tenant`, so a box-drawing character or a bullet in the guest's console arrives as it was
printed, with no warning.

`images` prints the name and size in bytes of each image the catalogue holds, which are the names a definition's `image` may
take, and `--json` gives `{tenant, images: [{name, size}]}`. No path, checksum or date is shown. An empty catalogue prints
`no images in the catalogue`. Both verbs pass the ips-admin gate and the auth hook as they are: `--vm` and `--lines` and their
values are plain tokens, and the first argument is the tenant.

A full operator credential may also run `hps-tenant` and `hps-tenant-define`, for any
tenant: the first argument is then whatever the operator names. That is an operator
convenience, not a boundary.

## The allocation

The allocation is the share of the cluster a tenant may use, set by the cluster
operator with `hps-tenant-admin` (an operator's tool; no tenant credential can run
it):

```
hps-tenant-admin set <tenant> --mem-mib N --vcpus N --disk-gib N --workloads N --net NAME [--net NAME...] [--segments N] [--host H [--host H ...]] (--disk-host A --disk-host B | [--disk-host A] --single-copy) [--label L [--label L ...]] [--json]
hps-tenant-admin show <tenant> [--json]
hps-tenant-admin list [--json]
hps-tenant-admin unset <tenant>
```

It is the cluster key `tenant_allocation_<tenant>`, plain JSON (`docs/REGISTRY-KEYS.md`):
`mem_mib`, `vcpus`, `disk_gib`, `workloads`, `segments` (how many segments the tenant may make itself, 0 when not given), `nets`, `hosts` (optional: the compute hosts, a list of one or more), `disk_hosts` and
`single_copy` (optional, see "Placement"), `labels` (optional: the labels the tenant may ask for, see "Labels"), `set_at`, `set_by`. An allocation stored with the older scalar `host` reads as `hosts` with that one host;
nothing rewrites it. `set` replaces the whole allocation and needs every figure and at least
one `--net`; the nets must be in the cluster's `network_layout` and not a fabric
(emulated switch) network. Each `--host` must be a host the registry knows, and the hosts are distinct (by name or MAC). `show`, `list` and `hps-workload capacity` show the list. `set` also needs
two `--disk-host` options or `--single-copy` (with at most one `--disk-host`), and refuses any other combination
("Placement"). `unset` is
refused (exit 3) while the tenant owns a workload, by a stored definition or a
record, and while it owns a segment (the segments are listed). `set` refuses an allocation whose `--net` list leaves out a segment
the tenant owns. `show` marks a listed network that the layout no longer has with `(NOT IN THE LAYOUT)` (`missing_nets` in the JSON).
A stored allocation that is not well formed is never read as "no
allocation": every check that needs it refuses, `show` refuses, and `unset` still
removes it.

What a tenant uses is the sum over its defined workloads (a stored definition
that names the tenant, created or not, running or not) of the virtual CPUs and the
memory of every VM, the disk, and the count of workloads. A disk held in memory (`"memory": "8G"`) is memory: the machine counts its `memory_mib` plus the sum of its memory disks against the allocation's `mem_mib`, and the disk counts for nothing in `disk_gib`. A tenant whose allocation holds 12288 MiB can define a machine of 4096 MiB with a memory disk of 8G, and one MiB more is refused with the memory figures. `hps-tenant status` shows each such disk as `memory disk <name>: <size>` and `hps-tenant start` says in one line that it is empty and transient; no host is named. Disk is counted as the
cluster spends it: every leg of every disk is its size, so a 20G disk with two
legs (a mirror) is 40 GiB, on both the tenant's use and the pool's committed. A tenant
whose disks are mirrored ("Placement") therefore uses twice its disk size.
`hps-tenant-admin show` and `hps-workload capacity` report it that way, and say for each
tenant whether its disks are mirrored (and across which hosts) or single-copy. A workload
whose record exists with no stored definition is owned (`unset` is refused) but its
use cannot be counted. `grow-disk` is an operator act that does not change the
definition; the record of the machine (or of the kept disk) says the size it grew to, and a grown
disk counts at that size on every leg, for the tenant and for the pool. A `grow-disk` of a
tenant's workload is refused when the growth, every leg counted, does not fit the allocation.

### Where the allocation is held

- `hps-workload define` (and `--replace`) of a definition that carries a `tenant`: when
  that tenant has an allocation the definition is refused (exit 3) if the result would
  exceed a figure or it uses a network that is not in the allocation's list. The text
  names the figure, the limit, the use, the request and what remains, for example
  `tenant acme: memory would exceed the allocation: limit 2048 MiB, in use 1024 MiB,
  requested 1025 MiB; 1024 MiB remain`. `--replace` asks for the DIFFERENCE: the use holds the replaced definition once, and the
  request is the new definition's figure less the old one's, for each of workloads, memory, vCPUs and disk (an
  unchanged definition asks nothing, an edit that gives back asks less than nothing and always fits; a disk grown by
  `grow-disk` counts at its grown size on both sides). A new disk costs its size times its copies, kept or not: 100G
  on two copies is `requested 200 GiB`. The compute host's memory room is checked the same way (`memory <held> MiB
  committed and <asked> MiB requested`, the held figure with the machine in it). The networks are checked first, then workloads, memory, vcpus and disk.
- `hps-workload set <name> --tenant <t>` into a tenant that has an allocation applies
  the same check to the workload's stored definition (a workload that is already
  the tenant's is not counted twice; a workload with no stored definition is refused).
- A tenant that has no allocation: an operator's `define` and `set --tenant` go ahead
  with a note, as before. Operators are not held by the lack of one.
- Through the tenant credential an allocation is required: no allocation, no define.
- The memory room of the cluster is checked at every `define`: the memory the
  definition puts on each compute host, with what the other stored definitions commit
  there, must fit the host's guest memory (the `guest_mem_max_mib` of its
  `host-resources` RESERVE line, the figure `hps-node resources` shows). Before this
  step no check at `define` refused a workload the cluster had no room for;
  `hps-node resources` only reported it. A host whose limit cannot be read is skipped
  for an operator (with a note when the definition names a tenant) and refuses a
  tenant's define.

## Segments

A segment is a VXLAN network a tenant's machines share. HPS supplies the bare network and nothing on it: no
address range, no DHCP, no DNS and no router. Those belong to the tenant, whose own router machine (for example an
OpenWrt guest) gives its machines addresses on the segment. A segment is a `network_layout` entry made by a verb
instead of by hand:

```
"<name>": {"kind":"vxlan","vni":10000,"over":"transit","bridge":"br-s10000","purpose":"workload","segment":true,"tenant":"acme"}
```

`segment` (true only) and `tenant` are allowed on a vxlan entry only (`docs/CLUSTER-CONFIG.md`). The number is the lowest in
10000 to 19999 that no layout entry uses, so a removed segment's number is handed out again. The bridge is
`br-s<number>`. `over` is the layout's transit network; a layout with none refuses the create with a plain message, and a layout
with more than one needs `--over NAME`.

```
hps-segment create <name> [--tenant <t>] [--over <net>] [--json]
hps-segment remove <name> [--json]
hps-segment list [--tenant <t>] [--json]
hps-segment show <name> [--json]

hps-tenant <tenant> segment create <name> [--json]
hps-tenant <tenant> segment remove <name> [--json]
hps-tenant <tenant> segment list [--json]
```

A tenant's segment is stored as `<tenant>-<name>` (the tenant gives `<name>`, 1 to 16 of a-z 0-9 -, starting with a letter; the whole
name has at most 40 characters). Every output shows the full name, and a workload definition names the segment by it.

Create refuses a name that is in the layout. With a tenant, the tenant must have an allocation; the full name is added to the
allocation's `nets`, and the layout and the allocation change together or not at all. It then builds the network on every transit
host with `net-vxlan-ensure`, the call `hps-node net-up` and `hps-workload create` make. A host that cannot be reached, or fails,
is named on one line and the segment stays created: the next `net-up`, or a workload create or start, builds it there. Exit 0 when
every host is built; exit 4, "created, N host(s) not built", otherwise.

Remove acts only on a segment (`segment` true): a hand-written network is never removed by it (exit 3). It is refused (exit 3,
nothing changed) while a stored workload definition names the segment (a tenant is told which of its own workloads, a stored definition with no machine too, and how many of another owner, never their names; the operator's message lists them all), while an allocation other than the
owner's lists it (the tenants are listed), and when the segment is the only network of its owner's allocation (an allocation keeps
at least one). It then runs `net-vxlan-remove <vni> <bridge>` on every transit host and takes the name out of the owner's allocation
and the layout. A host that fails, cannot be reached or has an older bundle without the script (the agent answers that the script
is not permitted) is named on one line and does not stop the removal; exit 4, "removed, N host(s) not cleaned". The node script
refuses (exit 1) while a guest is still attached to the bridge.

A tenant is held to the `segments` figure of its allocation (`hps-tenant-admin set ... --segments N`, default 0): a create beyond it
is refused (exit 3) with the limit and the use. The operator's `hps-segment create --tenant` is not held to it, and counts toward the use.
`hps-tenant-admin show` and `list` show the use as "N of M segments", and `hps-workload capacity` as "N of M" in the SEGMENTS column.

A tenant's segment verbs act only on segments whose `tenant` is exactly the caller's tenant. Any other name (another tenant's, one
of no tenant, a hand-written network, one that does not exist) gets the same line and exit status:
`hps-tenant: no segment <name> of tenant <tenant>` (exit 3). `remove` takes the short or the full name. What a tenant is
told leaves out numbers, bridges and hosts: a create or remove that is done but not yet built or cleaned on some hosts says how many
(exit 4) and the operator has the detail. The auth hook needs no change: a tenant credential runs `hps-tenant` with its own tenant
as the first argument, and `hps-segment` is denied to it.

Each create and remove is an event line (kind `workload`, subject `segment:<name>`) with the acting user, and one warning line for
each host not built or not cleaned.

A tenant's workload names its segment like any network (`"nets": ["acme-lan"]`); `define` accepts it because the allocation lists
it, and refuses another tenant's segment because that tenant's allocation lists it, not this one's.

A segment has an MTU: the transit network's less the 50 bytes of VXLAN over IPv4 (8950 over a transit of 9000, 1450 over 1500), or
the layout entry's own `mtu`. `hps-segment list` and `show` and `hps-tenant <tenant> segment list` state it, worked out from the
layout with no call to a node. A card on a segment is given the segment's size when its machine is defined, and a virtio guest takes
it by itself. A guest that sets its own MTU must not set one above it: a frame larger than the segment's MTU is dropped at the
bridge, so a transfer between two machines stalls while small packets still pass. A machine defined before the MTU was given keeps
its old definition until it is defined again (`docs/WORKLOADS.md` "Network cards and MTU").

## Capacity

```
hps-workload capacity [--json]
```

Read-only, open through the `ips-admin` gate like the rest of `hps-workload`. It is
`hps-workload`'s because the stored definitions are, and `list`, `images` and `egress`
are its catalogue verbs. It reports:

- per compute host and in total: memory for guests (the host's limit, what the stored
  definitions commit, what remains) and virtual CPUs (guest CPUs, committed, the
  ratio of committed to guest CPUs);
- per storage pool (a pool of a host: every leg's host and its pool, `storage_pool` or
  the cluster name): size, committed to workload disks (every leg counted), remaining;
- per tenant: its allocation and what it uses, and the figures it is over.

Committed and used come from the stored definitions, so they need no node call. The
limits only a node knows come from the node: a compute host's guest memory and guest
CPUs from the RESERVE line of `host-resources`, and a pool's size from
`storage-pool-inspect <pool> --already-imported` (the `size` property, in the binary
units `zpool` prints, so a figure such as `3.62T` is rounded to whole MiB). A host
or pool that cannot be read is named as unreadable with the reason, the limits of the
total are not given, and the exit status is 1; the report never prints a total over
a figure it did not read. A definition that cannot be counted is an error, never a
zero. A compute host with no workload defined on it is not listed.

## Snapshots

`hps-tenant <tenant> snapshot <workload> <machine> <disk> <snapshot> [--dry-run]`, `snapshots <workload> [<machine> <disk>]`, `snapshot-delete <workload> <machine> <disk> <snapshot> [--dry-run]` and
`put-back <workload> <machine> <disk> <snapshot> [--destroy-later] [--dry-run]` act on the tenant's own workloads only, through the same ownership check as `rename`: a
workload that is another tenant's, no tenant's or missing gets the one refusal text. The machine must be stopped; a running machine is refused with the reason. What the
tenant reads names no host, volume or node text: a refusal is the module's own words with the hosts, the node's output and the volume names taken out, and a failure is
one generic line with the detail in the syslog. `snapshots` shows each snapshot, its state and the space it holds, and the total that counts against the tenant's disk
allocation: a snapshot counts as the space it holds (the ZFS `used` of each copy, added up and rounded up to a MiB), as last read. A snapshot is refused when the allocation
has no room for one more MiB. `status` names the snapshots of each machine. `destroy` and `drop-disk` of a disk that has snapshots are refused, naming them; the tenant
deletes them with `snapshot-delete` first, and has no flag that destroys them for it. `put-back` names the later snapshots it would destroy and refuses unless
`--destroy-later` is given. The operator verbs are in `docs/WORKLOADS.md` "Snapshots of a stopped machine's disk".

## Define, create and destroy through the credential

`hps-op --cred FILE hps-tenant-define <tenant> <workload> [--replace] [--dry-run] [--json]`
sends the definition as the run's input (`hps-op --input`) and runs
`hps-tenant <tenant> define <workload> ...`. The tenant is the first argument, where the
hook binds a credential to its tenant. The definition is checked as `hps-workload
define` checks it, after an allow list and with the allocation held (strictly: the
allocation and a readable room are required).

Names are global. A tenant that defines a name that exists and is not its own gets
`hps-tenant: the name <n> is not available` (exit 3), whoever has it. `define --replace`,
`create`, `destroy` and `show-definition` on a workload that is not the tenant's (another
tenant's, no tenant's, missing) give the one refusal text. A VM name is a DNS label of
the cluster too: a VM named as a VM of another stored definition, or as a registered
host, is refused with the same words.

`define` refuses a definition whose workload exists and is created (destroy it first),
and a name that is its own already without `--replace`. A refusal says nothing of hosts:
paths in a message are replaced, and a placement or node failure is one generic line
with the detail in the syslog.

### The allow list

The definition is held to a positive list; a field that is not on it is refused, naming
it (`vms[0].priority is not available to a tenant`).

| Level | Allowed | Refused, and why |
| --- | --- | --- |
| Workload | `name` (the workload's name), `project`, `access`, `vms`, `flavour`, `egress`, `tenant`, `apart_from`, `needs` | `class` (what happens to the workload when its host goes down: HPS's choice, default 3), `dns` (publishes the VM's name and a wildcard in the cluster's DNS, a name shared with every tenant), and any other field |
| `tenant` | absent, or the caller's own tenant; the tool sets it | any other value |
| `apart_from` | absent, or a non-empty list of the tenant's own workload names; HPS keeps every VM of this workload off the hosts that carry a VM of a named one ("Several compute hosts") | an empty list, a duplicate, the workload itself, a bad name; a name that is not the tenant's workload gives the one refusal line |
| `needs` | absent, or a non-empty list of labels without duplicates, each one the allocation lists (it may ask for it); HPS places every VM of this workload only on a host that carries them ("Labels") | an empty list, a duplicate, a value that is not a label, a label the allocation does not list (`label <l> is not in the allocation`, exit 3) |
| `project` | a label of `A-Z a-z 0-9 . _ -`, up to 64; the tenant's name when absent | other text |
| `access` | `ssh_keys`, `console`: act only inside the tenant's own machine (the guest's seed) | any other field |
| `flavour`, `egress` | declarations the operator acts on: `lab/egress-allow` grants only hosts the owner approved for the flavour | - |
| VM | `name`, `memory_mib`, `vcpus`, `image`, `disks`, `nets`, `hardware`, `seed`, `cpu_max_pct`, `boot` ("disk" only), `provides_network` (`true` or `false` only: a router the tenant declares; stored at once, nothing on a running guest changes, and `define --replace` takes it; at the top level of the definition it is refused, the field is per machine) | `priority` (start order), `compute_host` (HPS chooses it), `boot_server`, `boot_nic` and `boot: network` (a netboot VM is a cluster node), `cpu_weight` and `io_weight` (shares against other tenants), `mem_hard_limit_mib` (memory beyond the counted figure), and any other field |
| `image` | a name the boot server holds (`hps-workload images`) | any other, by the existing check |
| `hardware` | `disk_bus`, `smbios`: what the guest sees | any other field |
| `seed` | the cloud-init documents: the guest's own text | - |
| `cpu_max_pct` | a cap on the tenant's own CPU use | - |
| Disk | `name`, `size`; or `name`, `memory` (a disk held in the memory of the compute host: empty at every start, gone when the machine stops, counted as memory of the machine in the allocation and as no disk; it cannot be the first disk) | `legs`, `host`, `pool` (a path into the cluster's storage), `mbps_max`, `iops_max`, `mbps_max_derived` (HPS derives the limit) |
| `nets` | a network name in the allocation's list, or `{net, model}` (a NIC model: the network is still checked against the list) | `pvid` and `tagged` (a fabric port's VLANs), any other field, a network not in the list |

`cpu_max_pct` can only lower the tenant's own use. The `nets` object form with a
`model` cannot reach another network: its `net` is held to the allocation like a plain
name, and fabric networks, the only ones where `pvid` and `tagged` apply, cannot be in
an allocation.

### Placement

A disk-boot VM's definition needs the host of its disk legs (or `compute_host`): the
definition has no other place to say where a VM goes. The allocation names the compute host or
hosts (`--host`, set by the operator) and the disk hosts (`--disk-host`), and the tool writes each of
the tenant's disks with the legs they give and each VM with its host. With one compute host that host is
used. With several, HPS chooses one for each VM at define ("Several compute hosts"). A tenant never names a host, a pool or a leg. An
allocation with no `host` cannot be used to define through the credential (the text says so).

The mirror is at the hypervisor, so HPS gives the tenant's machine a disk that is already
mirrored: the tenant does not ask for a mirror and does not build one, and the guest sees one
ordinary disk. The operator says where the copies go, once, on the allocation:

- Two `--disk-host` options, `--disk-host A --disk-host B`, mirror every disk of the tenant's workloads across
  the two hosts. One `--disk-host` is one copy and needs `--single-copy`; `--single-copy` alone puts the one
  copy on the compute host (a single compute host; "Several compute hosts"). Two disk hosts with `--single-copy`, a disk host given twice (by name or MAC),
  more than two, and disk hosts without `--host` are refused, and so is `set` with neither disk hosts nor
  `--single-copy` (all exit 3).
- A disk host that is the compute host holds its copy as a local zvol in its pool
  (`{"host": "<compute>", "pool": "<pool>"}`); any other gets a remote leg, written as an operator writes
  one (`{"host": "A", "iqn": "iqn.2026-11.hps.<cluster>:A:<workload>-<vm>-<disk>", "managed": true}`),
  and the VM then names its compute host (`compute_host`) when no leg is local. So a converged host
  (SCH and TCH in one) with one other disk host has a local leg and one remote leg; the standard thin compute host
  (TYPE TCH, no pool, images cached in RAM) with two storage hosts has two remote legs.
- The legs are checked by the rules `define` applies to an operator's disk: `HPS::Workload::validate` runs on
  a probe definition with them (one or two legs, at most one local, a single leg only when it is local). A single
  copy as a remote leg is therefore refused, with that reason: a single copy goes on the compute host itself. On top of that every
  host must be in the registry, every disk host must have a pool recorded (host key `storage_pool` or
  `storage_state`; the pool is `storage_pool`, else the cluster name, as on the compute side), or `set` refuses
  with the host named; a thin compute host named as a disk host is refused for that reason, since it holds
  no copy. The check is made again at each tenant define, which fails with the one generic line if the hosts
  have since changed, and the operator has the detail in the log.
- An allocation stored before the choice existed has neither: it is neither mirrored nor single-copy, `show`
  and `capacity` say `NOT CHOSEN`, and a tenant define under it is refused with a text that tells the operator to
  set two disk hosts or one with single copy. Nothing reads it as either. An operator's own `define` for the
  tenant is not affected.

Disk use counts every leg at full size, so a mirrored tenant's disk use is twice its disk
size, each leg on its own host's pool; a refusal for the disk figure states the limit, what is in use and what is requested
on that same count (`tenant acme: disk would exceed the allocation: limit 50 GiB, in use 50 GiB,
requested 2 GiB; 0 GiB remain` for one 1G mirrored disk). `hps-tenant-admin show` and `list` and `hps-workload
capacity` (text and `--json`) state per tenant `mirrored` (with both hosts, for the operator's
view only), `single copy` or `NOT CHOSEN`. `hps-tenant` shows a tenant none of it.

`create` makes each remote leg; no operator step is needed. For each leg marked `managed` (the
mark `prepare` writes; a tenant cannot, since its definition may carry no legs), before the mirror and
the VM, it runs on that disk host, through `HPS::Storage` (the code behind `hps-storage <host> zvol-create` and
`export`): `storage-zvol-create` of `<pool>/enc/vm/<workload>-<vm>-<disk>` at the disk's size, then
`iscsi-export` of it under the leg's iqn to the compute host's initiator only, on the disk host's address. With two
remote legs that is four steps, zvol and export on the first host and then on the second, before `mirror-create`
(which then takes two `iscsi:` legs, as for an operator's two-remote-leg disk). A
remote leg without the mark is the operator's own and `create` leaves it alone, as before.

The address a remote leg is reached on, for the export and for the compute host's login, is the disk host's address on
a storage network when the cluster has one (cluster keys `network_storage_vlan<N>_subnet`, `docs/CLUSTER-CONFIG.md`), never the
provisioning address. The rule is the one `hps-node net-up` already uses: every SCH and TCH host has an address on each storage
network, the host part of its provisioning address inside that subnet
(`HPS::ClusterConfig::vlan_host_address`; 10.15.0.10 on 10.153.0.0/24 is 10.153.0.10), with no state of its own. The copy at
position i of the disk hosts uses storage network i, counted in VLAN order and wrapping, so two copies on two storage
networks (sch-001 on the first, sch-002 on the second: 10.153.0.10 and 10.153.1.11) travel different networks; on one
storage network both use it. The compute host has an address on every storage network by the same rule, so it can reach
both. The address is written on the leg (`portal`) by the tenant define, and `create`, `--resume`, `start` after a
compute host reboot and `destroy` all read it from the stored definition and the record: the mirror's legs are
recorded in the node's assembly, so a later change of the storage network configuration must not move a created
mirror, and a derivation made at each call could. A cluster with no storage network (the single-host lab) writes no portal and keeps
the old behaviour: the host's export, else its registry address. When an address cannot be worked out on a cluster that has storage
networks (a disk host or the compute host with no provisioning address or prefix, an address that is the subnet's network,
broadcast or gateway address, a host that is not an SCH or TCH), `hps-tenant-admin set` refuses with the reason, and a tenant
define under such an allocation fails with the generic line (the reason is in the log); nothing falls back to the
provisioning network. `hps-tenant-admin show`, `list` and `set` print `copies`, the address each copy is reached on
(`copies` in `--json`), for the operator only. An export that exists already for the leg's iqn on another address is
refused, not adopted.

- A create that is resumed (`hps-workload create --resume`) skips the steps it recorded as done and
  repeats the rest; both node scripts change nothing for a zvol of the same size or an export that is
  already there. A zvol of another size is refused by the node (exit 3), and an iqn already exported
  to another initiator or for another zvol is refused before any call; neither is adopted.
- If a leg cannot be made, `create` fails before the VM is defined and the tenant is told the one
  generic line (`create failed; the HPS operator has the detail`); the detail is in the log.
  What was made stays recorded in the workload record (state `creating`).
  The operator's retry is `hps-workload create <name> --resume`, which carries on from the failed
  step. The tenant's retry is `destroy` then `create`: `destroy` removes the zvol and the export
  of each leg only as far as the create reached (it never unexports a leg whose export was not
  tried), and the node's `unexport` and `zvol-destroy` do nothing for what is absent.
- `destroy` removes, on each disk host, the export (`iscsi-unexport`) and then the zvol (`storage-zvol-destroy`)
  of every remote leg it knows, as it did before; for a managed leg the zvol is known from
  the record `create` wrote, so it is removed even when the export was never made. An operator's
  unmarked remote leg keeps the old behaviour: the export is removed, and the zvol only when the
  host's export list names it.

`--replace` of a tenant definition writes the new definition with the allocation's placement
as it is now. A workload that has been created is edited by `define --replace` (an edit: `docs/WORKLOADS.md`, "Editing the definition of a
machine that exists"): every changed field is `LIVE`, `NEXT START`, `STORED` or `REFUSED`, one refused field refuses all, and no disk the machine has is ever
touched. A tenant's edit keeps the machine's compute host and the legs of its disks as they were created (a tenant sets neither), so a workload
created under the old placement keeps the definition, legs and mirror it was created with; changing the allocation never alters it, and
`create` and `start` still find the definition they built from. To give it the new placement the tenant destroys it (`destroy --forget`) and
defines it again. What a tenant can change on a machine that exists: the networks of a machine (the "cable swap": a card moved to another network of the
allocation, a card added or removed; a running machine's card is moved live and keeps its MAC, its address comes from the new network's DHCP or router, and
the old network's reservation is released), a disk added (its legs come from the allocation as at define, on its own iqns; a running machine gets it at once, a stopped one at its next start, and the dry run says which; it is
appended, so the disks the machine has keep their place, name, serial and device; the allocation is asked for the new disk's cost alone), its memory, vcpus and limits (at the next start), and its declarations and labels. A network must be in the
allocation's `nets`, and a segment of another tenant is refused. Refused with the field and the reason: a disk removed, shrunk, grown (there is no
tenant verb for that), a disk added before one the machine has, a disk in memory added or with other legs, the image, `boot`, a machine added or removed. Renaming a segment is: make the new segment, `define --replace`
each machine onto it, remove the old. The count against the allocation follows the stored definitions, and an edit is checked against it with the replaced definition counted out.

`show-definition` prints the stored definition through the same allow list, without legs,
limits, host or any field the tenant may not set, so what it prints can be sent back: it prints every stored field a tenant may set (`provides_network` of a VM included), so that its output given back to `define --replace` changes nothing (`t/495-tenant-roundtrip.t` defines every allowed field and sends the view back). It shows `apart_from` and `needs`.

`destroy` removes the tenant's own workload and its disks through `hps-workload destroy`.
It keeps the definition, which still counts against the allocation, unless `--forget`; for a
definition that was never created `destroy --forget` removes it.

### Several compute hosts

An allocation may name several compute hosts (`--host A --host B ...`, at most 16, each in the registry and all
different). Rules for the allocation, checked by `set` and at each tenant define:

- Every disk host is a storage host that is none of the compute hosts, so every copy of every disk is a remote leg. A disk
  host that is also a compute host is refused. A mirror across two storage hosts is the working shape.
- `--single-copy` alone means one copy on the compute host, which several hosts cannot say, so it is refused with a plain message.
  A single remote copy is refused as it is for a thin compute host.
- The placement and storage-network checks pass for every compute host: each has an address on the storage network, and each
  can log in to the disk hosts.

With one compute host everything is as before, including a local leg on a disk host that is the compute host.

#### The choice

At `hps-tenant define` HPS chooses the compute host of every VM and writes it into the stored definition (`compute_host`), as it
does for a thin host today. The choice is made at define and the host stays fixed until the operator moves the workload: a tenant has no
verb that moves a machine and is shown no host. The operator's `hps-workload move <name>` takes a stopped workload to another host of the
allocation, chosen by the same rules (and holding to `apart_from` and `needs`), or to the host `--to` names; it refuses unless the old host
answers and confirms (`docs/WORKLOADS.md`, "Move a stopped workload"). Restart on another host after a host dies and migration of a running
guest are separate work. An operator's own `define` names its host and is not placed.

A host is a candidate for a VM when it is one of the allocation's hosts and:

- it is in the registry;
- it is paired (host key `ctrl_exec_paired_at`);
- it is not marked powered off (`powered_off_at`);
- it is not draining (`drain`);
- its memory has room for the VM by the rule of the room check (the node's guest memory limit minus what the other stored
  definitions commit there). A host whose limit cannot be read is passed over.

The candidates are put in this order, and the first is chosen:

1. the host with the fewest VMs of this tenant (counted from the stored definitions, as `hps-workload capacity` counts them);
2. the host with the most memory left (its limit minus what the stored definitions commit);
3. the host name.

A workload with several VMs places each in turn by the same rule, counting the VMs placed in the same define. The choice
and the write of the definition happen under the define lock, so two defines cannot both take the last room.

#### `apart_from`

A definition may carry `apart_from`, a non-empty list of the tenant's own workload names (valid workload names, no duplicates, not
the workload itself). A host that carries a VM of a named workload is not a candidate for any VM of this workload. Each name must be a workload
of the same tenant; any other name (another tenant's, nobody's, missing) gives the one refusal line
`hps-tenant: no workload <n> of tenant <t>` (exit 3). The key is kept in the stored definition and `show-definition` shows it.

In an operator's definition the key is accepted and checked against the host the operator named: the define is refused when a VM's
host carries a VM of a named workload. A name that no stored definition has carries nothing and gets a note.

`apart_from` is checked at define and by `hps-workload move`. A later define of a named workload, a change of the allocation or a restart does not look at it again.
With one compute host in the allocation only `apart_from` is applied (the host is the one the allocation names).

#### When no host will do

When no candidate is left, the define is refused (exit 3) and nothing is stored. The tenant is told one of two lines and nothing of hosts:

- `no room for the machine now; the HPS operator has the detail`
- `the machine cannot be kept apart from <names> now; the HPS operator has the detail` (when `apart_from` took the last candidates; the
  names are the tenant's own)
- `no machine with <needs> has room now; the HPS operator has the detail` (when `needs` is set and no host that carries them is a
  candidate, because none carries them or none has the room; the needs are the tenant's own)

The operator has the detail of each host (not paired, powered off, draining, the memory figures, the unreadable limit, the workload
it carries) in the log as one event line with the acting user. When every limit is unreadable the define fails with the generic line, as the
room check of a tenant define does. A placement that was made is logged too (`placed <vm> on <host> for tenant <t>`).

#### What a tenant sees of hosts

`hps-tenant` names no compute host, storage host, MAC, portal address, pool or disk target in any verb: `list`, `status`, `show-definition`,
`define` (and `--dry-run` and `--json`), `create`, `start`, `stop`, `restart`, `destroy` and the refusals print a workload's names, states,
the tenant's own addresses and generic lines. The compute host is in the stored definition and in the operator's views only
(`hps-workload`, `hps-tenant-admin`, the log).

Virtual CPUs stay a reported ratio (`hps-workload capacity`); the choice makes no vCPU refusal.

### Labels

A label is a reason to choose a machine: a capability (`gpu`, `nvme`) or a place (`location=rack-a`). It is `name` or `name=value`.
The name is a letter then up to 31 of `a-z 0-9 -`; the value is 1 to 32 of `a-z 0-9 . _ -`, starting with a letter or a digit.

#### On a host

A host has two sets of labels and carries their union. An audit label is a fact the audit found (host key `labels_audit`, rewritten at each
audit, not edited by a person); an operator label is a fact a person marked (host key `labels`, set with `hps-onboard label-add`). No verb removes an audit label.

| Set | Host key | Written by |
| --- | --- | --- |
| From the audit | `labels_audit` | the audit path only: `hps-audit-labels`, run by the `node_audit` CGI when an audit is stored. An operator cannot reach it through the operator API |
| From the operator | `labels` | `hps-onboard label-add` and `label-remove` |

The audit gives a label only from what the stored audit already records; nothing new is probed on a node. Today one rule exists, `gpu`,
from the PCI list the audit captured (`lspci -k -mm`). For every device of class VGA compatible controller, 3D controller or
display controller from NVIDIA or AMD/ATI it gives one label `gpu=<model>`, never the bare `gpu`. The model is a short vendor word
(`nvidia`, `amd`) and the device's marketing name: the last square-bracketed part of the device text when there is one, else the whole
device text. It is lower-cased, every run of characters outside `a-z 0-9` becomes one `-`, leading and trailing `-` are removed, and the value
is cut to 32 characters (no `-` left at the end of the cut). A device whose text gives no valid value gives no label. For example, vendor
`NVIDIA Corporation` with device `GA100 [A100 PCIe 40GB]` gives `gpu=nvidia-a100-pcie-40gb`. Two devices of one model give the label once; two models
give two labels. Integrated AMD graphics are named by model like any other, which is how they are told apart. The video of a management
controller (Matrox, ASPEED, the iLO's own) is of another vendor and gives nothing. An Intel display device is not decided on and gives
nothing. The labels are derived again at every audit, so a card that was taken out is gone from `labels_audit` at the next audit.
A host audited before the audit named the model keeps the bare `gpu` in `labels_audit` until its next audit, or until `bin/hps-audit-labels <mac>`
is run for it: that tool rewrites the key to the form the rules give now. A need of the bare `gpu` is still met by any `gpu=<model>`, so a
tenant that wants any GPU asks for `gpu` and one that wants a particular one asks for `gpu=<model>`. Another capability becomes an audit label by
adding a rule to `HPS::Labels` over a fact the audit records; a rule returns a list of labels.

```
hps-onboard label-add <host> LABEL
hps-onboard label-remove <host> LABEL
hps-onboard labels [<host>] [--json]
```

`<host>` is a MAC in any format or a registry host name (the whole `HOSTNAME` or its first label), resolved as `hps-node` resolves a host. A name
that no host has is refused (exit 4) with the name in the message, and so is a name that more than one host has (exit 3). `label-add` takes any
label, one the audit gives too. `label-remove` takes back a label the operator set; a label that only the audit gives is
refused (exit 3), because the next audit derives it again. `labels <host>` lists the host's labels and marks each `audit`, `set` or both; without
a host it lists every host. `show` prints the labels too. Each change is an event line that names the acting user.

#### In an allocation

```
hps-tenant-admin set <tenant> ... --label L [--label L ...]
```

`--label` (default none) lists the labels the tenant may ask for. They are kept in the allocation (`labels`, each once) and shown by `show`, `list` and
`hps-workload capacity` (a LABELS column of the tenant table, and of the host table, which gives each compute host's labels, when any has some).
The tenant reads its own list, and nothing of any host, with `hps-tenant <tenant> labels` (one on each line, `--json` for an object).

#### In a definition

A definition may carry `needs`, a non-empty list of labels without duplicates: every VM of the workload goes only on a host that carries every one.
The key is on the tenant allow list, is kept in the stored definition and `show-definition` shows it.

- A need `name` is met by a host label `name` or by any `name=value`. A need `name=value` is met by exactly that label.
- At tenant define each need must be permitted by the allocation's labels, otherwise the define is refused
  (`label <l> is not in the allocation`, exit 3) and nothing is stored. The allocation is read by its own rule: a bare `name` in the allocation stands for
  every value, so an allocation that lists `gpu` permits the need `gpu` and every `gpu=<value>`, `gpu=nvidia-a100-pcie-40gb` included; one that lists
  `gpu=nvidia-a100-pcie-40gb` permits exactly that and does not permit the bare `gpu`. `hps-tenant <tenant> labels` prints what the allocation lists, as stored.
- Placement keeps only the hosts that carry every need, then orders them as before ("The choice"). This holds with one host in the allocation too:
  with `needs`, that host must carry them. With no `needs` nothing is looked at and the outcome is as it was.
- A host that carries no label counts as having none: a need is never met by a host the registry does not describe.
- An operator's definition accepts `needs` and is checked against the host it names: it is refused when a VM's host lacks one
  (`VM <vm> is on compute host <host>, which lacks the label <l> (needs)`).

When no host that carries the needs can take the machine the tenant is told `no machine with <needs> has room now; the HPS operator has the detail`
and nothing of hosts. The log has an event line with each host's reason (`lacks the label gpu (needs)`, not paired, draining, the memory figures)
and the acting user.

A label is checked at define and by `hps-workload move`. Changing or removing a host's label later does not move or stop anything, and a stored definition is not looked at again
until it is defined again (`--replace`), when the check is made afresh.

## One copy on a named storage host: not built yet

The lab rebuild (`plans/lab-rebuild.md`, L7) wants an allocation `--single-copy --disk-host H`, with compute hosts that are not
`H`, to put the one copy of every disk on `H`, so that a nested test cluster's two storage hosts each keep one copy on a different
real storage host (a write inside the test cluster then lands once on each). `hps-tenant-admin set` takes that allocation, and two
tenants can each name a different `H`; what stops it is the next step. The placement turns it into one remote managed leg,
and a disk with one leg must have a local leg (`HPS::Workload::validate`: "a disk with one leg needs a local {host,pool} leg").
Both `set` ("a single copy cannot be a remote leg") and a tenant define refuse it, as pinned by `t/330-tenant-allocation.t` and
`t/357-allocation-hosts.t`. A one-leg disk is today always a plain zvol on the compute host (`/dev/zvol/...`); only a disk of two legs
has the md mirror (`mirror-create`, `mirror-assemble`, `mirror-stop`, which take exactly two legs). So a single copy on another
storage host does not exist, and neither does a second copy to add to it. Building it needs a disk shape of its own across
create, start, stop, destroy, move, drain, heal and report (an md mirror of one member on the compute host, so that a second copy
can later be added to a running machine), and is not done here.

## Setting one up

On the IPS, as root:

```
hps-tenant-admin set acme --mem-mib 8192 --vcpus 8 --disk-gib 200 --workloads 4 --net mgmt --segments 2 --host tch-001 --disk-host sch-001 --disk-host sch-002
hps-workload set web-1 --tenant acme
hps-operator issue acme-agent --tenant acme > acme-agent.cred
```

The tenant keeps `acme-agent.cred` at mode 0600 and runs
`hps-op --cred acme-agent.cred hps-tenant acme restart web-1`, and defines a workload with
`hps-op --cred acme-agent.cred --input hps-tenant-define acme web-2 < web-2.json`, then
`hps-op --cred acme-agent.cred hps-tenant acme create web-2`.
`hps-operator revoke acme-agent` ends it at the next call.

With `--segments 2` the tenant also makes its own network:
`hps-op --cred acme-agent.cred hps-tenant acme segment create lan` makes `acme-lan`, and a definition names it in `nets`.
