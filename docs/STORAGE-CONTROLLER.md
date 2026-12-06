# HPE Smart Array controllers: reading them and releasing two drives

A DL360 with a Smart Array controller in RAID mode shows the operating system
only the logical drives the controller makes. To give the OS the two SAS disks
as disks, the controller has to be told, and the tool for that is HPE's
`ssacli`. It is proprietary, so it is not in this repository and not in a node
image: the boot server carries it and a node fetches it when it is needed.

```
operator            IPS                         boot server                    node
hps-storage <host>  HPS::Storage                hps-resources/vendor/hpe/      storage-controller
  controller ...  -> finds the file in      ->  ssacli-...deb (+ .sha256)  <-  fetch (http, no redirect)
                     vendor/hpe, checks             served at /vendor/hpe/      sha256 checked
                     its .sha256, passes                                        unpacked under /run
                     URL + sha256                                               run through the loader
```

## Placing the tool on the boot server

The tool sits in a named directory of the resources tree, each file with its
checksum file beside it:

```
hps-resources/vendor/hpe/ssacli-6.60-8.0_amd64.deb
hps-resources/vendor/hpe/ssacli-6.60-8.0_amd64.deb.sha256
```

`hps-vendor` puts it there and checks it (an IPS tool, not an operator API
tool):

```
hps-vendor add hpe ssacli-6.60-8.0_amd64.deb --sha256 <hex>
hps-vendor check hpe
```

`add` copies the file in and writes `<file>.sha256` only when the file's bytes
give the checksum named with `--sha256`, which is the one the vendor publishes
(for HPE the `SHA256` of the `ssacli` entry in the repository index
`dists/trixie/current/non-free/binary-amd64/Packages`). Without `--sha256`
nothing is added. Another file of that name with other bytes is refused, never
replaced. `check` lists every file, and exits 3 when one has no checksum file or
its bytes differ from it. A file without a checksum file is never offered to a
node: `hps-storage ... controller` refuses before it calls the node.

The deb is never committed to git and no byte of it is a test fixture. Which
bytes were fetched, from where and what was and was not checked of them is in
`PROVENANCE.md` beside the package in the held seed; HPE's release signature was
fetched and is not verified, the checksum chain to the vendor's index is.

The package has this one home. The bootstrap image takes the same file when the cluster key
`bootstrap_extra_packages` names it as `ssacli=vendor/hpe`: `hps-bootstrap sync` resolves the reference with
`HPS::Vendor->find`, so the checksum rule and the rule that exactly one file matches are the ones above
(`docs/BOOTSTRAP.md`).

The boot server's web server serves the directory at `/vendor/` (no listing). A
boot server running before this change needs its web server configuration
generated again.

## What the node does

`storage-controller` is an allowlisted node script (`node-manager/nixos-26/scripts/`,
the pinned images and the node bundle). Called as `show` or `release`, it is given
the tool's URL on the boot server and its sha256:

1. fetches the package with `curl --proto =http --max-redirs 0`: plain http, no
   redirect, so the transfer cannot leave the boot server; no other network;
2. checks the sha256 and refuses the file when it differs (a call without a
   checksum is refused);
3. unpacks `data.tar.xz` under `/run/hps/vendor/hpe/ssacli-<16 hex of the sha256>/`
   with bash and `dd` (the node needs `tar` and `xz`, not `ar`); RAM only, so a
   stateless node keeps nothing; an already unpacked tool of that checksum is
   reused; a member name that is absolute or climbs out of the directory is refused;
4. runs the binary through the loader (below).

### The loader

`ssacli` is a dynamically linked x86-64 ELF, not position independent, whose
interpreter is `/lib64/ld-linux-x86-64.so.2`. A NixOS node has no such path. The
script therefore runs

```
<loader> --library-path <dirs> <ssacli> <arguments>
```

where `<loader>` is the glibc loader of the running system, read from the maps of
the script's own process (`/proc/self/maps`: the file mapped as `ld-linux-x86-64.so.2`),
and `<dirs>` is that loader's directory (which holds `libc.so.6`, `libm.so.6`,
`libdl.so.2`, `libpthread.so.0` and `librt.so.1`) followed by the directories that hold
`libstdc++.so.6` and `libgcc_s.so.1`, found from the running system in this order:
`HPS_SSACLI_LIBPATH`, the libraries mapped by running processes, `/run/current-system/sw/lib`
and `/run/opengl-driver/lib`, the `*-gcc-*-lib/lib` outputs of the store. No store hash is written
in the script. `nix/modules/hps-common.nix` adds `stdenv.cc.cc.lib` (the library
output of gcc, which holds both) and `xz` to the node's system packages so that the third
place has them on every image. The wrapper script `usr/sbin/ssacli` of the package only
exports `SSACLI_BIN_INSTALLATION_DIR` and makes `/var/run` for a mode of the tool the script
does not use; the script exports the variable and runs the binary itself.

