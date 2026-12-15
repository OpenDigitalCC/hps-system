# Implementor guide

What someone installing HPS has to provide and decide. This page collects it from
the documents that state each point; follow the links for the how. The status of
each feature is in `docs/FEATURES.md`: HPS is an alpha release, and where this
page names something as planned it does not exist yet.

## What you provide

Hardware
: One host runs the IPS as a container, in either of two ways: a layer host, which
  boots the HPS layer from its own disks and runs the IPS as a podman container under
  `hps-ips.service` (the lab's way since 11 December 2026), or a seed host, which runs
  it as a privileged Docker container (`README.md`, Hardware requirements;
  `FEATURES.md`, Deployment model). The IPS's `/srv`
  holds the four trees HPS uses: `hps-system`, `hps-config`, `hps-resources` and
  `hps-log`. The footprint of the IPS container is not measured
  (`FEATURES.md`, Minimum footprint), so size its disk for the images under
  `/srv/hps-resources` and for the logs, which have retention keys
  (`log_retention_days` and the others, `CLUSTER-CONFIG.md`).

Nodes
: Machines that boot from the network with UEFI PXE (`README.md`). A node runs from
  RAM, so its memory holds the starter, the bundle and the packages of its role as
  well as its work: measured on nested nodes, about 2,200 MiB on NixOS and about
  840 MiB on Alpine for the base plus the applications of a role
  (`STARTER.md`, What a starter node needs). A storage node also needs data disks,
  named by `by-id` path (`README.md`). Disk-bearing hosts are planned to carry a
  small bootstrap layer on a local disk and try the network first
  (`FEATURES.md`, Image to disk or RAM root).

Power control
: A node's BMC is how the IPS powers a metal node on and off and reads its console
  (`docs/BMC.md`). The BMC credentials are stored in the keysafe, never in the
  registry. The IPS power-cycles a boot-stalled metal node only when the cluster
  key `boot_stall_metal_reset` is `true` (default `false`).

Builder and site repository
: Pinned node images are built by `nix/build.sh` on an image builder node (role
  `BLD`, `docs/BUILDER.md`), whose local disk also holds the signed site
  repository that builds substitute from (`docs/REPOSITORY.md`). The repository
  host is the cluster key `repo_host`, which `hps-repo` requires. A builder that
  reaches the internet does so through the cluster key `egress_proxy`, if you set
  one.

## The provisioning network

PXE, DHCP and TFTP are unauthenticated by protocol: any host on the provisioning
segment can take a lease and fetch the iPXE payload. The mitigation HPS states is
network isolation: the provisioning network is a dedicated, isolated segment, not
the general LAN (`docs/SECURITY.md`, Trust boundaries 1). Related statements:

- The CGI boot manager and the JSON API identify a node by its MAC address, which is
  spoofable on the local segment, so they must never be exposed off the
  provisioning network (`docs/SECURITY.md`, Trust boundaries 2).
- A node is identified at boot by its MAC on the provisioning VLAN; the IPS looks
  it up in the registry. An unknown MAC boots only the read-only audit image, is
  held, and a person assigns its role (`FEATURES.md`, Machine admission;
  `docs/adr/0002-ctrl-exec-enrolment-trust.md`).
- The IPS probes the provisioning network for a second DHCP server and opens an
  issue naming it. It reports and changes nothing (`docs/DHCP-GUARD.md`). The
  cluster key `dhcp_guard_allow` lists the servers you expect besides the IPS.
- Every cluster is operated only through its own IPS (`docs/OPERATOR.md`,
  ADR 0009). The operator API listens with TLS only when the cluster key
  `operator_api_listen` names an address of the IPS; empty means no remote
  operator.
- A guest's MAC and address are not bound on the bridge (`FEATURES.md`, Network
  isolation).

## Repositories filled beforehand

HPS works with no connection to the internet once its repositories are filled
(`README.md`, Principles). Filling is the step that reaches upstream, unless it is
fed from a mirror, a local tree or carried files (`FEATURES.md`, Air-gapped
operation; `docs/STARTER.md`, The verb):

- The starter and package repository, per OS and release (NixOS 26.05, Alpine
  3.24): `hps-starter sync <os>` while upstream is reachable. After that the IPS
  boots nodes and gives them packages with no upstream (`docs/STARTER.md`).
- The pinned node images: built with `nix/build.sh` and published under
  `hps-resources/nixos/<pin>/<profile>/` (`README.md`).
- The site repository, on the builder's disk, for building a node with no
  upstream (`docs/REPOSITORY.md`).
