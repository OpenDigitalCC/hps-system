# iPXE served by the IPS

Every node boot goes through iPXE, so its version is part of the HPS pin, not
of the IPS image's distribution.

## What is built

`flake.nix` builds iPXE from the pinned nixpkgs (`pkgs.ipxe`, overridden to
exactly three targets, no embedded script, no secret):

| File | Target | Used for |
|---|---|---|
| `snponly.efi` | `bin-x86_64-efi/snponly.efi` | UEFI clients: dnsmasq's first chain step |
| `ipxe.efi` | `bin-x86_64-efi/ipxe.efi` | UEFI NICs without SNP (kept in the TFTP root) |
| `undionly.kpxe` | `bin/undionly.kpxe` | BIOS clients |

`nix build .#ipxe` gives the three files and `ipxe.json` (version, file names,
nixpkgs rev); `checks.<system>.ipxe` builds the same output.

## What is published

`nix/build.sh` publishes the set with the pin:

    <pin>/ipxe/{snponly.efi,ipxe.efi,undionly.kpxe,ipxe.json}

`ipxe.json` adds `built_at`, `pin`, and `sha256` and `size` per file. The three
binaries are listed in `<pin>/SHA256SUMS` as `ipxe/<file>`, and every profile's
`boot.json` carries `ipxe.version`. `hps-pins verify` checks the `ipxe/` files
when the directory exists (a pin without one verifies as before); `ipxe/` is
not a profile directory.

## What the IPS serves

At bring-up `supervisor_populate_tftp` selects the latest pin's iPXE
(`<resources>/nixos/latest`), checks each file against its `ipxe.json` sha256
and copies it into the TFTP root. When the latest pin has no `ipxe/`, or a
file is missing or fails its hash, the image's own Debian iPXE is served
instead and the reason is logged (`supervisor_select_pin_ipxe`).
Restart the IPS after a new pin is built to serve its iPXE.

`hps-ips-check` reports `ipxe: pin <pin> <version>` or, for the fallback,
`ipxe: image <version>` as a WARN.

The DHCP chain is unchanged: dnsmasq hands `snponly.efi` (UEFI) or
`undionly.kpxe` (BIOS) to a non-iPXE client, and iPXE then fetches
`boot_manager.sh?cmd=init`.

## Offered and ignored machines

The cluster key `onboard_new_machines` (`offer` or `audit`; unset means `audit`) decides what an unknown MAC gets
(`docs/OPERATOR.md`, "Adopt, audit, role").

Offered
: With `offer` the machine is registered `OFFERED` and answered with the hold script that prints
  `HPS: <mac> is offered; waiting for the person to adopt or ignore it (retry in <s> s)`, sleeps
  `hold_retry_seconds` and chains `cmd=init` again. It is not audited and takes no audit slot. The hold script (also
  the answer of a `HELD` machine that has nothing to do) has no `exit`: a chain that fails, or that returns because the
  answer was empty or cut short (the boot server restarting), prints `HPS: asking the IPS again in <s> s`, sleeps and
  asks again, for ever. An `exit` there would end the iPXE script with success, the firmware would drop to its shell
  and the machine would never ask again.
  `hps-onboard adopt` moves it to `HELD`, which is the audit path below.

Fresh firmware after a hold
: A long hold loop leaves the firmware's memory used and fragmented: after about 24 rounds (12 minutes) two of five
  machines failed to load the 1.5 GB audit initrd (`EFI stub: ERROR: Failed to load initrd: 0x8000000000000009`,
  out of resources) and sat in the firmware shell. So a boot never follows a hold on the same firmware run. The
  hold script chains `cmd=init&held=1` with `--replace --autofree` (the image of each round is freed). A request
  with `held=1` is answered as any boot request is while the machine is still held or offered (the hold script).
  Once its state has moved on (adopted and an audit slot free, assigned, rescue, any other state) the answer is a
  short script that prints `HPS: <mac> has left the hold (...)`, sleeps 3 s and runs `reboot`. The next request
  comes from fresh firmware without `held=1` and gets the boot at once. If `reboot` returns, the script asks
  for the boot without `held=1`, so the machine still boots and cannot loop. An adopted machine's first request
  (no `held=1`: a machine that was never held, or one that has just restarted) is answered with the boot at once.
  An `IGNORED` machine is handed back to its disk as before, with no reboot: that loads nothing large. The
  `held=1` request is logged, and sets `last_boot_at`, as any boot request; the reboot answer sets no
  `audit_started_at` (the audit admission sets it when it admits, as before) and no `adopted_at`/`assigned_at`.

