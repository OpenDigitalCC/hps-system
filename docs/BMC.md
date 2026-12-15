# Out-of-band power control (BMC)

The IPS drives power on every host through one contract and a set of drivers.
The audit identifies which driver a device needs; the operator can override it
(a switched PDU outlet, for instance). Filing IPS-08.

```
hps-bmc <action> <host>
        |
   HPS::BMC  -- registry: bmc_driver, bmc_addr, bmc_options, power_devices
        |    -- keysafe:  credential (host or power device)
        v
   lib/bmc/drivers/<driver> <action>      env: BMC_ADDR BMC_OPT_*   stdin: user, password
```

The IPS reaches BMCs on the BMC network (`purpose = bmc`, IPS only; nodes
never get an interface there).

## CLI

```
hps-bmc status|on|off|force-off|reset|pxe-once|identify <host> [--json]
hps-bmc sensors <host> [--json]
hps-bmc storage <host> [--json]
hps-bmc console <host> [--seconds N]
hps-bmc set <host> --driver NAME|auto [--addr A] [--option k=v]...
hps-bmc credential <host|device:NAME> [--user U]
hps-bmc device set <name> [--addr A] [--option k=v]... | list | delete <name>
hps-bmc select <host>
hps-bmc list [--json]
```

`<host>` is a MAC in any format or a registry `HOSTNAME`.

Exit codes of the actions (the contract IPS-04 and the lab chains rely on):

| Exit | Meaning |
|---|---|
| 0 | ok |
| 3 | refused (credential refused, or the BMC refuses the action in this state) |
| 4 | target unreachable (retried, see below) |
| 5 | not supported by this device, or no driver recorded: the caller escalates |
| 1 | failed |
| 2 | usage error of the CLI itself |

`status --json` prints `{"power":"on|off|unknown","model","serial","bmc_firmware"}`.
`off` is a graceful shutdown, `force-off` is the hard power cut (the fence
action), `reset` is a hard restart, `pxe-once` makes the next boot come from the
network once and then powers the host on (or restarts it when it is on),
`identify` lights the chassis LED. `sensors` reads the fans, temperatures and power ("Sensors" below); it
changes nothing on the BMC.
`console` (see "Console" below) attaches to the serial console.

A BMC takes seconds to carry out an `off` or `force-off` it accepted, and a driver
answers `on` with "already on" from one read of the power state. So `hps-bmc on`
(`HPS::BMC`) checks first whether a power-off or force-off was issued for the host
less than `bmc_power_settle_seconds` (cluster key, default 60) ago: the host key
`bmc_off_at` (set by every `off` and `force-off` that exits 0, removed by `on` and
`reset`), or `powered_off_at` (set by `hps-node power-off`). If so it reads `status`
every 5 seconds until the BMC reads off, the window ends or the BMC cannot be read,
and only then hands the `on` to the driver: a host that settled off is sent the
power-on; a host still on at the limit gets "already on". With no recent power-off
nothing is read first and nothing waits. The drivers are unchanged (lab 2026-12-02:
an iLO 4 answered "already on" one second after the force-off it was still carrying
out, and the host stayed off). `hps-node power-off` polls the same way after a
force-off (docs/QUICKREF.md).

## Driver contract

A driver is one executable `lib/bmc/drivers/<name>` (bash; core tools only:
`curl`, `jq`, `ipmitool`), called as `<driver> <action>`.