What the binary needs, from its dynamic section: `libdl.so.2`, `libpthread.so.0`,
`librt.so.1`, `libstdc++.so.6`, `libm.so.6`, `libgcc_s.so.1`, `libc.so.6`; symbol
versions GLIBC up to 2.14, GLIBCXX up to 3.4.15, CXXABI 1.3 and GCC 3.0, all older than
what a current NixOS has. That is more than libc alone: the package's `libc6`-only
dependency leaves out `libstdc++` and `libgcc_s`, which Debian's base has. It does not
need `libunwind` as a shared library (the package's text file mentions it for Debian). Named
in its strings and not needed to run: `/usr/lib64/libhpasmintrfc64.so` (HPE's agent library,
opened when present), `/usr/share/hwdata/pci.ids`.

What cannot be known until it runs on a node: whether the node's `libstdc++` is
new enough in practice (its versions are older than any current one, so it should
be); whether `/dev/bsg` and the `sg` driver (which the script loads itself when it is absent) are there for the DL360's
`hpsa` or `smartpqi` driver (the package's text file asks for the `sg` driver on
RHEL 7.1); whether the tool needs `SSACLI_BIN_INSTALLATION_DIR` at all; and the real
text of `ctrl all show config detail` on that controller, which the parser reads (below).
On a Debian 13 guest `ssacli version` printed `SSACLI Version: 6.60.8.0 2025-11-10` and
`ssacli ctrl all show` answered `Error: No controllers detected`, so the binary starts on
glibc and its C++ runtime alone.

## `show`

`hps-storage <host> controller show [--json] [--dry-run]` runs `ctrl all show config detail`
and `ctrl all show status` on the node and prints them, read only. A serial number, a WWID
and every unique identifier become `-`: the filter drops the value of any line whose key
holds `serial`, `WWID`, `unique identifier`, `unique ID`, `SAS address` or `World Wide`,
and replaces any run of 16 or more hex digits left anywhere else. The test that pins it
(`scripts/tests/test_p3_530_storage_controller.bats`) uses a sample written by hand in
the layout of the tool's documented output
(`scripts/tests/data/storage-controller/config-detail-sample.txt`); it was not captured from a controller.

What each command printed is shown, through the same filter. A command that worked shows its output (and its
stderr, if it wrote any); one that failed shows its exit status, its stdout and its stderr. A failing
`ctrl all show status` is a line, not a failure, when `config detail` was read; a failing `config detail` fails
`show` (exit 1) after showing what it printed.

The tool's own "No controllers detected" (in the output of either command) is its own refusal (exit 3). It
means the tool found no controller to talk to, and it names what to check on the node: `ls -l /dev/sg*` (the
tool reaches the controller through the SCSI generic devices), `lsmod | grep -w sg` (the `sg` module) and the
driver the controller is bound to (`lspci -k`, `/sys/bus/pci/drivers/hpsa` or `smartpqi`).

The tool needs the `sg` kernel module (SCSI generic) and prints `Smart Array ... (Error: Missing sg module)` without it
(seen on the DL360 with a P440ar). `show` and `release` therefore check before the tool runs: when `/sys/module/sg` is
absent or there is no `/dev/sg*` node, the script runs `modprobe sg` and says so in its output (`loaded kernel module sg
(SCSI generic), needed by the tool`), waits a moment for the nodes, and goes on. If the load fails it refuses (exit 3) with
modprobe's message and the kernel release, before the tool runs. The module name is fixed in the script: it loads `sg` and
nothing else (`help` loads nothing). Should the tool still print `Missing sg module` (the node's kernel lacks the module
file, say), that is its own refusal (exit 3) naming the cause and the kernel release; check `modinfo sg` on the node.

## `help`

`hps-storage <host> controller help [--topic create|delete|modify|show] [--json]` runs the tool's own
`help` for `create`, `delete`, `modify` and `show` (all four without `--topic`) and prints it, filtered as
`show` is. Read only. The topics are fixed words, checked on the boot server and again on the node; there is
no free argument. It is how the command forms marked "to confirm on the node" are confirmed.

## Evidence on a refusal or a failure

The operator verb prints the node's words in full: after the exit status, the node's stdout and the whole of
its stderr (not only the last line). Every refusal of `release` that comes from reading the controller (no
controller in the slot, a drive that is not on it, a mode that cannot be read) is followed by the first 40
filtered lines of the tool's output and the controller and drive lines the parser found (address and status
only), so one run answers "what did the tool see".

