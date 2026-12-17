---
title: "Cluster launch"
subtitle: "A cluster from a definition file: stages 1 to 3"
brand: plain
---

# What it is

`hps-cluster-launch` takes a boot server from nothing to a cluster whose compute hosts are assigned, paired and have their
networks up, and whose storage-class machines are layer hosts that run a storage host VM with a pool, from one definition
file. It runs the verbs a person runs by hand, in the order a person runs them, and waits for the machines between them. It
writes nothing to the registry itself: every change is made by a product verb.

Stage 1
: The boot server's address, the cluster, the machines that boot from it, their roles and their networks (steps 1 to 9).

Stage 2
: The storage-class machines (role `sch-layer`). Each becomes a layer host on its boot disk (type BSL), runs a storage
  host VM that holds the data disk whole, and the VM has a ZFS pool (steps 10 to 16).

Stage 3
: The boot server moves to the layer hosts and floats between them (steps 17 to 21). This is what the service address
  below is for. It needs at least two `sch-layer` hosts with state volumes and a service address; without them the
  steps are skipped and the launch says why. `launch.move = no` skips them as well.

The sequencer is `bin/hps-cluster-launch`, its logic `lib/perl/HPS/ClusterLaunch.pm`. The menu reaches it through
New cluster, Launch from a definition file (`docs/OPERATOR-MENU.md`). It is a local route: the path of a file does not pass
the plain-token rule of the operator API, and there is no API form of it.

# Commands

`hps-cluster-launch FILE`
: Runs the 21 steps. A launch that stopped resumes at the step that failed.

`hps-cluster-launch FILE --check`
: Step 1 only: reads the file, checks every key, asks the New cluster check (`cluster-bootstrap.sh --check`) about the
  answers, and checks that the operating systems and the audit image the file needs are held. Writes nothing and
  records nothing.

`hps-cluster-launch FILE --dry-run`
: Runs every step with reads only. A step that would write prints `would run: VERB`. `assign` has no dry run of its
  own: its full command is printed as `would run (assign has no dry run)`. `net-up` runs with its own `--dry-run`. The
  stage 2 verbs `deploy`, `host-vm-add` and `create` run with their own dry run, and only once the machine is far enough
  along for them to answer; before that the command is printed. No verb that changes something is run. Records nothing.
  A dry run goes through every step it is asked for. On blank machines (offered, not yet adopted or audited) a later step
  needs what an earlier step of the same run would bring about: step 4 says `would run: hps-onboard adopt MAC` and step 5
  `would wait up to N seconds for the audit of`, so step 10 says `MAC: is OFFERED; a storage-class machine must be adopted
  and audited (HELD) first, which step 5 would do: would be checked once step 5 has run`, describes what it would add and
  goes on. Steps 11 to 16 say what they would do for a layer host that does not exist yet, and steps 17 to 21 read nothing
  that a blank cluster lacks. A fault that no earlier step of the run would put right stays a failure (a machine that is
  offered with `adopt = none`, or a dry run that starts at step 10 with `--from-step`) and ends the dry run with exit 1.

`--from-step N`, `--to-step N`
: Run the steps from N, to N. N is a number from 1 to 21 or the name of a step (`--from-step deploy`). The steps before
  `--from-step` are taken as done.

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

`hps-cluster-launch FILE --detach [--continue] [--restart]`
: Starts the launch as a process of its own, in a session of its own, with its output in `LAUNCH_DIR/NAME.log`, and returns
  at once with exit 0. Exit 3 when a launch of the cluster runs already, or when the launch would refuse (nothing to
  continue, a changed file). Exit 2 for a file with faults. See "From the Console".

`hps-cluster-launch FILE --status`
: Prints the progress of the launch of the file's cluster: running or ended, the steps, the end of the log. Reads only.

`hps-cluster-launch --define FILE [--replace] [--set KEY=VALUE ...] [--machine MAC=CLASS[,name=N][,address=A] ...]`
: Writes a definition file from decisions. KEY is a key of the cluster or `pool`; CLASS is `compute` (role `tch`), `storage`
  (role `sch-layer`) or `ignore`. An existing file needs `--replace` and is kept as `FILE.previous` (exit 3 without it). The
  text is checked by the parser of this document first; a fault writes nothing (exit 2).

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

`launch.wait_deploy_boot`
: How long step 11 waits for a storage-class machine to boot the deploy image and pair. 1 to 86400. Default 900.