- Target: environment `BMC_ADDR` (address, with a port if needed), `BMC_HOST`
  (the host's MAC), `BMC_DRIVER`, and one `BMC_OPT_<name>` per option.
- Credential: stdin, two lines (user, password). Never argv, never logged. The
  `console` action is the exception: stdin carries keystrokes, so the credential
  arrives on file descriptor 3 (same two lines). The
  controller starts the driver with a clean environment (plus `PATH`).
- stdout: only `status` and `sensors` print (the JSON above and the document of "Sensors"). Messages go to stderr.
- Exit codes as in the table above. A driver that cannot do an action exits 5.

The Redfish drivers pass the credential to `curl` through a config on its stdin
(`-K -`), `ipmi` passes the password in `IPMI_PASSWORD` (`-E`), `external` passes
the credential to the PDU command's stdin. The IPMI user name does appear in the
`ipmitool` argv (ipmitool offers no other way); the password never does.

## Drivers

| Driver | Device | Notes |
|---|---|---|
| `hpe-ilo` | HPE iLO 4 and later | Redfish, console by ssh VSP, proven in the lab through `hps-bmc`: system `/redfish/v1/Systems/1/`, every path with a trailing slash, the one-time boot override sends UEFI mode (`BMC_OPT_boot_mode=bios` sends Legacy) |
| `redfish-generic` | any DMTF Redfish BMC | system and manager discovered from the collections; `ResetType` taken from `@Redfish.AllowableValues` (candidates in order: on `On ForceOn`; off `GracefulShutdown`; force-off `ForceOff`; reset `ForceRestart PowerCycle GracefulRestart`); the boot mode is sent only when the system has that property; `Pxe` must be an allowed override target |
| `dell-idrac` | Dell iDRAC | Redfish with the iDRAC paths (`System.Embedded.1`, `iDRAC.Embedded.1`); the boot override sends no mode. Written to the contract and unproven until a Dell is in the lab |
| `ipmi` | IPMI-only devices | `ipmitool -I lanplus` (`BMC_OPT_interface` overrides); `off` is `chassis power soft`; `pxe-once` is `chassis bootdev pxe options=efiboot` then power on or reset |
| `external` | switched PDU outlet, smart plug | see below; `pxe-once`, `identify` and `sensors` exit 5, the node relies on network-first boot order |
| `manual` | nothing automatable | every action logs an operator instruction and exits 5 |

The Redfish drivers read `sensors` from the chassis `Thermal` and `Power` resources: `hpe-ilo` from
`/redfish/v1/Chassis/1/Thermal/` and `.../Power/` (trailing slashes), `redfish-generic` and `dell-idrac` from every
member of `/redfish/v1/Chassis` (the chassis document's own `Thermal` and `Power` links, else `<chassis>/Thermal` and
`<chassis>/Power`). `ipmi` reads `ipmitool sdr`. See "Sensors".

Redfish options: `tls_verify=yes` verifies the BMC certificate (default: BMCs
carry self-signed certificates, so verification is off), `timeout` (seconds,
default 20), `boot_mode`.

### The external driver

A power device (PDU, smart plug) is a cluster-level object so several hosts
share one:

```
hps-bmc device set pdu1 --addr $PDU_ADDR --option 'cmd=pdu-ctl --host {addr} --outlet {outlet} {action}'
hps-bmc credential device:pdu1 < user-and-password
hps-bmc set $HOST --driver external --option outlet=pdu1:7
```

The `cmd` template is split on spaces and run without a shell; `{addr}` is the
device address, `{outlet}` the number after `pdu1:`, `{action}` is `on`, `off`
or `status`. The command prints `on` or `off` for `status`, reads the
credential on stdin, and exits 0, or 3/4/5/1 as the contract says. `reset`
cycles the outlet (`off`, `BMC_OPT_cycle_delay` seconds, default 5, `on`).
A device still used by a host cannot be deleted.


## Storage

`hps-bmc storage <host> [--json]` reads the array controllers the BMC reports, their logical drives and their physical drives:
what the controller holds and presents, which a node's own tools cannot say when the controller hides drives from the
operating system (a Smart Array in RAID mode can hold disks it does not present, `masked ... Exp=0` in the kernel log; the lab's DL360 had two such SAS disks until its
controller was put in HBA mode on 7 December 2026, since when they are plain disks). It is read-only, for the `hpe-ilo` driver only; every other driver answers `storage is not supported by this
driver` (exit 5). Only GET requests are sent (a test asserts the method of every request); the credential is handled as for
every action; the action is open to the operator API beside `sensors` and leaves the audit line `action=storage host=<mac>
driver=hpe-ilo exit=<n>` (the `bmc` event rule of `docs/LOGGING.md` leaves it out, as a read).

The driver walks `/redfish/v1/Systems/1/SmartStorage/ArrayControllers/` (iLO 4 schema of that tree): each member controller,
its `LogicalDrives` collection (each logical drive and its `DataDrives`, the members) and its physical drives (the
controller's `Links.PhysicalDrives`, else `DiskDrives`). Only paths of the `/redfish/v1/` tree are followed. A field the BMC
does not give prints `-` (null in `--json`); a sub-tree that cannot be read is said as unreadable with its HTTP status, and
the action still exits 0 with what it has; a BMC with no SmartStorage tree (404) is said as that, exit 0; a refused credential
is exit 3 and an unreachable BMC exit 4 as for the other reads.

What is kept, and nothing else (the driver's jq program and `HPS::BMC::normalise_storage` each hold the list):

- controller: `id`, `model`, `firmware` (the version string), `mode` (`CurrentOperatingMode`: RAID, HBA, mixed, else the BMC's
  own word), `cache_mib`, `backup_power` (`BackupPowerSourceStatus`), `location`, `health`;
- logical drive: `number`, `raid` (level), `size_mib` (`CapacityMiB`, else `CapacityGB` converted), `status` (health), `members`
  (the locations of its `DataDrives`);
- physical drive: `location`, `interface`, `model`, `size_mib`, `health` and `state` (the BMC's own words), `use`
  (`DiskDriveUse` as given), `member_of` (the logical drive numbers whose members hold its location) and `role`: `failed`
  when the use, state or status reasons name a failure, else `member` (it is a member of a logical drive, or the BMC says its use
  is data), `spare` (use says spare), else `unassigned`.

Deliberately not read or printed: serial numbers, WWIDs and volume identifiers, SMART attributes, wear, temperatures of a
drive, firmware of a drive, encryption and erase capability. A persistent inventory and a disk-capability probe are reserved
work and are not started here. A test pins that neither the output nor `--json` carries any of them though the fake BMC's
answer holds them all.

The text form, for a RAID controller with one RAID 1 logical drive of two members and two unassigned drives:

```
controller 0  Smart Array P440ar Controller  firmware 4.02  mode RAID  health OK
  location Embedded  cache 2048 MiB  backup power Present
  logical drives:
    #   RAID  size        status    members
    1   1     279.4 GiB   OK        1I:1:1, 1I:1:2
  physical drives:
    location   interface model                  size        health    role
    1I:1:1     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        member of LD 1
    1I:1:2     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        member of LD 1
    1I:1:3     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        unassigned
    1I:1:4     SAS       EXAMPLE-MODEL-300      279.4 GiB   OK        unassigned
```

`--json` prints `{smartstorage: present|absent, http, unreadable: [{path, http}], controllers: [...]}` with the keys above.
The field names are those the HPE iLO 4 schema of the tree names; the tool is tested against fixtures of that shape
(`scripts/tests/data/bmc-storage`) and a first read of the real iLO is the proof.

## Sensors

`hps-bmc sensors <host> [--json]` reads the fans, temperatures and power the BMC reports. It is read-only: the Redfish
drivers send GET requests only and `ipmi` runs `ipmitool sdr`; nothing is changed on the BMC, `bmc_last` and the power keys
are left as they are, and a successful read is not logged (the monitor repeats it every tick; a failed one is, as
`action=sensors ... exit=<n>`, and the `bmc` event rule of `docs/LOGGING.md` leaves it out). The credential is handled as
for every action: on the driver's stdin, never in an argument, a log, an output or a test fixture.

The driver prints one JSON line (the controller, `HPS::BMC::normalise_sensors`, reduces it to this form and drops anything
else, so no serial number, model or address leaves it):

```
{"fans":[{"name":"Fan 1","health":"ok","percent":23}],
 "temperatures":[{"name":"01-Inlet Ambient","celsius":22,"health":"ok","upper_critical":42,"upper_fatal":47}],
 "power":{"consumed_watts":168,"supplies":[{"name":"HpeServerPowerSupply","health":"ok","watts":84}]}}
```

- `fans`: `name`, `health`, and `percent` or `rpm` (what the BMC measures in; a fan with no reading has neither). A fan whose
  `Status.State` is `Absent` is left out.
- `temperatures`: `name`, `celsius`, `health` and, when the BMC gives them, `upper_warning` (Redfish
  `UpperThresholdNonCritical`), `upper_critical` and `upper_fatal`. A sensor with no reading is left out.
- `power`: `consumed_watts` (the first chassis `PowerControl` that has `PowerConsumedWatts`, else its
  `PowerMetrics.AverageConsumedWatts`; absent when the BMC gives none) and `supplies`, each with `name`, `health` and `watts`
  (`PowerOutputWatts`, else `LastPowerOutputWatts`) when given. Names are the BMC's own and need not be unique (an iLO 4
  names every supply `HpeServerPowerSupply`).
- `health` is `ok`, `warning`, `critical` (the BMC's `Status.Health`) or `unknown` (it gave none).

The text form lists the same figures, one sensor a line. Exit codes are the contract's: 0 ok, 3 credential refused, 4
unreachable (retried like any action by `hps-bmc`; the monitor's check makes one try), 5 no sensors on this device (the BMC
has neither a `Thermal` nor a `Power` resource, the driver is `external` or `manual`, or no driver is recorded), 1 failed.

`ipmi` takes the figures from `ipmitool sdr`, which gives readings and a status but no thresholds: a reading in `degrees C`
is a temperature, `RPM` or `percent` (on a sensor named Fan) a fan, `Watts` power; the status column gives the health (`ok`;
`nc` warning; `cr` and `nr` critical; any other unknown). `consumed_watts` is the first `Watts` sensor whose name contains
"Consum", else the first containing "Total" or "System". A supply is a sensor named PS, PSU, Power Supply or Power Unit and a
number with a status word instead of a measurement. This reading is tested against a shim only, like the rest of `ipmi`.

The check that records these figures every tick is `bin/check_bmc` (`docs/MONITORING.md`, "The BMC check").

## Console

`hps-bmc console <host> [--seconds N]` attaches to the machine's serial console.
N is an integer from 1 to 3600 (default 600; anything else is a usage error,
exit 2). Stdin is passed through as keystrokes (a newline becomes Enter, CR),
console output goes to stdout, and the session ends after N seconds or when the
far end closes, then detaches cleanly (the driver's leave sequence). It is not
retried. Exit codes are the contract's: 0 ok, 3 refused (credential or a
changed host key), 4 unreachable, 5 no console on this device, 1 failed, 2
usage. Every use is logged like the other actions
(`action=console host=... driver=... exit=... seconds=...`), never content.

The controller starts the driver as `<driver> console` with the credential on
file descriptor 3, the time limit in `BMC_CONSOLE_SECONDS` and the per-BMC
known_hosts path in `BMC_KNOWN_HOSTS`. The password reaches the tool only
through its environment (`SSHPASS`, `IPMI_PASSWORD`), never argv, output or log.

| Driver | Console |
|---|---|
| `hpe-ilo` | iLO Virtual Serial Port over ssh (below) |
| `ipmi` | `ipmitool -I lanplus -H <addr> -U <user> -E sol activate`, bounded by `timeout`, then `sol deactivate` (also after the timeout) |
| `redfish-generic` | exit 5, unless the host option `console=ssh-vsp` is set: then the `hpe-ilo` method |
| `dell-idrac`, `external`, `manual` | exit 5 with a one-line reason |

The ssh VSP method (`lib/bmc/console-common.sh`, shared by `hpe-ilo` and
`redfish-generic`) runs

```
timeout -k 5 <N+15> script -q -f -e -c '<ssh command>' /dev/null
ssh command: sshpass -e ssh -tt -E <errfile> \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=<cluster>/bmc/known_hosts-<mac> \
  -o GlobalKnownHostsFile=/dev/null -o HostKeyAlgorithms=+ssh-rsa \
  -o PubkeyAcceptedAlgorithms=+ssh-rsa -o KexAlgorithms=+diffie-hellman-group14-sha1 \
  -o ConnectTimeout=15 -o NumberOfPasswordPrompts=1 <user>@<BMC_ADDR>
```

The ssh options are what iLO 4 needs. `script` gives sshpass a pty (sshpass
segfaults when its stdin is a pipe). The driver feeds the session `vsp` after
a settle (option `console_settle`, default 4 seconds, for the CLP banner), then
the caller's keystrokes, then at the limit `ESC (` (leaves the VSP) and `exit`.
The VSP drops over-long input lines: send short lines.

The host key is pinned per BMC in `<cluster>/bmc/known_hosts-<mac12>` (mode
0700 directory): accepted on first use, refused (exit 3) if it later changes.
Console needs `openssh-client`, `sshpass` and `script` (util-linux) in the IPS
image for the ssh method and `ipmitool` for `ipmi`.

## Selection by the audit

The audit image (`hps-audit`) records the BMC identity under `bmc` in the
`hps-audit/1` document: `ipmitool lan print` (BMC MAC, IP source, IP) and
`ipmitool mc info` (manufacturer ID, product ID, firmware) when a local IPMI
(KCS) device node exists, and the count of DMI type 38 (IPMI device) and type 42
(management controller host interface, i.e. Redfish) entries. The image loads
`ipmi_si` and `ipmi_devintf` and carries `ipmitool`. These are read-only queries.

After the audit is stored (`host_audit_intake`), `hps-bmc select <host>` runs
the ordered rule table `lib/bmc/drivers.map`: the first rule whose conditions
all match wins. Conditions are regular expressions (case-insensitive) on
`vendor` (`dmi.sys_vendor`), `product` (`dmi.product_name`),
`mc_manufacturer_id`, `redfish_host_if` and `ipmi`. The shipped table:

```
hpe-ilo          vendor=^(HP|HPE|Hewlett.Packard.*)$  product=ProLiant|Synergy|Apollo|Edgeline
hpe-ilo          mc_manufacturer_id=^11$
dell-idrac       vendor=^Dell
dell-idrac       mc_manufacturer_id=^674$
redfish-generic  redfish_host_if=^true$
ipmi             ipmi=^true$
manual
```

The lab DL360 reports `sys_vendor = HP` and `product_name = ProLiant DL360 Gen9`
and so selects `hpe-ilo`. The result is recorded as host keys `bmc_driver`,
`bmc_driver_source = audit`, `bmc_addr` (the address `lan print` reported; unset
when none) and `bmc_evidence` (the facts and the rule line used). A failure of
the selection is logged and never fails the audit intake.

## Override

`hps-bmc set <host> --driver NAME [--addr A] [--option k=v]` records the choice
with `bmc_driver_source = operator`. An operator choice is never replaced by a
later audit (`select` reports "operator choice kept"). `--driver auto` hands the
choice back to the audit and clears the options. Options are merged on repeated
`set` for the same driver and stored as `bmc_options`.

## Credentials

In the keysafe (`HPS::Keysafe` secrets, `keysafe/credentials/<name>.cred`, mode
0600 in a 0700 directory), named by the host's MAC (12 hex digits) or
`device-<name>` for a power device. `hps-bmc credential <host|device:NAME>`
reads the user line then the password line from stdin (with `--user U`, stdin is
the password only). Credentials are never in the registry, an image, a log or
an argv. Output of a driver is scrubbed of the password as a second line of
defence.

## Controller behaviour

`HPS::BMC->run($host, $action)` resolves the driver, hands over the credential,
and applies the retry policy: exit 4 is retried (4 tries, 20 seconds apart, so a
host reboot window of 60 seconds is covered); exits 3 and 5 are never retried.
Every call goes to syslog (`hps-bmc: action=... host=... driver=... exit=...
tries=...`), never with the credential. The last call is kept as host key
`bmc_last`. `HPS_BMC_RETRY_DELAY` (seconds) overrides the 20 s wait; the driver
environment is clean except `PATH`, and `HPS_BMC_ENV_PASS` names extra
variables to pass (a test and lab aid).

## Registry keys

Host: `bmc_driver`, `bmc_driver_source`, `bmc_addr`, `bmc_options`,
`bmc_evidence`, `bmc_last`, `bmc_off_at`. Cluster: `power_devices`,
`bmc_power_settle_seconds`, and for the wait before `hps-node power-off` forces a power
off `power_off_wait_seconds`, `power_off_guest_stop_seconds`,
`power_off_wait_max_seconds` (`docs/WORKLOADS.md` "Stop order on a node"). See
`docs/REGISTRY-KEYS.md`.

## Adding a driver

1. Write `lib/bmc/drivers/<name>` (bash, `#!/usr/bin/env bash`, `set -euo
   pipefail`, shellcheck clean) to the contract above. A Redfish device that
   differs from the standard only in paths or boot-override payloads can set the
   quirk variables documented at the top of `lib/bmc/redfish-common.sh` and call
   `rf_main` (see `hpe-ilo`, `dell-idrac`).
2. Make it executable. `hps-bmc set` finds it by name.
3. To have the audit choose it, add a rule to `lib/bmc/drivers.map` before the
   catch-all, and a case to `t/97-bmc.t`.
4. A driver without a console exits 5 for `console`; one with a console reads
   the credential from fd 3 and honours `BMC_CONSOLE_SECONDS` (see "Console").
5. Add `sensors` to it (Redfish drivers get it from `redfish-common.sh`; a chassis path that cannot be discovered is the
   quirk `RF_CHASSIS_DEFAULT`). Test it with PATH shims for `curl` or `ipmitool` as in
   `scripts/tests/test_p3_97_bmc_drivers.bats`: canned answers, an argv record,
   and an assertion that the credential is in no argv. The console shims are in
   `scripts/tests/test_p3_163_bmc_console.bats`.

## Proven live, and not

The `hpe-ilo` driver is proven on a real DL360 Gen9 (iLO 4 v2.76) through
`hps-bmc` (IPS-08 close-out, `inbox/archive/2026-11-11-IPS-08-modular-bmc-control.md`):
`status` in every lab chain since run 13; `pxe-once` in runs 14 to 17; `off`,
`on` and `force-off` in runs 16 and 17; `console` in run 17 (the serial console
captured to the NixOS login). `hps-node power-off` found `hps-bmc` beside it in
run 15. The credential is in the keysafe only; `lab/ilo.sh` and
`lab/secrets/ilo` are deleted, and the lab console tools call `hps-bmc console`.

Tested against shims only, never against a real device: the `ipmi`, `external`
and `redfish-generic` drivers, and `dell-idrac`. The `sensors` action is tested against fixtures in the shape of an iLO 4
and of a generic BMC (`scripts/tests/data/bmc-sensors`); a first read of the real iLO is the proof for `hpe-ilo`. `ipmi` cannot be used with the
DL360 because its iLO password exceeds IPMI 2.0's 20-byte limit. The audit's
`ipmitool` and DMI collection has not run on the DL360, and the audit image
build is not checked here.