## `release`

```
hps-storage <host> controller release --slot N --drives A,B --confirm-drives A,B [--apply] [--dry-run] [--json]
```

Makes exactly the two named physical drives available to the OS, and nothing else
happens. `--drives` and `--confirm-drives` name the same two drives, each written twice;
a list that is not exactly the two drives twice is refused by the IPS and by the node.
Without `--apply` the node reads the controller and prints the exact `ssacli` commands
it would run, `Dry run: nothing was changed`; `--dry-run` as well sends nothing to the
node at all and prints the node call. `--apply` runs the commands in order (a failing
one stops the run), rescans every SCSI host of the `hpsa`, `smartpqi` and `cciss`
drivers and lists the disks the OS now sees (`lsblk -d`, which prints no serial).
Only the operator runs it: `hps-storage` is not an operator-API script a tenant credential
may run (`scripts/tests/test_p3_343_auth_hook_tenant.bats`), the call is logged by
the operator API with the caller, and `--apply` is logged once more at `notice` with the
host, who and the drives (`hps-storage: controller-release APPLIED on <mac> by <user>: slot
N, drives A,B`). `storage_last` in the host record is written for an applied release,
not for a read or a plan.

### Refused, nothing changed (exit 3)

- a drive is not on the slot, or the slot has no controller;
- a drive's status is not `OK` (failed, predictive failure, rebuilding, ...);
- the two drives are not in the same state: both in one array, or both unassigned;
- the array holds a drive that is not named, so releasing would change more or fewer
  than the two named drives;
- the array holds more than one logical drive (deleting them would delete another
  logical drive);
- the logical drive is a boot volume of the controller (`Boot Volume` primary or
  secondary), or the node booted from it or uses it: it, a partition of it or a named
  drive has a mounted filesystem (`/proc/mounts`), is swap, carries a pool label
  (`zfs_member`) or belongs to an imported pool (`zpool status -P`), or the tool lists
  mount points for it;
- the controller's mode cannot be read from the tool's output and a drive is unassigned
  (what happens to an unassigned drive depends on the mode).
- a named drive is masked from the HBA for any reason other than controller configuration data (the reason is quoted).

### What `release` runs, by starting state

| Starting state | Commands | Source of the form |
| --- | --- | --- |
| Both drives in one array with one RAID logical drive X, controller shows unassigned drives (HBA or mixed mode) | `ctrl slot=N logicaldrive X delete forced` | `controller slot=1 logicaldrive 2 delete` and `controller slot=5 array A delete forced` are in the tool's help text; that `forced` goes with a logical drive is to confirm on the node with `help` |
| The same, controller hides unassigned drives (RAID mode) | the delete, then for each drive `ctrl slot=N create type=ld drives=A raid=0 arrayaccelerator=disable` | each parameter is in the help text of `create`; the combination is to confirm on the node with `help` |
| Both drives unassigned, controller shows them (HBA or mixed mode) | none: the OS already sees them | - |
| Both drives unassigned, controller hides them | `ctrl slot=N create type=ld drives=A raid=0 arrayaccelerator=disable` for each drive | as above |
| Both drives unassigned, one or both masked from the HBA for controller configuration data (a controller in HBA mode, drives that carried an array) | `ctrl slot=N pd A modify clearconfigdata` for each masked named drive, then the rescan (the OS then sees the drive; nothing else is sent) | the help text of the tool: `<target> modify [clearconfigdata]`, example `ctrl slot=1 pd 1E:1:1 modify clearconfigdata`; the command has no `forced` word |
| A drive failed | refused | - |