`launch.wait_disk_boot`
: How long step 12 waits for a layer host to run from its disk. 1 to 86400. Default 900.

`launch.wait_vm`
: How long step 15 waits, for each of its three waits, for the storage host VM to be offered, to be audited and to pair.
  1 to 86400. Default 2700: on a nested test machine the VM's image fetch took over ten minutes.

`launch.key_server`
: A key server for the state volumes of the layer hosts that is not a layer host: `http://ADDRESS:PORT` or `http://NAME`,
  several separated by spaces, or the key given more than once. It is added to the other layer hosts in `state-key H
  servers`. A file with exactly one storage-class host needs it: a host is never its own key server, and `--check` refuses
  the file without it.

`launch.key_server_port`
: The port the layer hosts are key servers on, 1024 to 65535. Default 7500.

`launch.wait_services`
: How long a launch waits for the services to answer when the record says they were started (step 3 skipped as done
  earlier). 1 to 86400. Default 180.

`launch.move`
: `yes` or `no`. Whether stage 3 moves the boot server to the layer hosts. Default `yes`.

`launch.operator_credential`
: The file step 17 keeps the credential named `launch` in: an absolute path; the directory is made with mode 0700 and the
  file has mode 0600. Default `/srv/operator/NAME-launch.cred`, NAME being the cluster name.

`launch.boot_bridge`
: The bridge the boot server's container runs on at the layer hosts, `br-NAME`. Default `br-prov`.

`launch.ips_image_archive`
: The id (hexadecimal, 6 to 64 digits) of the boot server image archive sent to the layer hosts. Default the newest one.

`launch.wait_warm`
: How long step 18 waits for every layer host to be warm and ready. 1 to 86400. Default 3600.

`launch.wait_takeover`
: How long step 19 waits for a layer host to answer on the service address after the stand-down. 1 to 86400. Default 600.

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

The keys below are stage 2 keys and are for the role `sch-layer` only.

`host.N.address`
: The IPv4 address of the layer host on the cluster network. Required: `--check` fails without it. The launch passes the
  addresses of all storage-class machines to the create step, which reserves them (`cluster-bootstrap.sh --reserve`, the
  cluster key `network_reserved`), so the allocator never gives one to another host. A cluster that exists without the
  reservation is listed at step 2 as a difference. A given twice address is refused. `hps-onboard add --ip` accepts an
  address whose only holder is `network_reserved`, and the address stays in `network_reserved` while the host holds it;
  an address held by another host, by the boot server, or by a DHCP reservation, a workload NIC or a lease is refused.

`host.N.boot_disk`, `host.N.data_disk`
: A by-id disk name (`virtio-SERIAL` for a virtio disk with a serial, `ata-...`), or the word `largest` or `other`. A
  name always wins. Not named: the boot disk is the largest disk and the data disks are the rest. The disks are read from
  the audit; a disk whose by-id name cannot be derived is refused with a message that asks for the name. A pool takes 1 to
  4 data disks.

`host.N.name`
: The name of the layer host, as for the other roles. Default `bsl-001`, `bsl-002` in the order of the file.

`host.N.vm_name`
: The name of the storage host VM on the layer host, 1 to 17 characters of a-z, 0-9 and `-`. Default `sch-1`, `sch-2`
  in the order of the file. The disks of the VM carry the serials `VMNAME-d1`, `VMNAME-d2`.

`host.N.vm_mac`
: The MAC address of the VM. Default: `52:54:00` and three bytes of the SHA-256 of the layer host's MAC, the same at every
  run. It is refused when another host of the registry holds it.

`host.N.vm_memory`, `host.N.vm_vcpus`, `host.N.reserve`
: The VM's memory in MiB (512 or more), its CPUs, and the memory the layer keeps for itself in MiB. Defaults: half of the
  audited memory rounded down to 512 and at least 1024; half of the audited logical CPUs and at least 1; the audited
  memory less the VM's less 1024 and at least 1024 (the product's own default of 8192 is too large for a small machine).
  The VM's memory, given or derived, must also be enough to network-boot the audit image. A virtual machine is not given
  the firmware layer (`docs/IPXE.md`), so the smallest size is twice the bytes of the audit image's `bzImage` and
  `initrd` (the firmware holds the downloaded copy and the EFI stub allocates a second one) plus 1,024 MiB for the
  kernel and the unpacked image, rounded up to 512 MiB. The launch reads the sizes from `hps-pins list --json`
  (`audit_bytes` of the latest pin, which `boot.json` records); when it cannot, it uses 3,072 MiB. A smaller size is
  refused with that number and the remedy: give `host.N.vm_memory` a larger value, or use a layer host with more memory
  (a layer host of 7,941 MiB gets 3,584 MiB by default).