A failed boot restarts the machine
: Every boot script for a network boot of an image (the NixOS roles and the audit image, both stock starters, the
  Debian bootstrap image, the legacy Alpine install boot) ends in a failure label. `kernel`, `initrd` and `boot`
  each carry `|| goto bootfailed`, and the script ends with
  `:bootfailed`, `echo HPS: the boot failed; restarting in 30 s to try again`, an `imgfetch` of
  `boot_manager.sh?cmd=boot_failed` (`|| echo`, then `imgfree`), `sleep 30` and `reboot`; if `reboot` returns, a
  `chain --replace --autofree` of `cmd=init` asks the boot manager again, as the hold script does. A download or boot
  that fails (`Failed to load initrd`, `Could not boot image`) thus restarts the machine from fresh firmware instead
  of leaving it in the EFI shell. The boot manager logs each `cmd=boot_failed` and counts the failures in a row in the
  host keys `boot_failed_count` and `boot_failed_at` (the request changes nothing else and creates no host). The 5th
  failure in a row, and every 5th after it, writes an `HPS-ALERT` event (kind `boot`, state `boot-stalled`). The count
  ends when the machine's audit is stored or a booted image asks its first `get_remote_functions` or `node_bootstrap`
  (an `init` request does not end it: a restart after a failure asks `init` too), and the clearing event follows when
  the alert had been raised. No issue is opened.

The first request is retried
: The first request of a network boot comes from the DHCP filename, before any HPS script runs. iPXE asks the TFTP
  root for `autoexec.ipxe` before it does DHCP, and the boot server serves `tftp/autoexec.ipxe` (copied into the TFTP
  root with the loaders at every start). The script configures the network by DHCP and chains the filename DHCP gave,
  so dnsmasq stays the one source of the boot URL. When DHCP or the chain fails, or the answer names no filename, it
  prints one line, waits 10 s and tries again. After 180 failed attempts (30 minutes) it exits and the firmware goes on to its next
  boot option, so a machine with its own disk does not loop for ever.

A request during an assignment is answered with a retry
: `host_network_configure` writes the host key `assign_started_at` (epoch seconds) when it begins and deletes it when
  it ends, on every way out. While the key is younger than 120 s, an `init` request of that host is answered with an
  iPXE script that prints `HPS: this machine is being assigned; asking again in 5 s`, sleeps 5 and chains `init`
  again (a failed chain pauses and asks again). The host record is neither read nor written for that request, and one
  warning line names the host. A key older than 120 s is ignored. An `init` request that ends with no answer for any
  other reason is answered the same way with a 10 s pause, and a warning names the host.

Ignored
: A machine in `IGNORED` is answered with the way back to its own disk (the answer of an installed host): a header,
  `echo Handing back to the firmware to boot from disk`, `sleep 5`, `iseq ${platform} efi && exit 1 ||`, `exit`.
  Nothing is recorded per request and the log call-back is left out; one log line a day is written.

The boot request is the DHCP boot URL `boot_manager.sh?cmd=init` and carries no SMBIOS text, so an offered machine
shows its MAC, first-seen time and address until the audit. The record keys `offer_vendor`, `offer_product` and
`offer_serial` are filled only when a request carries `manufacturer`, `product` and `serial`.

The hardware labels the audit sets (`hw-virt`, `hw-disks=N`, `hw-nvme`, `hw-nic10g`) are rewritten at every
audit from the stored audit; the audit image itself is unchanged.

## Audit admission (IPS-16)

An audit image is large (about 1.5 GB with full firmware), so the IPS serves
only so many at once and a burst of new nodes does not compete with workloads.
The limit applies only to a held host that needs an audit (no audit stored, or
`hps-onboard reaudit`). An assigned host is never limited: its role image is
served at once.

- `audit_max_concurrent` (cluster key, default 2, 0 = no limit) and
  `audit_timeout_seconds` (default 900; 30..86400).
- A host is auditing from the moment the IPS serves it the audit image (host
  key `audit_started_at`) until its audit is stored (the key is deleted), or
  until `audit_timeout_seconds` has passed. A timed-out audit frees its slot.
- A held host that needs an audit is admitted when fewer than
  `audit_max_concurrent` other hosts are auditing and no earlier-seen host is
  waiting for the slot. "Earlier" is the host key `initialised_at`, then the
  MAC: first seen, first audited. A waiting host that stopped asking (no boot
  request within 3 x `hold_retry_seconds` + 30 s) does not hold a slot back.
  A host already auditing that asks again (a reboot of the audit image) is
  served again without taking a second slot; its timeout still counts from the
  first serve.
- Otherwise the host gets the hold script (as in IPS-14), which prints
  `HPS: <mac> is held; waiting for an audit slot (<n> running, retry in <s> s)`
  and asks again every `hold_retry_seconds`. Waiting costs about 3% of a core.
