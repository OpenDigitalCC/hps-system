# HPS features

What HPS does, feature by feature, for a reader who does not know it. This page
says what each feature gives and whether it exists. It does not explain how: each
entry links to the manual page that does.

Every entry has one of five statuses.

implemented
: The feature exists and is documented in the manual.

partial
: Part of the feature exists. The entry says in a clause what is and is not there.

planned
: The feature is part of the design and is not built. The entry carries one line
  on how it is meant to work.

absent
: The feature does not exist and is not planned.

not applicable by design
: The feature does not apply because of a design choice, which the entry states.

## What HPS is

HPS (the Host Provisioning System, a working title) is an open-source platform
that provisions hosts over the network and runs virtual machines on them. One
boot server, the IPS, answers a machine's network boot and holds everything the
machine needs. Machines boot into RAM from it and pair with it, so a cluster node
has no cluster operating system installed on a disk; disk-bearing hosts can carry
a small bootstrap layer, which runs the boot server as a container and runs the
storage and compute hosts as virtual machines above it (built, and in use on the
lab's DL360 since 11 December 2026). Storage hosts hold the disks and export mirrored storage over
iSCSI. Compute hosts run guests on that storage. Other roles
are the container host, the image builder and the disaster recovery host. A
cluster is managed only through its own IPS, and an IPS can itself run as a guest
of another cluster, so clusters nest. HPS is released as alpha, and is licensed
under AGPL v3 or later. See the [README](../README.md), sections Mission and
Getting started.

## Principles

The principles are stated in the [README](../README.md#principles). This section
gives the status of the mechanism behind each.

Air-gapped
: Mechanism: partial. Once the IPS holds its files it needs no
  outside party to boot a node or give it packages, and filling it can use a
  mirror or carried files. An end-to-end test with no outside connection is
  planned. See [Air-gapped operation](#air-gapped-operation).

Autonomy
: Mechanism: implemented. No vendor service, licence key, database
  or outside registry is needed to run a cluster; the software is free and open
  source; hardware RAID controllers, TPMs and BMCs are not required. See
  [Independence from vendor services](#independence-from-vendor-services) and
  [Licence and open source](#licence-and-open-source).

Stateless nodes
: Mechanism: implemented for thin hosts, and for the storage and compute hosts
  that run as host virtual machines on a bootstrap layer (in use on the lab's
  DL360 since 11 December 2026). See
  [Image to disk or RAM root](#image-to-disk-or-ram-root),
  [Stateless hosts](#stateless-hosts) and
  [Cluster role on disk hosts](#cluster-role-on-disk-hosts).

Cold start
: Mechanism: partial. A node boots from the IPS alone. A layer host starts the
  IPS from its own disks with no other boot server, and its host virtual machines
  follow: built, and run on the lab's DL360 (restart of 11 December 2026). A cold
  start of a whole cluster in several orders has not been run. See
  [Cold start](#cold-start).

One boot server
: Mechanism: implemented. Machine admission holds, audits, assigns and then pairs
  every machine. The boot server can float, one active instance among several on
  layer hosts with the state replicated: built and proven on a nested test cluster;
  the real lab has one instance and no second state copy yet. See
  [Machine admission](#machine-admission) and
  [Control-plane high availability](#control-plane-high-availability).

Simplicity
: Mechanism: implemented. Plain files, bash and Perl, no database; hardware RAID
  is not applicable by design. See [Dependencies](#dependencies) and
  [RAID configuration](#raid-configuration).

Recovery as a first-class concern (README, Mission)
: Mechanism: partial. Mirrored guest storage, autostart and a node cold start
  exist; a disaster recovery host and backup are planned. See
  [Backup](#backup) and [Disaster recovery host](#disaster-recovery-host).

## Scope and architecture

### Deployment model

Status: implemented. The IPS runs as a container in either of two ways, and nodes
boot from it in both. On a layer host, a physical or virtual host that boots the
HPS layer from its own disks, it runs as a podman container under
`hps-ips.service`, and the storage and compute hosts run as host virtual machines
through libvirt (`hps-bootstrap host-vm-*`); the lab runs this way since 11
December 2026. On a seed host it runs as one privileged docker container, the
older arrangement, which still exists. See the [README](../README.md) (Platform
Structure), [The bootstrap image and the boot disk](BOOTSTRAP.md) and
[Cluster configuration](CLUSTER-CONFIG.md).

### Dependencies

Status: implemented. A Debian-based container with dnsmasq (DHCP, DNS, TFTP) and
lighttpd, scripts in bash and Perl, ctrl-exec for authenticated commands, ZFS
native encryption, iSCSI and mdadm mirrors, KVM and libvirt, and NixOS 26.05 or Alpine 3.24 as the node starter. See
[Layout](STARTER.md#layout), [ADR 0004](adr/0004-lighttpd.md).

### Licence and open source

Status: implemented. AGPL v3 or later; the source is public. See
[Licence](POLICY.md#licence).

### Minimum footprint

Status: partial. A node needs about 2,200 MiB of RAM on NixOS or about 840 MiB on
Alpine for its base and applications (measured on nested nodes); nested Alpine nodes
with their roles, ZFS and a guest running used 1,167 to 1,262 MiB. The footprint of
the IPS container is not measured. See
[What a starter node needs](STARTER.md#what-a-starter-node-needs).

### Air-gapped operation

Status: partial. Once filled, the IPS boots nodes and serves packages from its own
copies, serves time itself and holds guest images as files. Filling it reaches
upstream hosts unless it is fed from a mirror, a local tree or carried files.
An attempt to reach outside can be seen: the DNS query log and a sampled capture
are read through the operator tools (`hps-log dns --outside`, `hps-node capture`).
A stock Debian guest image asks public time servers by itself, so such an attempt
is expected from a guest that has not been told otherwise.
Planned: a nested cluster is built and rebuilt with the outside connection closed.
See [The verb](STARTER.md#the-verb),
[A nested IPS with no upstream](STARTER.md#a-nested-ips-with-no-upstream),
[Reading the logs](LOGGING.md#reading-the-logs-hps-log) and
[Quick Reference](QUICKREF.md).

### Independence from vendor services

Status: implemented. None at run time: no licence key, portal, database or
outside registry. Upstream hosts are named only for filling the IPS (see
[Air-gapped operation](#air-gapped-operation)). See
[What sync needs from the host](STARTER.md#what-sync-nixos-needs-from-the-host).

### Maturity

Status: partial. An alpha release: the overall logic is sound, details are still
evolving and frequent changes are expected. See the [README](../README.md)
(Project Status).

## Hardware discovery and inventory

### Hardware inspection

Status: partial. A read-only audit image reports CPU, memory, PCI devices,
storage controller mode, disks, NICs, DMI and BMC identity. Inspection through
the BMC is not done. See [What the audit records](IPXE.md#what-the-audit-records).

### Serials and identity

Status: partial. The audit records the system serial, disk serials by `by-id`
name and every NIC MAC; a machine has one identity in the registry, keyed on its
first MAC, and a boot from any of its ports reaches it. Identity is not kept
beyond the host entry. See [Node identity at boot](SECURITY.md#node-identity-at-boot).

### History across uses

Status: partial. A per-host audit record exists; a re-audit replaces it and
`hps-onboard forget` deletes it. Planned: the record is kept in a store that
outlives the host entry, keyed on machine and disk serials. See
[What the audit records](IPXE.md#what-the-audit-records).

### Hardware tests

Status: partial. The audit reads hardware and writes nothing; it runs no tests.
Planned: a test image beside the audit image runs memory and similar tests before
a machine is used. See [What the audit records](IPXE.md#what-the-audit-records).

### Discovery of unknown machines

Status: partial. A machine that network-boots and is not in the registry is
registered as held and given the audit image. A machine that does not boot from the
network is not found. See [Audit admission](IPXE.md#audit-admission-ips-16).

### Controller and RAID visibility

Status: partial. The audit reports each storage controller's mode and a verdict of
HBA, RAID or unknown; a drive a controller hides is not seen. See
[What the audit records](IPXE.md#what-the-audit-records).

## Provisioning

### Netboot protocols

Status: implemented. DHCP and TFTP deliver the iPXE binaries; everything after
them is HTTP. See [iPXE served by the IPS](IPXE.md#what-is-built).

### Image to disk or RAM root

Status: implemented for cluster nodes. The node root is in RAM and nothing
persists on the node; a node is rebuilt by rebooting it. Planned: the bootstrap
layer of a disk host is the one image deployed to a disk, by the IPS. See
[The bundle](BUNDLE.md#the-bundle).

### OS coverage

Status: implemented. NixOS 26.05 and Alpine 3.24, both as an unmodified
distribution starter plus a package repository held on the IPS. Alpine has been
shown on nested nodes, not on a physical machine. The bootstrap layer of a
disk host is not a node system and has no node adapter. See
[Stock starter and package repository](STARTER.md) and [Alpine](STARTER.md#alpine).

### RAID configuration

Status: not applicable by design. HPS does not configure hardware RAID. Disks are
presented plainly (a controller in HBA mode) and redundancy is built above the
controller, with ZFS pools and mirrors across storage hosts. See
[What the audit records](IPXE.md#what-the-audit-records) and
[Workloads](WORKLOADS.md).

### BIOS configuration

Status: absent. HPS reads firmware identity in the audit and changes no BIOS
setting.

### Firmware update

Status: absent. No firmware is flashed on a node.

### BMC protocols

Status: partial. Drivers exist for HPE iLO, Dell iDRAC, generic Redfish, IPMI, a
switched outlet and a manual fallback, chosen from the audit. Only the iLO driver
is proven on a real machine; the others are tested against stand-ins. See
[Drivers](BMC.md#drivers) and [Proven live, and not](BMC.md#proven-live-and-not).

### Storage layout choice

Status: absent. Each storage host holds one ZFS pool, and guest disks are mirrors
across storage hosts; the layout is not chosen per machine. See
[Workloads](WORKLOADS.md).

### Guests and workloads

Status: implemented. A workload is a named set of VMs with mirrored disks, defined
in a file and started, stopped and destroyed with one tool. See
[Definition](WORKLOADS.md#definition).

### Guest access keys

Status: implemented for a disk-booted VM. Public keys listed in a workload
definition reach the guest through its cloud-init seed, for the image's default
login user. A network-boot VM is not affected. See
[Access keys](WORKLOADS.md#access-keys).

### Custom steps

Status: implemented. Every node action is a script in the node bundle, run through
an allowlist; an operator changes an action or adds a script and refreshes the
bundle on running nodes. See [Operating it](BUNDLE.md#operating-it).

## Erasure on release

### Erase on release

Status: planned. Releasing a machine clears no data; creating a pool clears only
labels. Planned: an erase step per device class runs as an allowlisted node action
when a machine is released.

### Overwrite

Status: planned. Planned: a full-device overwrite step, used where no hardware
method exists.

### ATA secure erase

Status: planned. Planned: the drive's own erase command, issued by the erase step.

### NVMe sanitise or format

Status: planned. Planned: the drive's sanitise or format command, issued by the
erase step.

### Cryptographic erase and SED

Status: partial. The pool key can be deleted by hand, and without it the pool
cannot be unlocked. Planned: erasure by destroying the key, tied to the key store
so that decommissioning removes the key. See
[Storage and workloads through the operator API](OPERATOR.md#storage-and-workloads-through-the-operator-api).

### Method per device

Status: planned. Planned: the audit probes each device's class and a policy maps
the class to a method.

### Fast metadata only mode

Status: implemented. Creating a pool with `--wipe` clears the ZFS label and the
filesystem signatures of the named disks. This is metadata only and is not an
erase. See
[Storage and workloads through the operator API](OPERATOR.md#storage-and-workloads-through-the-operator-api).

### Verification

Status: planned. Planned: a read-back step per method, sampled or full.

### Failure handling

Status: partial. A storage run stops at the first failing step, records the
outcome and can be run again. There is no quarantine state for an unfinished
erase. See [ADR 0005](adr/0005-storage-role-driver.md).

### Hidden areas HPA and DCO

Status: absent. Hidden drive areas are neither detected nor erased.

### RAID controllers

Status: not applicable by design. Controllers must present plain disks; a
controller in RAID mode is reported as not acceptable, and drives it hides cannot
be used or erased. See [What the audit records](IPXE.md#what-the-audit-records).

### Standards claimed

Status: absent. HPS claims no erasure standard.

## Evidence and certification

### Per-device record

Status: planned. There is no per-disk result. Planned: one record per machine and
disk, written by the erase and verify steps.

### Certificate

Status: planned. Planned: a certificate is generated from the signed per-device
record.

### Signing

Status: planned. Planned: the evidence record is signed with a key that the
installation holds.

### Tamper evidence

Status: planned. Planned: records are hash-chained, signed and copied off the
boot server.

### Central store

Status: partial. The registry on the boot server holds each host's state and audit;
there is no evidence store. See [Registry keys](REGISTRY-KEYS.md#host-keys).

### API and export

Status: partial. The operator tools print JSON, and `hps-log` and
`hps-onboard show` give readable and JSON output; there is no evidence export
format. See [Reading the logs](LOGGING.md#reading-the-logs-hps-log).

### Link to hardware identity

Status: partial. The audit record is tied to a host; log lines are not tied to a
serial, and the record is deleted when the host is forgotten. Planned: a store keyed
on serials (see [History across uses](#history-across-uses)).

### Operator identity in record

Status: partial. Every operator run is logged with the operator, script and
arguments; other events carry the host but no person. See
[What goes where](LOGGING.md#what-goes-where).

### Retention

Status: partial. The audit log is kept 14 days and the event log 365 days by
default, each set by a cluster key; there is no stated retention for evidence
records. See [Rotation and retention](LOGGING.md#rotation-and-retention).

### Certifications held

Status: absent. HPS holds no certification. Its security policy and threat model
are published; see [Security](SECURITY.md).

## Media encryption and key custody

### Encryption at provision

Status: implemented. Every pool is created with a ZFS native encrypted dataset
(`aes-256-gcm`) and every guest disk sits under it; encryption cannot be skipped.
See [Storage and workloads through the operator API](OPERATOR.md#storage-and-workloads-through-the-operator-api).

### Key custody

Status: implemented. Pool keys are held on the boot server in root-only files, are
never in the registry, an image or a log, and are not kept on the node. Planned:
network-based keys, held by key servers on other hosts, protect the boot server's
state, which holds every pool key. See
[Trust boundaries](SECURITY.md#trust-boundaries) and [Keys](adr/0005-storage-role-driver.md#keys).

### Key release at boot

Status: implemented. After a node pairs, the boot server sends its pool key as run
input over mutual TLS and the node loads it into memory; the key is never an
argument or a file on the node. See [Keys](adr/0005-storage-role-driver.md#keys) and
[After pairing](adr/0005-storage-role-driver.md#after-pairing).

### TPM or Tang

Status: planned. The boot server is the single trust root and holds the keys
itself. Planned: Tang key servers advertised on the LAN, with Clevis wrapping the
key of the boot server's state under a threshold policy.

### Per-tenant keys

Status: partial. One key per host and pool, shared by every tenant on that
storage host; there is no key per tenant. See
[Keys](adr/0005-storage-role-driver.md#keys).

### Crypto erase link

Status: partial. Key deletion is a manual command and the key outlives the pool.
Planned: key deletion tied to the key store and to decommissioning (see
[Cryptographic erase and SED](#cryptographic-erase-and-sed)).

### Secrets store

Status: partial. Keys are root-only files (directory 0700, files 0600) on the boot
server, not encrypted at rest. Planned: the key store sits on the boot server's
state, which the network keys protect. See
[Trust boundaries](SECURITY.md#trust-boundaries).

### Backup encryption

Status: planned. Planned: snapshots of the encrypted pools are sent as raw
encrypted streams, so the receiving host never holds pool keys.

## Partitioning and tenancy

### Machine admission

Status: implemented. A machine is held, audited, assigned and then paired. An
unknown MAC boots only the read-only audit image; a person assigns a role and
profile; pairing is approved only against registry state, a time window and the
request's source address; a pool key goes only to a paired node with a recorded
pool. A held machine can pair automatically and the check rests on network
position. See [Node identity at boot](SECURITY.md#node-identity-at-boot) and
[ADR 0002](adr/0002-ctrl-exec-enrolment-trust.md).

### Operator roles and tenant-scoped credentials

Status: partial. Operator credentials are implemented and apply to the whole
cluster; projects are labels. Planned: credentials scoped to a tenant and a set of
verbs, checked by the operator API's authorisation hook. See
[Operator credentials](OPERATOR.md#operator-credentials).

### Network isolation

Status: partial. Named networks, VLAN-aware bridges and VXLAN workload networks
exist, and a VXLAN network is made and removed at run time by the operator and, within its allocation, by a tenant
([segment verbs](TENANTS.md#segments)); a guest's MAC and address are not bound on the bridge. See
[A VM on a vxlan network](WORKLOADS.md#a-vm-on-a-vxlan-network) and
[Cluster configuration](CLUSTER-CONFIG.md#network-layout).

### Guest confinement

Status: implemented. Every guest runs as an unprivileged QEMU process under
seccomp and an enforced AppArmor profile of its own; a compute node refuses to
start guests unconfined. See [Guest confinement](CONFINEMENT.md) and
[Guest confinement](SECURITY.md#guest-confinement).

### Storage separation

Status: partial. One zvol per guest disk, exported over iSCSI to one initiator by
name; there is no CHAP and no key per tenant. See
[Workloads](WORKLOADS.md).

### Placement across hosts

Status: partial. A tenant's allocation may name several compute hosts and HPS chooses the host of each machine when the tenant defines it:
the host with the fewest of the tenant's machines, then the most free memory, then by name, among the hosts that are paired, not powered
off, not draining and with room; an `apart_from` list keeps a machine off the hosts of named workloads of the same tenant. The choice is made
once. Nothing moves a machine by itself afterwards. The operator moves a stopped workload whose disks are all on storage hosts with
`hps-workload move`, to a host the same rules allow ([Move a stopped workload](WORKLOADS.md#move-a-stopped-workload)); migration of a
running guest is warm, with a pause, by `hps-workload migrate` ([Migrate a running workload](WORKLOADS.md#migrate-a-running-workload)); there is no live migration without a pause. See [Several compute hosts](TENANTS.md#several-compute-hosts).

### Labels on hosts

Status: partial. A host carries labels, `name` or `name=value`: some the audit derives from facts it already records (`gpu=<model>`, one for each model of
display-class device of a GPU vendor in the PCI list) and some the operator sets (`hps-onboard label-add`, for a capability or a
place such as `location=rack-a`). A tenant's allocation lists the labels it may ask for (`hps-tenant-admin set --label`), a
definition names the labels it needs (`needs`), and placement picks only hosts that carry them. A label is checked at define and by `hps-workload move`; changing
one later moves and stops nothing. Passing a device into a machine is not built, and the audit derives `gpu=<model>` only. See
[Labels](TENANTS.md#labels).

### Quotas

Status: partial. CPU, memory and disk I/O limits per guest; a disk's throughput
limit can be changed without destroying the workload. See
[Resource limits](WORKLOADS.md#resource-limits).

### Residual state between tenants

Status: partial. A node root in RAM leaves nothing on the node; a guest's disk is
not erased when it is destroyed (see [Erase on release](#erase-on-release)). See
[Image to disk or RAM root](#image-to-disk-or-ram-root).

### Nested instances

Status: partial. An IPS runs as a container on a container host of another
cluster and receives its files from it; the boundary an inner instance may reach is
not tested. See [A cluster IPS on a CNH](CONTAINER-HOST.md#a-cluster-ips-on-a-cnh).

## State beyond the disks

### BIOS or firmware reset

Status: absent. Firmware state is neither compared nor reset between uses.

### BMC credentials reset

Status: absent. BMC credentials are stored per host and set by an operator; they
are not reset between uses. See [Credentials](BMC.md#credentials).

### Secure boot keys

Status: absent. Secure Boot is off and no keys are managed. See
[Out of scope: Secure Boot](IPXE.md#out-of-scope-secure-boot).

### TPM clear

Status: absent. No TPM state is cleared.

### Boot order

Status: partial. The next boot can be set to the network through the BMC; a
persistent boot order is set by hand. See [CLI](BMC.md#cli).

### Known-clean state gate

Status: partial. A held machine boots only the read-only audit image and shows disk
signatures; nothing certifies a machine as clean before it is assigned. See
[Audit admission](IPXE.md#audit-admission-ips-16).

## Trust in the provisioning path

### Secure boot of nodes

Status: not applicable by design. The iPXE binaries are unsigned and Secure Boot is
off, because the boot path is protected by isolating the provisioning network (a
dedicated segment) and whoever controls the boot server controls the cluster. See
[Out of scope: Secure Boot](IPXE.md#out-of-scope-secure-boot) and
[Trust boundaries](SECURITY.md#trust-boundaries).

### Signed images

Status: partial. Hashes of the starter, packages and pins are checked on the boot
server; a node does not verify what it boots, and the bundle is not signed. Upstream
package signatures are kept. See [Manifests](STARTER.md#manifests) and
[What the IPS serves](BUNDLE.md#what-the-ips-serves).

### HTTPS boot

Status: not applicable by design. The boot files are served over plain HTTP,
because the boot path is protected by isolating the provisioning network and
whoever controls the boot server controls the cluster. See [What the IPS serves](BUNDLE.md#what-the-ips-serves).

### Enrolment authentication

Status: partial. A node is held until it is assigned and pairs within a time window
against registry state; there is no operator approval before pairing. See
[ADR 0002](adr/0002-ctrl-exec-enrolment-trust.md).

### Attestation

Status: absent. A node proves nothing about its software or hardware.

### Control-plane transport

Status: implemented. Node commands run over mutual TLS with per-node certificates
issued by the IPS's own CA; operator tokens are stored as hashes. See
[Trust boundaries](SECURITY.md#trust-boundaries) and
[Operator credentials](OPERATOR.md#operator-credentials).

### Hardening claim

Status: partial. A threat model and a vulnerability disclosure policy are
published; HPS claims no hardening profile or certification. See
[Threat model](SECURITY.md#threat-model-stride).

### Second DHCP server detection

Status: implemented. The IPS probes the provisioning network for another DHCP
server and raises an issue naming its address and MAC; it reports and changes
nothing. See [DHCP guard](DHCP-GUARD.md).

## Operations

### API

Status: implemented. The operator API is ctrl-exec's own API over TLS, with token
authentication. See [The operator API](OPERATOR.md#the-operator-api).

### CLI

Status: implemented. `hps-op` and the operator tools. See
[Quick Reference](QUICKREF.md).

### User interface

Status: partial. A read-only browser view of each cluster, its machines and its
self-check exists; it has no login. Planned: a full interface that also runs the
operator verbs. See [A read-only browser view](OPERATOR.md#a-read-only-browser-view).

### Audit log

Status: partial. Every operator run is logged with operator, source, script and
arguments; ctrl-exec logs each node run without its arguments. See
[What goes where](LOGGING.md#what-goes-where).

### Monitoring

Status: implemented. A monitor runs checks on every node and on the IPS, raises
issues in a register and writes events and metrics. The register opens issues for
a host that stays unreachable, for a failed pairing and for disk usage. See
[Resource monitoring](MONITORING.md) and [Issue register](ISSUES.md).

### Boot reliability

Status: implemented. The IPS refuses to start a network-boot guest or power a node
while its boot services do not answer, and can reset a node whose boot stalls. See
[Boot reliability](BOOT-RELIABILITY.md).

### Multi-site

Status: partial. Each cluster has its own IPS and is managed only through it;
clusters nest, and there is no federation across them. See
[Fractal](OPERATOR.md#fractal).

### Scale reported

Status: partial. Exercised on one physical server and on nested clusters; no large
deployment is reported.

### Support

Status: partial. Maintainer support only, on a best-effort basis; there is no
commercial support. See [Coordinated vulnerability disclosure](SECURITY.md#coordinated-vulnerability-disclosure).

### Pricing

Status: implemented. Free software with no licence key. See
[Licence](POLICY.md#licence).

### Software bill of materials

Status: partial. A CycloneDX file is generated from the tree's own declarations,
the flake lock and the starter package lists, and a test fails when the committed
file drifts from them. The boot server image's packages and the node image module
packages are not in it. See
[Artefacts this regime requires](POLICY.md#artefacts-this-regime-requires).

## Availability

### Control-plane high availability

Status: partial. The control plane is the IPS (DHCP, TFTP, HTTP and DNS for the
boot, the registry, the key store, the dispatcher and the operator API). It floats
([ADR 0013](adr/0013-the-boot-server-floats.md)): it can be started on more than
one layer host and runs on one, the active instance. The others are warm: their
container is stopped, and the state, the code, the resources and the image are
kept current by the active instance. Instances find each other by a signed beacon
on the segment. A warm instance takes over by itself when the active one is gone,
and a lone host waits and checks the upstream router before it starts. A person
can move the active instance (`hps-bootstrap ips-float HOST --move`), hold a
warm instance back, and release it. The switch is off by default
(`hps-bootstrap ips-float HOST --enable`). OpenSVC takes no part
([ADR 0012](adr/0012-opensvc-leaves-the-design.md)).

Built and proven on a nested test cluster: a hard stop of the active host with a
warm one taking over, a planned move, and the stopped host returning as warm. The
meeting of two active instances is covered by tests only. The real lab runs one
instance on its DL360 and has no second copy of the state, so it has no failover
yet. Not built: the disaster recovery host, backup, and a fence of a host that is
not answering.

### Without the boot server

Status: implemented. A running node and its guests carry on when the IPS stops,
because it is not in the data path. A node that is down cannot reboot, pair or
receive its pool key until the IPS is back, and DHCP, DNS, the operator API and
monitoring are unavailable meanwhile. See
[Boot reliability](BOOT-RELIABILITY.md#about-this-page).

### Storage mirroring and resync

Status: implemented. Each guest disk is a mirror of two legs, one on each of two
storage hosts, with a write-intent bitmap, so a returning storage host resyncs only
what changed. See [Workloads](WORKLOADS.md) and
[Losing a leg](WORKLOADS.md#losing-a-leg-an-outage-not-a-stall).

### Guest autostart

Status: implemented. After a host restarts and pairs, the IPS brings its storage
up and starts the guests recorded as running. See
[Guests after a host restart](WORKLOADS.md#guests-after-a-host-restart).

### Guest restart on another host

Status: planned. A guest on a dead compute host is not restarted elsewhere.
Planned: the IPS restarts it on another compute host once the dead host is fenced,
for example by revoking its access on the storage side.

`hps-workload move` is not this. It moves a stopped workload and refuses unless the old host answers and itself confirms that the guests are
shut off and hold none of their disks; a host that does not answer is the fenced case, which the verb does not handle and cannot be forced
to. No fence, no revocation of a host's access and no automatic restart exist. See
[Move a stopped workload](WORKLOADS.md#move-a-stopped-workload).

### Self-booting disk hosts

Status: partial. A disk host carries a small bootstrap layer on a local boot disk,
deployed and kept current by the IPS (`hps-bootstrap deploy`; an in-place update
with trial, confirm and rollback), and starts from it with no boot server of its
own to wait for. The network boot is tried first and hands the boot back to the
disk. Built, and in use on the lab's DL360, which boots the layer from its SAS pair
since 11 December 2026. Not built: the disaster recovery host, which is to carry
the same layer.

### Cluster role on disk hosts

Status: implemented. A disk host runs its cluster role as host virtual machines on
the bootstrap layer (`hps-bootstrap host-vm-*`, through libvirt): the storage and
compute hosts, booting the stock starter from the boot server container on the same
host, with whole data disks handed to the storage host. In use on the lab's DL360,
which runs five host virtual machines and the tenants' guests above them since 11
December 2026. A single cluster virtual machine (`hps-bootstrap cluster-vm`) is
also built and was proved on a test host, not on the DL360.

### Cold start

Status: partial. A node boots from the IPS alone with no outside connection, and
its pool, exports and guests are brought back by the IPS from the registry. A layer
host starts the IPS from its own disks with no other boot server, opens its state
volume from the key servers, and its host virtual machines and guests follow: the
lab's DL360 restarted on 11 December 2026 and everything returned with no call from
outside. With more than one instance, a lone one starts after a wait and a check of
the upstream router, a returning one finds the active one and becomes warm, and when
two active instances meet the one with the newer state keeps running (the meeting is
covered by tests only). Not run: a cold start of a whole cluster in several orders
with measured times, and a cold start beside a second instance on the real lab. See
[Cold start](BUNDLE.md#cold-start).

### Stateless hosts

Status: implemented. Compute hosts hold no disk; guest disks live on the storage
hosts and reach any compute host over iSCSI, so a host is replaced without
migrating disks. A disk host's cluster role is stateless too, in a host virtual
machine on the layer, and only the pools persist. See
[Storage and compute](BUNDLE.md#storage-and-compute).

### Expansion without disks

Status: partial. A new compute host pairs from the IPS and needs no disk. A warm migration with a pause (`hps-workload migrate`) exists; live migration without a pause and a replace-host flow are planned: workloads move to a new host and the
old one is decommissioned. See
[Moving an assigned host to the starter, and back](STARTER.md#moving-an-assigned-host-to-the-starter-and-back).

### Backup

Status: planned. No snapshot, send or restore tool exists. Planned: snapshots of
the pools and the IPS state are sent to the disaster recovery host on a schedule.

### Disaster recovery host

Status: planned. Not built: it is the last component, activated by a person only
and never a float instance ([ADR 0013](adr/0013-the-boot-server-floats.md)).
Planned: a hardened disk host with the same bootstrap layer
receives raw encrypted snapshots and carries a complete copy of the IPS and its
state, and runs the boot server only in a rebuild started by a person, so that the
IPS and then every host can be rebuilt from it.

### Compact and scaled deployment

Status: partial. A host with both storage and compute roles exists today on the
stock starter, and a storage node and a compute node run side by side.
Planned: compact mode, where a disk host's cluster VM carries storage and compute
with tenant guests nested inside it, and scaled mode, where thin compute hosts are
added and disk hosts are dedicated to storage and the IPS.