- Guest images, held as files under the IPS (`FEATURES.md`, Air-gapped
  operation).
- A nested IPS is seeded from its parent by the bootstrap manifest, which does not
  carry the starter by default; the parent hands it over (`docs/STARTER.md`, A
  nested IPS with no upstream).

An end-to-end build and rebuild of a nested cluster with the outside connection
closed is planned (`FEATURES.md`, Air-gapped operation).

## Cluster configuration you must decide

A cluster is configured by a fixed list of keys (`hps-cluster-config questions`;
`docs/CLUSTER-CONFIG.md`, the Catalogue). Four are required; the first three
have no default:

| Key | What you decide |
| --- | --- |
| `DESCRIPTION` | The cluster's name. |
| `network_dhcp_iface` | The interface the IPS listens on for boot requests. |
| `network_dhcp_cidr` | The IPS's address and prefix on the provisioning network. |
| `network_dns_domain` | The cluster's DNS domain (default `cluster.local`, but required). Every host's name is `<hostname>.<domain>` (`docs/NAMING.md`). |

These have a default that is only the value HPS uses if you do nothing; decide them
against your own network and your switches:

| Key | Default | Why it is a decision |
| --- | --- | --- |
| `network_dhcp_rangesize`, `network_static_start`, `network_static_end`, `network_reserved` | 100 addresses; the rest empty | The address plan of the provisioning network. |
| `network_storage_count`, `network_storage_base_vlan`, `network_storage_subnet_cidr`, `network_storage_mtu` | 2, 31, 24, 1500 | The storage networks and their VLANs; `9000` needs jumbo frames end to end. Derived keys are computed from these. |
| `network_layout` | empty | Workload networks (bridges, VLANs, VXLAN). Empty means none. |
| `network_min_link_mbps` | 1000 | The lowest audited link speed `net-up` accepts for a storage or transit network. |
| `network_time_upstream` | empty | Upstream time servers; the IPS serves time to the cluster itself. |
| `operator_api_listen` | empty | Whether remote operators can reach the IPS. |
| `repo_host`, `egress_proxy`, `repo_upstream` | empty, empty, `false` | Where builds come from. |
| `dhcp_guard`, `dhcp_guard_allow` | `report`, empty | Whether the IPS looks for a second DHCP server, and which servers are expected. |
| `monitor_disk_warn_pct`, `monitor_disk_crit_pct` | 80, 90 | When a full filesystem or pool is a warning and a critical issue. |
| `log_retention_days` and the `log_*_retention_days` keys | 7, 365, 30, 14 | How long logs, events, metrics and audit records are kept. |
| `storage_zvol_sync` | `standard` | `disabled` acknowledges guest writes at once; a storage host crash loses its last transaction group, and the other mirror leg has it. |
| `boot_stall_window_seconds`, `boot_stall_metal_reset` | 0 (off), `false` | Whether the IPS resets a boot-stalled node, and whether it power-cycles metal through its BMC. |

`hps-cluster-config apply FILE` takes the whole set from a file and validates it
before writing; `export` writes the current set in the same format. A secret is
never a cluster key (`docs/CLUSTER-CONFIG.md`).

## Security and operation to settle before use

- Credentials: operator credentials apply to the whole cluster; credentials scoped
  to a tenant and a set of verbs are planned (`FEATURES.md`, Operator roles and
  tenant-scoped credentials). The browser view is read-only and has no login.
- Keys and secrets live in the keysafe on the IPS, root-only; none is in an image,
  the registry or a log (`docs/SECURITY.md`, Trust boundaries 4).
- Erasure on release, signed evidence, per-tenant keys and Tang or TPM key release
  are planned, not built (`FEATURES.md`). Releasing a machine clears no data; creating
  a pool clears only labels.
- Backup: the IPS state is the directories bound at `/srv`. A disaster recovery host
  and backup are planned (`README.md`, Mission; `FEATURES.md`); there is no export or
  restore verb for the IPS yet.
- Logs and monitoring: where each service logs is `docs/LOGGING.md`; the monitor
  and the checks are `docs/MONITORING.md`; faults the IPS found and what it healed
  are `docs/ISSUES.md`.
- Vulnerability reports: `docs/SECURITY.md`. The regime HPS is declared under is
  `docs/POLICY.md`; it is re-declared if a cluster carries someone else's workload.

## Where to go next

`README.md` (the NixOS nodes sequence: bootstrap, build, power on, assign),
`docs/OPERATOR.md` (operator access), `docs/CONTAINER-HOST.md` (running an IPS as
a guest of another cluster) and `docs/QUICKREF.md`.