- A held host whose audit image stays up after the audit (the cluster key
  `held_reboot_after_audit` is `false`, the reboot command failed, or the post
  failed) has no hold script to leave by. The image runs `hps-audit-watch`
  (`node-manager/nixos-26/audit/hps-audit-watch.sh`, the service
  `hps-audit-watch`): every `hold_retry_seconds` it reads the host's `STATE`
  (`cmd=host_variable&name=STATE`) and reboots the node once the answer is not
  `HELD`, so the next boot request gets the assigned role. While the host stays
  held it only reads: no write, no reboot. An unreachable boot server is asked
  again. The script is part of the audit image: an image built before this
  change does not have it, and a node on such an image needs a power cycle after
  `assign` when it stays up.
- The decision is taken under a lock (`/tmp/hps-audit-admission.lock`, or
  `$HPS_AUDIT_LOCK`) so two requests cannot take the last slot. Each admission
  is logged at info (`audit admitted: ...`); a wait is logged at debug.

## What the audit records

The audit image is read-only: it reads the machine and writes nothing to any
disk. It reports the CPU, memory, NUMA layout, PCI devices, storage controller
mode, block devices by `by-id` name with their serial numbers, the filesystems
and pools already on them, every NIC (MAC, interface name, driver, speed), the
DMI tables (including the system serial) and the identity of the BMC. The IPS
stores the document as the host key `audit` (`docs/REGISTRY-KEYS.md`) of the host
entry, which is keyed on the MAC. A new audit replaces the stored one, and
`hps-onboard forget` removes it with the host entry. `hps-onboard show <mac>`
prints it.

For each storage controller the audit reports its mode, and the IPS derives a
verdict: `HBA` (disks are presented plainly), `RAID` (the controller is in RAID
mode and shows a logical volume) or `UNKNOWN`. HPS builds redundancy above plain
disks and does not configure hardware RAID, so a controller in RAID mode is
reported as not acceptable. A drive that a controller hides is not seen by the
audit as a disk and cannot be used, but the audit lists it (next section).

## Drives behind a controller that the OS does not see

A controller can hold a physical drive and not present it to the OS: an HP Smart Array in HBA mode masks
its SAS drives (the OS sees only the SSDs, and the SAS pair that boots the machine is not in the disk
list), and a RAID controller hides the members of a logical volume. The audit lists every such drive in
the audit key `hidden_drives`, and `hps-onboard show <mac>` prints it as "Behind the controller, not
presented to the OS: N drives", directly after "Disks", one line for each drive: bay, model, size,
transport and why it is not presented. When N is not zero, a line "Hidden drives: N drives behind the
controller" stands with the host's headline facts, `hps-onboard list` marks the host, `hps-onboard assign`
prints a note, and the audit intake writes an event line (`node_audit: N drive(s) behind the controller
are not presented to the OS`). It opens no issue: a hidden boot pair is normal. With none found, one
line says so and names the sources asked, so that none differs from not checked.

Presence and visibility only. The audit keeps no serial number, WWN, firmware revision, SMART data,
erase capability or encryption capability of such a drive, and it sends nothing that writes to a drive or
a controller or changes its mode. The sources, in this order, are each recorded with their result
(`hidden_drives.sources`); one that is absent or fails is recorded as not available, with the reason, and
never fails the audit:

1. The kernel: the driver's own device messages (hpsa: `added`, `removed`, `masked`), every line of the
   whole boot (`hidden_sources.kernel_lines`, kept before the log is cut to its newest 2000 lines). Only
   hpsa logs a masked device. smartpqi, megaraid_sas, mpt3sas and aacraid log no per-drive message of
   this kind, so on those the next sources decide.
2. `smartctl` (already on the audit image), read-only identity queries: `smartctl --scan`, then
   `-d cciss,N -i` behind hpsa and smartpqi and `-d megaraid,N -i` behind megaraid_sas, N up to
   `HPS_HIDDEN_PD_MAX` (31, the scan stops after a run of indexes with no answer). Only vendor, model, size
   and transport are copied from the answer. A drive whose model matches a disk the OS presents is left out.
3. sysfs: SAS end devices that have no SCSI target (`/sys/class/sas_end_device`; the bay only).
4. An SES enclosure (`/sys/class/enclosure`; the audit image loads the `ses` module): a slot with a drive
   in it and no SCSI device gives a slot number.

