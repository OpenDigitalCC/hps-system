---
title: "Cluster launch"
subtitle: "A cluster from a definition file: stage 1"
brand: plain
---

# What it is

`hps-cluster-launch` takes a boot server from nothing to a cluster whose compute hosts are assigned, paired and have their
networks up, from one definition file. It runs the verbs a person runs by hand, in the order a person runs them, and
waits for the machines between them. It writes nothing to the registry itself: every change is made by a product verb.

Stage 1
: This page. The boot server's address, the cluster, the machines that boot from it, their roles and their networks.

Stage 2
: Not built. The storage-class machines (role `sch-layer`) become layer hosts, with a storage host VM and a pool.
  The keys `boot_disk`, `data_disk` and `address` are read and checked for syntax now, so a file written today keeps
  working; the launch reports each such machine as `stage 2: not built` and does not fail.

Stage 3
: Not built. The boot server moves to the layer hosts and floats between them. This is what the service address
  below is for.

The sequencer is `bin/hps-cluster-launch`, its logic `lib/perl/HPS/ClusterLaunch.pm`. The menu reaches it through
New cluster, Launch from a definition file (`docs/OPERATOR-MENU.md`). It is a local route: the path of a file does not pass
the plain-token rule of the operator API, and there is no API form of it.

# Commands

`hps-cluster-launch FILE`
: Runs the 11 steps. A launch that stopped resumes at the step that failed.

`hps-cluster-launch FILE --check`
: Step 1 only: reads the file, checks every key, asks the New cluster check (`cluster-bootstrap.sh --check`) about the
  answers, and checks that the operating systems and the audit image the file needs are held. Writes nothing and
  records nothing.

`hps-cluster-launch FILE --dry-run`
: Runs every step with reads only. A step that would write prints `would run: VERB`. `assign` has no dry run of its
  own: its full command is printed as `would run (assign has no dry run)`. `net-up` runs with its own `--dry-run`.
  Records nothing.

`--from-step N`, `--to-step N`
: Run the steps from N, to N (1 to 11). The steps before `--from-step` are taken as done.

`--continue`
: Resumes the recorded launch. Exit 3 when no unfinished launch is recorded.

`--restart`
: Discards the record and runs from step 1.

`--json`
: One JSON document in place of the progress lines: `result` (`done`, `failed` or `refused`), `steps[]` (each with `n`,
  `name`, `status`, `seconds`, `detail`), and for a failure `failed_step`, the `verb` that failed and the end of its
  output (`output_tail`).

`hps-cluster-launch --save FILE`
: Writes the running cluster as a definition file (below).

Exit codes
: 0 done. 1 a step failed. 2 usage, or a file that does not read. 3 refused: another cluster exists, the file
  changed since the recorded launch, or there is nothing to continue.

Progress is one line for each step, `step N name ... status (seconds) detail`, with indented notes under it. The status is
`ok`, `skipped` or `failed`. A wait prints a note every 30 seconds.

# The definition file

One `key = value` for each line, no quoting. A line that starts with `#` is a comment. An empty value is no answer. Spaces
around the key and the value are dropped. A key given twice, and a key that is not in this list, are refused with the line
number. All faults are reported, not only the first. New cluster, Save to a file writes the file with mode 0600. The commented example is
`operator-menu/examples/cluster.conf`; every key below is in it.

## The cluster

These are the answers of the New cluster form. Create from a file (New cluster) reads the same file and ignores the
`host.N.*`, `adopt` and `launch.*` keys.

`name`
: The cluster name, a DNS label of letters, digits and single hyphens. Required.

`description`
: Free text. Default: the name.

`dns_domain`
: The DNS domain. Default `cluster.local`.

`interface`
: The interface of this machine that faces the hardware. Its address and network are read from it. Required, or give
  `network` and `ips_ip`.

`network`, `ips_ip`
: The network `A.B.C.0/N` and the interface's own address, given together in place of reading them from the interface.

`service_address`
: The address the boot server answers on (A below). Empty: the interface's own address, which cannot move.

`dhcp_range_size`, `dhcp_range`
: The number of DHCP addresses (default 100, the last of the network), or an explicit `START-END`.

`storage_network`
: The storage network `A.B.0.0/N` (N 16 to 28), or `none`. Default `10.31.0.0/24`.

`storage_count`
: How many storage networks, 1 to 10. More than one needs a /24. Default 1.

`start_services`
: `yes` or `no`: start the services after creating the cluster. Default `yes`. The launch always starts them.

`onboard_new_machines`
: `offer` (an unknown machine waits to be adopted or ignored) or `audit` (it is audited at once). Default `offer`.

`audit_max_concurrent`
: How many audits run at once, 0 to 1000. Default 5.

## The launch

`adopt`
: Which offered machines step 4 adopts. `listed`: those that have a `host.N.mac`. `all`: every offered machine. `none`:
  you adopt them yourself. Default `listed`.

`launch.wait_audit_seconds`
: How long step 4 waits for the listed machines to appear, and step 5 for their audits. 1 to 86400. Default 900.

`launch.wait_pair_seconds`
: How long step 8 waits for the assigned machines to pair. 1 to 86400. Default 900.

## The machines

`host.N.mac`, `host.N.role` are required for each host. N is a whole number from 1; the hosts are taken in the order
they first appear in the file. A MAC address is written with colons, or as twelve hexadecimal digits, and is kept in lower
case. A MAC given twice is refused.

`host.N.mac`
: The MAC address of the machine's boot interface.

`host.N.role`
: `tch` (compute host), `cnh` (container host), `bld` (image builder), `sch-layer` (a storage-class machine, stage 2) or
  `ignore` (the cluster answers its boot requests with its own disk). A role left empty, as `--save` writes it for a held
  machine, is a fault: choose one. The plain word `sch` is refused: it names the storage host, which is stage 2.