`host.N.pool`
: The name of the pool. Default the cluster name. Any other name is created with `--allow-any-pool-name`.

A stage 2 key on any other role, and a `profile` or `os` on an `ignore` host, are refused.

# The steps

1. `check`
   : The file, the New cluster check, the operating systems (`hps-starter list --json`), the audit image
     (`hps-pins list --json`). A resource that cannot be read is a note, not a failure. Always runs. It also refuses a
     `host.N.vm_memory` below the smallest storage VM that boots the audit image (see `host.N.vm_memory`), in plain
     words with the remedy, in a dry run as well. The size a VM would get by default from its layer host is known only
     once the layer host is audited, so that case is refused at step 10 (and noted in a dry run), before anything is deployed.
2. `create`
   : With no cluster, `hps-menu-newcluster file-create --file=FILE --no-start`, with `--reserve=ADDRESS,ADDRESS` for the
     addresses of the storage-class machines. With the cluster of the file, nothing is changed; the settings that differ
     from the file are listed, an address of a storage-class machine that is not in `network_reserved` among them. With
     a different cluster, exit 3: a launch makes the cluster of its own file only.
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
   : Waits for each assigned machine to pair and to have a name, up to `launch.wait_pair_seconds`. Each wait line and the
     failure text give, for every machine not yet paired, what the boot server last saw of it, from `hps-onboard show MAC
     --json`: the state, the age of the last boot request (`last_boot_at`) against the assignment (`assigned_at`), and
     the pairing keys (`pair_fetch_at`, `pair_window_at`, `pair_failed_at`, `pair_reboots`). A machine with no boot
     request since the assignment is one to reset (it sits in the audit image or the firmware shell); a machine with
     recent boot requests and `pair_failed_at` is one whose pairing was refused.
9. `networks`
   : For each `tch` host, `hps-node net-up HOST --dry-run`, `hps-node net-up HOST` and `hps-node net-status HOST`.
10. `layer`
    : For each `sch-layer` host, in file order: the machine is HELD and audited by step 5. Its disks, memory and CPUs are
      read from the audit (`hps-onboard roles MAC --json`) and kept in the record, because `forget` takes the audit away;
      the disk names and the VM values are worked out before anything is changed, and refused with a message when they
      cannot be. Then `hps-onboard forget MAC` and `hps-onboard add MAC --type BSL --hostname NAME --ip ADDRESS`; the
      result is UNMANAGED. A host that has the type BSL already is skipped. `add` refuses (exit 3) a MAC already in the
      registry and an address another host holds; a launch that stopped between `forget` and `add` goes on with `add`.
      A machine at iPXE asks the boot server every 30 s, so a request can register it again between the `forget` and the
      `add`; the boot server now registers such a request as a new machine with a state (never a bare entry), and when
      `add` still says `already in the registry` for an entry with no type, the step runs `forget` and `add` again, at
      most 3 times, with a pause of 2 seconds. After the third refusal the step fails and says so. An entry found at the
      start of the step with no state and no type, for a machine the record says was forgotten, is forgotten and added in
      the same way.
11. `deploy`
    : For each layer host: `hps-onboard deploy-boot NAME`, `hps-onboard pair-open NAME --seconds 600`, then a wait, up to
      `launch.wait_deploy_boot` (while the host has not paired, another window is opened before the last one ends, every 540 seconds
      with the default poll, and each re-open is one line, `opened the pairing window of NAME again (600 seconds, open number N)`: a
      single window is at most 600 seconds, a limit of `pair-open` that is not lengthened, and a slow machine boots the deploy image
      after it), until the host has paired (`ctrl_exec_paired` is a positive number in `hps-onboard show
      NAME --json`) and `hps-bootstrap disk-show NAME` answers. No reset is asked for: a powered-on held machine boots the
      deploy image by itself at its next retry. Between step 10 and this `deploy-boot` the machine asks again and is
      held (`NAME is a layer host that is not deployed yet; waiting for its deployment`), never sent to its blank disk:
      `add` sets the host key `deploy_pending`, which the boot server holds until `deploy-boot --off` (step 12) removes it. When the wait ends the failure says to open the window again
      (`hps-onboard pair-open NAME`) and to reset the machine. Then `hps-bootstrap deploy --host NAME --boot-disk ID
      --data-disk ID --host-address ADDRESS/PREFIX --boot-nic-mac MAC --first-deployment --apply` (the prefix is that of
      `network_cidr`), which must print `DEPLOY done: restart this host from its disk`. A host whose `disk-show` shows a
      running slot is skipped.