Two sources that describe the same drive give one record (`sources` names the ones that said so). The
reason is `masked` (the driver said so) or `unknown`; `member`, `hot_spare` and `unconfigured` are used only
when a source says so, and with a logical volume presented the text adds that the drive is probably a
member or a spare. A host audited before the check holds no list: `show` derives it from the stored kernel
messages, marks it "from the stored kernel messages", says the audit predates the check, and
`hps-onboard reaudit <mac>` takes the audit again. The old kernel-message block ("Drives the OS cannot
see") stays under the list as the raw evidence.

## Firmware layer (audit image)

The audit image needs the whole linux-firmware set (owner ruling: full
firmware in the audit image only, none in node images), about 825 MiB. It is
not in the image's store: `nix/pkgs/hps-firmware-layer.nix` packs it as a
separate initrd, so a normal image build does not repack it.

- The layer is an uncompressed cpio with one file, `/firmware.squashfs`
  (zstd level 6). Its root is the tree NixOS installs for
  `hardware.firmware = [ linux-firmware ]` (each file zstd-compressed). Its
  store path depends on linux-firmware and the squashfs/cpio tooling only, so
  it changes with the firmware or a nixpkgs bump, never with the audit modules.
- `hps-audit.nix` forces `hardware.firmware` to `[ ]`. Without the force,
  `enableAllHardware` would merge in the whole redistributable firmware set.
  In the systemd initrd, `/firmware.squashfs` is mounted read-only (loop) at
  `/run/hps-firmware` once `systemd-modules-load` is done and before
  `systemd-udev-trigger`, so drivers that probe in the initrd already find
  their firmware. The kernel's built-in `firmware_class` gets
  `firmware_class.path=/run/hps-firmware` on the command line. NixOS
  activation writes the (empty) `hardware.firmware` path into that parameter,
  so an activation snippet ordered after it (`deps = [ "udevd" ]`) writes the
  layer's path back. The mount lives under `/run`, which the initrd carries
  into the system, so the same path serves stage 2. A boot that gets only one
  initrd (an IPS that predates this) skips the mount and runs without firmware.
- `nix/build.sh` publishes the layer once per store path, shared by every
  pin, and copies nothing while it is unchanged:

      <resources>/nixos/firmware/<store hash>-hps-firmware-layer-<version>.cpio

  The audit `boot.json` carries
  `extra_initrds: [{path: "firmware/<file>", sha256, size}]` (the path is
  relative to `<resources>/nixos`), and `<pin>/SHA256SUMS` lists the file as
  `../firmware/<file>`. A layer change also changes the pin name.
- `nixos_boot_lines` prints one more `initrd http://<ips>/nixos/firmware/<file>`
  line after the image's own `initrd` and adds `initrd=<file>` to the kernel
  command line (for an EFI stub that reads `initrd=`; with iPXE's LoadFile2
  the kernel gets every loaded initrd anyway). On BIOS, iPXE passes the
  initrds to the kernel back to back. A boot.json without `extra_initrds`
  (every older pin) boots as before. A path other than `firmware/<file name>`,
  or a layer that is not published, refuses the boot instead of serving it
  without firmware.
- A virtual machine gets no layer. A guest needs no hardware firmware, and
  the layer (about 862 MB) more than doubles what the EFI stub has to
  allocate: a storage VM of 3,584 MiB stopped with "Failed to load initrd:
  0x8000000000000009" (out of resources). `nixos_machine_is_virtual` decides,
  for every NixOS network boot that names a layer (the audit image and any
  other), in this order:
  1. The boot request's `manufacturer` parameter. The DHCP boot URL is
     `boot_manager.sh?cmd=init&manufacturer=${manufacturer:uristring}` (iPXE
     expands the setting, the SMBIOS system manufacturer; a QEMU guest
     reports `QEMU`), and the hold script's chain carries the same word. A
     request without the parameter (a dnsmasq configuration written before
     this, an iPXE with no such setting) or with an empty one is unknown.
  2. When the request says nothing, the system manufacturer of the stored
     audit (host key `audit`, `dmi.sys_vendor`).
  3. Anything else, including no evidence at all, is real hardware and
     keeps the layer, as before. No key forces the layer on or off. A VM
     given another identity (`host-vm-add --smbios-vendor`) looks like real
     hardware and keeps the layer.

  The boot script says which way it went (`echo HPS: firmware layer left off,
  ...` or `loaded, ...`) and the boot manager logs the same reason. The new
  DHCP boot URL is written when the IPS regenerates its dnsmasq
  configuration, so restart the IPS to have it.
- `hps-pins verify` checks the layer against boot.json and SHA256SUMS, and
  hashes it once per run. `prune` and `delete` remove a layer only when no
  remaining pin names it and it was written more than an hour ago, so a build
  that is still publishing is never raced. `firmware/` is not a pin;
  `hps-pins` skips it. `hps-cnh-publish` lists each layer
  once, with the pins that name it.

## Out of scope: Secure Boot

The binaries are unsigned; the lab boots with Secure Boot off. Supporting it
would need an iPXE signed by a CA the firmware trusts (a shim-signed build, or
the HPS CA enrolled in the firmware db), `TRUST`/`CERT` options and image
signature checking for the kernel and initrd that iPXE loads, and a signing
step with its key outside the build image.