The help text is the one inside the binary (the package carries a `.txt` that is release
notes only and has no command forms; the forms are the strings the binary prints for
`help`). The array goes with its last logical drive ("Deleting the last logical drive in an
array will cause the array to be deleted as well").

### A drive masked for controller configuration data

On a real P440ar in HBA mode both SAS drives printed `Status: OK`, `Drive exposed to OS: False` and `Masked from HBA: The drive contains controller configuration data and has been disabled in order to protect the configuration data. Please run the "modify clearconfigdata" command on the drive to re-enable it.` (fixture `scripts/tests/data/storage-controller/config-detail-p440ar-hba-masked.txt`). The tool's help text gives the grammar `<target> modify [clearconfigdata]`: "In HBA mode, physical drives with RAID configuration data are masked from the operating system. The \"clearconfigdata\" command clears RAID configuration data and allows the drive to be exposed to the operating system. If a controller is specified as the target, all physical drives on the controller with RAID configuration data will be cleared. Individual physical drives can also be specified." Its example is `ctrl slot=1 pd 1E:1:1 modify clearconfigdata`, and no `forced` word belongs to it.

For each named drive masked for that reason `release` runs `ctrl slot=N pd ADDR modify clearconfigdata`; the controller-wide form is never sent. The dry run prints those commands and, above them, in plain words: that clearing destroys the old array metadata on the named drives, so any data of the former array on them is no longer reachable through the controller, and that no other drive is touched and no controller mode is changed. A drive masked for any other reason is refused with the reason quoted; the refusals above (drives not confirmed, a drive in use, a drive not OK, a boot volume) stay.

What the tool offers for an unassigned drive on a controller that hides it, and the
choice: `ctrl slot=N modify hbamode=on` (the whole controller, a reboot, no RAID afterwards);
`ctrl slot=N port P modify portmode=hba|mixed` (every drive on the port); one single-drive
RAID 0 logical drive per drive. The first two change the mode for drives that are not named, so
they are never run. The third touches only the named drives and is the narrowest, and it
is a compromise: the OS then sees a logical drive for each drive, presented by the controller,
not the raw drive. A raw pass-through of just two drives of a RAID-mode controller is not
a form the tool offers. Whether that is acceptable for ZFS is the operator's to judge before
`--apply`; it is why `show` and the dry run come first. Every command form here that
was not confirmed from the help text read is marked in the dry run's output with "to confirm
on the node with `help`".

### What the parser reads

From the text of `ctrl all show config detail`: the line `... in Slot N`, `Controller
Mode:` (or `HBA Mode Enabled: True|False`), `Array: X`, a line `unassigned`, `Logical
Drive: N` with `Status:`, `Disk Name:`, `Mount Points:`, `Boot Volume:` and `Unique
Identifier:` (used only to find the OS device in `/dev/disk/by-id`, never printed), and
`physicaldrive A` with `Status:`, `Disk Name:`, `Drive exposed to OS:` and `Masked from HBA:`. A drive is recorded by its own address, whatever the arrays: a controller in HBA mode prints no `Array:` line, and its drives are unassigned. The summary lines of the drive cages (`physicaldrive 1I:1:1 (port 1I:box 1:bay 1, SAS HDD, 300 GB, OK)`) are skipped. The field names are the strings in the tool's
binary and the layout is its documented one; the HBA-mode layout is read from a live P440ar (the fixture above). A field that is not found makes the check that needs it refuse, not pass.

## Tests

`scripts/tests/test_p3_530_storage_controller.bats` (the node script with a fake `ssacli`:
show, the filter, release dry run and apply for each starting state, every refusal both
ways, fetch/verify/unpack, the loader), `scripts/tests/test_p3_531_storage_controller_wiring.bats`
(allowlists, nix module, operator API filter), `t/533-vendor.t` (the vendor directory),
`t/534-storage-controller-ops.t` and `t/535-storage-controller-cli.t` (the IPS side).

### The `sg` module in the images

The Debian bootstrap image takes `linux-image-amd64` and `kmod`; the 6.12 `linux-image` package holds
`kernel/drivers/scsi/sg.ko.xz` (checked with `dpkg -S` on a Debian 13 host with the same package), so `modprobe sg` finds it.
The Nix node image takes the NixOS kernel as it is (`nix/modules` sets no kernel package); `sg` is a module or built in
there by nixpkgs' kernel configuration, which cannot be read on a host without Nix: the first run on a node answers it
(`modinfo sg`, and the refusal above prints the kernel release). If the node's kernel lacks it, the change is one option in
`nix/modules/hps-common.nix`: `boot.kernelPatches = [ { name = "sg"; patch = null; structuredExtraConfig = with lib.kernel; { CHR_DEV_SG = module; }; } ];`.