12. `diskboot`
    : For each layer host: `hps-onboard deploy-boot NAME --off` (the boot manager now sends the host to its disk), and
      then the step restarts the host itself, so nobody does it by hand: `hps-node power-off NAME --restart` (an orderly
      shutdown and a reboot; it returns before the host goes down), or `hps-bmc reset NAME` when `hps-bmc status NAME`
      answers. Only a host that still runs from RAM is restarted: one whose `hps-bootstrap disk-show NAME` shows a running
      slot is left alone (so a launch that is run again does not restart a host that is up from its disk), and one that does
      not answer `disk-show` is taken to be restarting already. If the restart verb fails, the step fails with its output
      and the remedy: restart the machine by hand, look at its console, and run the launch again. The step then waits, up to
      `launch.wait_disk_boot`, until `disk-show` answers with a line `running: slotN`. A dry run says `would restart NAME`.
13. `statevol`
    : The pool needs the state volume of the layer host: without it `hps-storage VMHOST create` exits 3 ("the key was
      created and is in the keysafe, but it was not confirmed on target ... within 120 s") and the boot server raises the
      issue `state-lag:NAME`. For all layer hosts together, a host that has its volume (`hps-bootstrap state-key H status`
      shows `luks2: yes`) being skipped: (1) `hps-bootstrap key-server H setup --port 7500`, skipped when `key-server H
      status` shows the socket active on that port (not run for a file with one layer host); (2) `hps-bootstrap state-key H
      servers http://ADDRESS:7500 ...`, the address of each other layer host and each `launch.key_server`; (3) `hps-bootstrap
      state-key H init`.
14. `hostvm`
    : For each layer host: `hps-bootstrap host-vm-add NAME VMNAME --mac MAC --memory MIB --vcpus N --order 10 --disk ID
      --reserve MIB --apply`, one `--disk` for each data disk. Skipped when `hps-bootstrap host-vm-list NAME` shows
      `HOST-VM name=VMNAME ... vm=running`. A MAC that the registry holds for another host is refused.
15. `storagevm`
    : For each layer host, the VM network-boots and is offered (the cluster offers new machines): the step waits until
      `hps-onboard offered --json` lists the VM's MAC, then `hps-onboard adopt MAC`, waits for its audit, runs
      `hps-onboard assign MAC --type SCH --profile STARTER --os OS` (the newest starter) and waits until the VM is paired
      and named. Each wait is bounded by `launch.wait_vm`. A VM that has the role SCH is skipped to the pairing wait.
      A VM that is adopted (HELD) and has no audit after a third of the audit wait (at least 120 s, never more than the
      whole wait) may be sitting in the firmware shell, as a VM does that booted an older boot server image: the launch
      then restarts it once through its layer host, `hps-bootstrap host-vm-stop NAME VMNAME --apply` and then
      `hps-bootstrap host-vm-start NAME VMNAME --apply`, says that it did so, and waits the rest of the time. A stop that
      fails is noted and the start is tried anyway; a failing start fails the step. A VM that still has no audit then
      fails the step as before. A VM that asked for its audit boot since it was adopted (its `audit_started_at` is
      newer than its `adopted_at`) is loading or running the audit image and is not restarted for want of an audit: the
      audit files are about 1.5 GB and a slow path (a nested test set) needs more than half an hour for them, so a
      restart would only throw the download away. The launch says so and waits the rest of the time; give
      `launch.wait_vm` a larger value where the download is slow. While it waits for such a VM the launch reads its
      console (`hps-bootstrap host-vm-console`, at the decision point and then at most once a minute). When the last
      lines show that the boot failed (the firmware shell prompt `Shell>` ends the console, or a `Could not boot` line
      has no download and no kernel output after it, as after `EFI stub: ERROR: Failed to load initrd`), the VM will
      not recover by itself: the launch restarts it through its layer host exactly as above, says so in one log line
      that quotes the console line it went by, and waits on. A console that shows a download in progress or a running
      kernel, or cannot be read, changes nothing. A VM is restarted this way at most twice in a run of the step; one
      that still has no audit fails the step, and the failure text says that the launch restarted it twice because its
      console showed a failed boot. The pairing wait has the same rule: a VM that has made no boot request since
      its assignment after a third of the wait (its `last_boot_at` is older than its `assigned_at`, as when its restart
      after the audit met a boot server that was away) is restarted once; one that asked is left alone. The dry run says what it would do (`would restart it once: ...`) and runs neither verb.
16. `pool`
    : For each storage host VM: `hps-storage VMHOST create POOL --disk virtio-VMNAME-d1 [--disk virtio-VMNAME-d2 ...]`.
      Skipped when `hps-storage VMHOST status --json` reports the pool. Status exits 3 with "pool 'NAME' is not imported"
      when there is no pool: that is no pool yet. A create that was tried before (its key is in the keysafe) is run again.
17. `operator`
    : Stage 3 begins. `operator_api_listen` is set to the service address when it is unset (another value fails the step:
      the moved boot server does not hold that address). `hps-operator-api-apply` makes the operator API listen there; it
      restarts `ctrl-exec-api` and does not restart the container. `hps-operator issue launch` writes the credential
      straight into the file `launch.operator_credential` (default `/srv/operator/NAME-launch.cred`; the directory is mode
      0700 and the file 0600). The credential is never printed, logged or recorded. When `hps-operator list` names `launch`
      and the file is missing or does not work, the credential is revoked and issued again. The step ends with the proof
      `hps-op --cred FILE hps-ips-check`, which must exit 0. When the API does not answer, or the issue says "no API
      certificate yet", the step fails with "restart the boot server container now, then run the launch again".
18. `warm`
    : For each layer host: `hps-node bundle-refresh`, `hps-bootstrap ips-net HOST --bridge BRIDGE --address
      SERVICE/PREFIX --service-address --apply` (`launch.boot_bridge`, default `br-prov`), `hps-bootstrap ips-image HOST
      [--archive ID] --apply` (`launch.ips_image_archive`; exit 4 means the image archive is not in `packages/cnh`: put it
      there with `hps-bootstrap image-import`), `hps-bootstrap ips-float HOST --enable --apply`, and `bundle-refresh`
      again. Then a wait, up to `launch.wait_warm` (default 3600 seconds), for `float: warm ready` on every layer host.
      The failure shows the last `float: missing code|image|resources` lines. A host that is `role active`, or switched on
      and warm ready, is skipped.
19. `cutover`
    : `hps-state freeze --reason cutover`, `hps-state push` (every target must hold the generation), `hps-state status`
      (it must say every target holds the frozen generation), `hps-bootstrap ips-standdown --apply`. From then on every
      call goes through `hps-op --cred FILE`. The step waits, up to `launch.wait_takeover` (default 600 seconds), for
      `hps-op --cred FILE --timeout 20 hps-ips-check` to exit 0, then runs `hps-state thaw` through it. When the wait ends
      the failure names the way back (`hps-bootstrap ips-standdown --resume --apply`, then `hps-state thaw`). The launch
      does not run the way back. A resume finds this boot server stood down already (the dry run of `ips-standdown
      --unfrozen-ok` prints `IPS-STANDDOWN already marked:`) and goes straight to the wait. When the state is not frozen
      and a layer host is `role active`, the step is done.
20. `float`
    : Through `hps-op`: exactly one layer host is `role active` and the others are `role warm` with `warm ready`. A warm
      host whose `ips-status` shows `unit: hps-ips.service activating restarts N` gets a warning that names the remedy
      (restart that host); it does not fail the step.
21. `report`
    : `hps-onboard list --all`, `hps-issues list` and the summary line of `hps-ips-check` (through `hps-op` once the boot
      server has moved), then each layer host with its VM and pool. After a move it names the active and warm hosts, the
      service address, the path of the credential file (the path only), how to reach the boot server
      (`hps-op --cred FILE TOOL`; this container stays stood down), and how to reach the HPS Console in a browser
      (`https://SERVICE-ADDRESS:8017`, account `hpsconsole`). The password of that account is held as a hash in the
      replicated state, so the moved boot server accepts the password of the one it replaces; a new one is made with
      `hps-op --cred FILE hps-console-password-reset` (docs/OPERATOR-MENU.md). The lines on what is left for a person are the
      fallback key server for the state volumes and the takeover test (power off the active host and check that another
      answers). Always runs.

Steps 17 to 20 are skipped, with the reason, when `launch.move = no`, when the cluster has no service address, or when the
file has fewer than two `sch-layer` hosts. `--check` names the same reason, or says where the boot server moves.

Every wait has a bound. A step that fails names the verb that failed and the end of its output, and the line
`launch stopped at step N name. Put it right and run the launch again: it resumes at step N.`

# The record and resuming

The record is `$HPS_CONFIG_BASE/launch/NAME.json` (default `/srv/hps-config/launch/NAME.json`, mode 0600). It holds the
SHA-256 digest of the file and the status of each step. A plain run resumes: a step recorded as done is skipped with
`done earlier`, and steps 1 and 21 always run. When step 3 is skipped as done earlier, the launch still probes
`hps-ips-check --boot-ready` (up to `launch.wait_services`) before the later steps, because a restarted container leaves a
window in which nothing answers. It does not probe once the cutover was begun. A launch that is repeated after it finished does nothing a second time.
Every step also skips the work that is already done when it is run again (a machine that is a layer host, a layer host
that runs from its disk, a VM that runs, a pool that exists).

The record also holds, for each storage-class machine, the disks, memory and CPUs of its audit (`stage2`).

Earlier record
: The record of the launch with 11 steps (the tenth was `stage2`, the eleventh `report`) is read. Steps 1 to 9 of it are
  kept. A step whose number now names another step is dropped, a launch that was finished is not finished any more, and
  the launch says so. It then goes on at step 10. The record of the launch with 17 steps (the seventeenth was `report`) is
  read the same way: steps 1 to 16 are kept, step 17 now names `operator`, so it is dropped and the launch goes on at 17.

File changed
: A file whose digest differs from the record is refused with exit 3. Run with `--restart` to discard the record, or with
  `--from-step N` to name the step to start at.

Failure
: The step is recorded as failed and the launch is not finished. Put the cause right and run the same command again, or
  use Continue a launch in the menu.

The record is written after every step (to a temporary file, then renamed over the record), so it is whole at every moment.
While a step runs, the record names it under `running` (its number, name and the time it began); the entry goes when the step
ends. Progress reads the record while the launch runs. A launch that is stopped in the middle therefore resumes after the last
step that ended.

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

# From the Console

The HPS Console (`docs/OPERATOR-MENU.md`, "Define and launch a cluster") defines and launches a cluster from the menu, in the
terminal or in a browser, with no command typed. A person may edit the file with an editor instead.

Define
: The form asks the cluster name, the DNS domain, the interface, the service address, the DHCP range size, the storage network,
  the pool name, and which machines are storage-class and which are compute-class. The machines come from the boot server:
  those it has seen, offered or held. A machine whose audit found disks for a pool is proposed as storage-class; the others as
  compute-class. A storage-class machine gets the name `bsl-001`, `bsl-002` in order and an address from the top of the part
  of the network that the DHCP range leaves free, going down. The form writes `BASE/launch/NAME.conf` (`/srv/launch/NAME.conf`)
  with `--define`. Every other key is a commented line with its default and a sentence on it. The file has `adopt = listed`.
  When the machines are not yet seen, the cluster alone is defined (see "The path" below).

Define again keeps the hand edits
: When `--define --replace` writes over an existing file, every setting that the old file has uncommented and that the form does
  not ask is carried into the new file as it was: the cluster keys the form does not ask, `adopt`, every `launch.*` key
  (`launch.key_server` once for each line), and, for a machine that is still listed under the same MAC, its `host.N.*` lines
  renumbered to the machine's new number (name, address, disks, pool, `vm_*`, `profile`, `os`, `reserve`). A carried line wins
  over the value the form would derive. A key the form asks (`name`, `dns_domain`, `interface`, `service_address`,
  `dhcp_range_size`, `storage_network`, `pool`) takes the form's value; a key a person gave with `--set` takes that value. The
  commented default line of a carried key is not written as well. The command prints one line for each carried setting
  (`kept from the file: launch.wait_vm = 5400`) and one for each dropped (`dropped from the file: ...`): a machine no longer
  listed, a storage-class line of a machine that is now compute-class, a key the form asked and left empty. The new text goes
  through the launch's parser before anything is written: a carried line it refuses fails the command with its message and the
  file stays as it was. A storage-class machine already in the file keeps its name and address in the menu.

The path
: A person follows these steps:
  1. Define the cluster. No machine is seen yet, so the file holds the cluster only.
  2. Launch. This creates the cluster and starts its services (steps 1 to 3 and the rest, with no machine to take).
  3. Power on the machines. They boot from the boot server and are offered.
  4. Define the cluster again. The form opens with the file's values and lists the machines seen, each with a proposed
     class; confirm or change the classes. Set Replace to yes (the form does this when it opens on a file).
  5. Launch. It goes on with the machines now in the file, with no Restart and no typed word.
  6. Progress, as often as needed; a launch that stops resumes with Launch.

Launch after a cluster-only launch
: The record of a launch holds the number of machines of its file (`hosts`) and a digest of the keys of the cluster
  (`cluster_digest`). A launch whose record was made from a file with no machine, with no failed step, goes on with a changed
  file that lists machines and has the same cluster keys: the record is replaced and the launch runs from step 1, and says
  `the recorded launch defined the cluster only; this launch goes on with the machines now in the file`. Steps 1 to 3 find the
  cluster as it is and change nothing (step 2 lists differences and changes none). Every other changed file is refused as
  before: a record with machines, a record with a failed step, a change of any cluster key (`name`, `network`,
  `interface`, `service_address`, `dns_domain`, the DHCP range, the storage network and the rest), a file that still lists no
  machine, and an earlier record that holds neither field. Step 2 does not refuse a change of settings itself; this rule
  does, by the digest of the cluster keys.

  The digest covers every key of the cluster that has a value, the keys the form does not ask too (`description`,
  `audit_max_concurrent`, `network`), and does not cover the `launch.*` keys, `adopt` or the machines. A second Define that carries
  those keys as they were therefore leaves the digest as it was, and a `launch.*` line added by hand between the two Defines does
  not change it. A cluster key changed by hand between them does, and the refusal names it, for example
  `(the cluster key changed: audit_max_concurrent)`. The record holds a digest of each key's value, never the value, for this.

Check the plan
: `--dry-run`.

Launch
: `--detach`. The launch survives the end of the menu, the terminal and the browser session. A launch that stopped is resumed
  by the same item.

Progress
: `--status`. While the launch runs it shows the steps that have ended (`ok`, `failed` or `skipped`, with their detail),
  marks the step that runs now as `running (for 40 s)`, and shows the steps after it as `waiting`. When the file has changed since
  the record, it names the changed cluster keys in the words of the refusal of Launch: `(the cluster key changed: KEY)`.

Restart
: `--detach --restart`, after a typed word and a confirm.

The log and the lock
: The detached launch writes its output to `LAUNCH_DIR/NAME.log`, beside the record `NAME.json`. A line `=== launch started
  TIME ===` (or `restarted`, which also begins the log anew) marks each start. A launch that writes holds an exclusive lock on
  `LAUNCH_DIR/NAME.lock` (`flock`) from its start to its end, and writes its process number in the file. The system drops the
  lock when the process ends, however it ends, so no stale lock is left. A second launch of the cluster, detached or in the
  foreground, finds the lock held and is refused with exit 3. `--check` and `--dry-run` take no lock.

The log holds what the launch prints: one line for each step with its detail, the verb and the end of its output for a failed
step, and the line `launch stopped at step N name. Put it right and run the launch again: it resumes at step N.` Progress
shows that block for the failed step, masks a value that follows a word for a secret, and says that Launch resumes there. No
credential is written to the file, the log or the progress view: the launch never prints one (step 17).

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
eligibility failure, the machines that already have a role, stage 2 (two storage-class machines, the resume after each
step, the state volume with two hosts and with one host that names a key server, each refusal and bounded wait, the defaults and the file's values, the reserved addresses, a record of 11 steps),
`--check`, `--dry-run` (the call log holds no write verb), the exit codes and `--save`. `scripts/tests/test_launch_01_service_address.bats` covers the
service address, the layout and the stand-down; `scripts/tests/test_launch_02_menu.bats` the menu. `t/605-cluster-launch-console.t`
covers `--define` (the file read back by the parser, `--replace`, a fault writes nothing), `--detach` (a real background
process, the refusal of a second start, the lock) and `--status`; `scripts/tests/test_launch_03_console.bats` covers the
Console's forms and helper.