`host.N.profile`
: The profile of the role. Default `STARTER` for `tch`, `CONTAINER_HOST` for `cnh`, `BUILDER` for `bld`.

`host.N.os`
: `ARCH:NAME:VERSION` of an operating system `hps-starter list` holds. Default the newest.

`host.N.name`
: The name the product gives the host (`tch-001`). It is checked after assignment and a difference is reported; the
  launch never forces a name.

`host.N.boot_disk`, `host.N.data_disk`
: Stage 2, `sch-layer` only. A by-id disk name, or the word `largest` or `other`.

`host.N.address`
: Stage 2, `sch-layer` only. The IPv4 address of the layer host on the cluster network.

A stage 2 key on any other role, and a `profile` or `os` on an `ignore` host, are refused.

# The steps

1. `check`
   : The file, the New cluster check, the operating systems (`hps-starter list --json`), the audit image
     (`hps-pins list --json`). A resource that cannot be read is a note, not a failure. Always runs.
2. `create`
   : With no cluster, `hps-menu-newcluster file-create --file=FILE --no-start`. With the cluster of the file, nothing is
     changed; the settings that differ from the file are listed. With a different cluster, exit 3: a launch makes
     the cluster of its own file only.
3. `services`
   : Probes `hps-onboard offered --json`; when it does not answer, runs `cluster-start-services` and waits up to 180
     seconds.
4. `offered`
   : Waits for the listed machines to appear, up to `launch.wait_audit_seconds`. Ignores those with the role `ignore`.
     Adopts according to `adopt`. A missing machine is named, with the advice to power it on.
5. `audit`
   : Waits for the audit of every adopted machine. A machine without one is named, with the advice to reset it.
6. `eligibility`
   : `hps-onboard roles MAC --json` for each machine that takes a role. A machine the audit rules out fails the step with
     the reason the audit gives. A launch has no override.
7. `assign`
   : `hps-onboard assign` for `tch`, `cnh` and `bld` hosts, in file order. A machine that already has the role is skipped.
     A machine that has a different role fails the step: a launch does not change a role.
8. `pair`
   : Waits for each assigned machine to pair and to have a name, up to `launch.wait_pair_seconds`.
9. `networks`
   : For each `tch` host, `hps-node net-up HOST --dry-run`, `hps-node net-up HOST` and `hps-node net-status HOST`.
10. `stage2`
    : Always skipped. Each `sch-layer` host is named with `stage 2 (layer host, storage host VM, pool): not built`.
11. `report`
    : `hps-onboard list --all`, `hps-issues list` and the summary line of `hps-ips-check`, then three lines on what is left
      for a person. Always runs.

Every wait has a bound. A step that fails names the verb that failed and the end of its output, and the line
`launch stopped at step N name. Put it right and run the launch again: it resumes at step N.`

# The record and resuming

The record is `$HPS_CONFIG_BASE/launch/NAME.json` (default `/srv/hps-config/launch/NAME.json`, mode 0600). It holds the
SHA-256 digest of the file and the status of each step. A plain run resumes: a step recorded as done is skipped with
`done earlier`, and steps 1 and 11 always run. A launch that is repeated after it finished does nothing a second time.

File changed
: A file whose digest differs from the record is refused with exit 3. Run with `--restart` to discard the record, or with
  `--from-step N` to name the step to start at.

Failure
: The step is recorded as failed and the launch is not finished. Put the cause right and run the same command again, or
  use Continue a launch in the menu.

`--check` and `--dry-run` write no record.

# The boot server address

`cluster-bootstrap.sh --service-address A` makes A the address the boot server answers on, in place of the address of the
interface itself. It is the address that later moves to the layer hosts, so the machines that boot from the cluster never
learn another. See `docs/CLUSTER-CONFIG.md`, "The service address".

# Saving a running cluster

`hps-cluster-launch --save FILE`, and New cluster, Save the cluster as it is to a definition file, write the running
cluster as a definition file: its settings (`hps-cluster-config show --json`), a `host.N` for each assigned machine with its
role and name, `role = ignore` for each ignored machine, and for each held machine an empty role under the comment
`# eligible roles: ...`, which the person fills in. An offered machine is a comment only. The file has mode 0600 and an
existing directory is not overwritten.

# Settings of the sequencer

These are for tests and for a slow boot server. None is needed in use.

`HPS_CLUSTER_LAUNCH_RUNNER`
: A program called with the verb and its arguments in place of the product. The tests use it.

`HPS_CLUSTER_LAUNCH_TREE`
: The tree the verbs are found in. Default the tree of the sequencer.

`HPS_CLUSTER_LAUNCH_WAIT_SECONDS`
: Overrides every wait, in seconds.

`HPS_CLUSTER_LAUNCH_POLL_SECONDS`, `HPS_CLUSTER_LAUNCH_NOTE_SECONDS`
: The time between two looks, and between two notes of a wait.

`HPS_CLUSTER_LAUNCH_VERB_TIMEOUT`
: The time a single verb may run, in seconds.

# Tests

`t/603-cluster-launch-file.t` reads the example file and every bad key. `t/604-cluster-launch-run.t` runs the sequencer
against a model of the product: the happy path, the resume after a failure at each step, the bounded waits, the
eligibility failure, the machines that already have a role, the storage-class machines, `--check`, `--dry-run` (the call
log holds no write verb), the exit codes and `--save`. `scripts/tests/test_launch_01_service_address.bats` covers the
service address, the layout and the stand-down; `scripts/tests/test_launch_02_menu.bats` the menu.
