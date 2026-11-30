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
  cluster has left, is refused when the machine is defined.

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
| Segments | Built by layout: a network of kind `vxlan` over the transit VLAN is made on every compute host, and a machine joins it by name. Creating a segment through the API is not built |
| Disk throughput limit per machine | Built: a write fraction per tenant disk and a limit per disk |
| The owner label | Built: the `tenant` key of a workload, `hps-workload set --tenant` |
| The tenant credential | Built: `hps-operator issue <name> --tenant <t>`, the third field of `hps-operators`, the hook rule |
| `hps-tenant` verbs | Built: `list`, `status`, `start`, `stop`, `restart` on the tenant's own workloads |
| Allocation per tenant | Not built |
| Cluster capacity report | Not built. Figures exist per host; there is no answer for the cluster as a whole |
| Segment verbs | Not built. A VXLAN network is added by changing the cluster's network layout |
| Define and destroy for a tenant | Not built. A tenant credential cannot define or destroy a workload; the operator does, then labels it |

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

## The scoped call

The auth hook is the only place that knows which credential is calling; a script
the agent runs learns nothing about its caller. The scope therefore has two
halves.

1. The hook binds the caller to its tenant. A tenant credential may pass the API's
   pre-route check, ping the IPS's own agent, and run one script, `hps-tenant`,
   on that agent, and only when the first element of `ENVEXEC_ARGS_JSON`, decoded
   as JSON, equals its tenant exactly and every element is a string. Anything
   else is denied with code 3 and a `DENY` line naming operator and tenant.
2. `hps-tenant` authorises each workload by its label.

```
hps-tenant <tenant> list [--json]
hps-tenant <tenant> status <workload> [--json]
hps-tenant <tenant> start <workload> [--json]
hps-tenant <tenant> stop <workload> [--json]
hps-tenant <tenant> restart <workload> [--json]
```

Through the operator API: `hps-op --cred FILE hps-tenant <tenant> status web-1`.

Before any verb on a named workload, the workload's recorded tenant must equal
`<tenant>`. A workload of another tenant, a workload of no tenant and a workload
that does not exist give the same refusal text and exit status 3, so a tenant
cannot learn which names exist:

```
hps-tenant: no workload <name> of tenant <tenant>
```

`list` shows only the workloads whose tenant is exactly `<tenant>`; a tenant that
is a prefix of another (`acme` and `acme-evil`) matches only itself. An unknown
verb or any other argument is a usage error (exit 2). There is no define,
destroy, set or any other verb. Exit 1 means the action was not done; the text
says so in one line and the operator has the detail in the syslog.

`start` and `stop` run `hps-workload start` and `hps-workload stop`, with their
readiness gates and record keeping. `restart` is `stop` and then `start` (the
`hps-workload` has no restart of its own); it does not start when the stop
failed, and the label is checked again before each step.

What a tenant sees is limited to its own machines: for each VM its name, its
recorded state and the node's state, its addresses (network and IP) and its
latest utilisation. A tenant sees no host, no storage, no mirror, no seed and no
text of `hps-workload`.

A full operator credential may also run `hps-tenant`, for any tenant: the first
argument is then whatever the operator names. That is an operator convenience, not
a boundary.

## Setting one up

On the IPS, as root:

```
hps-workload set web-1 --tenant acme
hps-operator issue acme-agent --tenant acme > acme-agent.cred
```

The tenant keeps `acme-agent.cred` at mode 0600 and runs
`hps-op --cred acme-agent.cred hps-tenant acme restart web-1`.
`hps-operator revoke acme-agent` ends it at the next call.
