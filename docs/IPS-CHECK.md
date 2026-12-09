# IPS self-check

`bin/hps-ips-check` answers one question: did this IPS come up healthy? A
degraded start otherwise shows only when a node boots and something fails much
later, with the cause in an unrelated log (a `411` on every `boot_manager`
POST, a ctrl-exec API that never came up, rsyslog not filing).

supervisord runs it once after every start (`program:hps-ips-check`,
`autorestart=false`, `--wait 60` for the HTTP port and the ctrl-exec API
socket). Run it by hand any time:

    /srv/hps-system/bin/hps-ips-check [--json] [--wait SECONDS]

Exit status: `0` no check failed, `1` at least one FAIL (or the result file
could not be written), `2` usage. A WARN never fails the run.

## Reading the result

Three places carry the same result:

- stdout: one line per check, `PASS|WARN|FAIL <check>: <reason>`, then
  `summary: N PASS, N WARN, N FAIL`. With `--json` stdout is the JSON instead.
- syslog: one line per check and the summary, tag `hps-ips-check`; rsyslog
  files them in `$HPS_LOG/ips/<date>.log`.
- `/srv/hps-config/clusters/$CLUSTER/services/ips-check.json`:
  `{timestamp, cluster, summary: {pass, warn, fail}, checks: [{name, status,
  reason}]}`. It is rewritten by every run, so its timestamp says when the
  IPS was last checked.

Start with the FAIL lines. The reason names what was seen (an HTTP status, a
missing file, a group name), so a FAIL can be acted on without re-running by
hand.

## As issues

`hps-monitor` runs this check on a schedule and turns a FAIL into an open issue (`docs/ISSUES.md`, `ips-check`):
every `monitor_ips_check_interval_seconds` (cluster key, default 600, 0 turns it off, 60 to 86400; read
afresh every tick), it calls `bin/hps-ips-check --json --no-logger` (at most 90 s) and logs one line per
result as `hps-monitor: host=ips.<domain> check=ipscheck_<name> state=<OK|WARNING|CRITICAL>`. The monitor's
own tick is shorter because the check makes HTTP, DNS and syslog probes and writes a log line; ten minutes
keeps the cost small and an issue about that old. Between runs the standing WARNING and CRITICAL lines are
repeated at every tick; a one-off `hps-monitor run` always runs it, `run --host` does not. Each run also
rewrites `<cluster services>/ips-check.json`, as a manual run does.

## The checks

| Check | PASS when | Notes |
|---|---|---|
| `boot_manager POST log_message` | an empty-body POST returns 200 | A `411` here is the lighttpd Length Required fault: node calls are POSTs with `--data-binary ""`. Writes one tagged log line. |
| `boot_manager cluster_variable` | `?cmd=cluster_variable&name=network_dns_domain` returns 200 and a non-empty value | |
| `nixos boot.json` | `/nixos/<latest pin>/<profile>/boot.json` returns 200 and JSON with `pin` | No `nixos/latest` is a WARN (no image built or seeded). |
| `tftp boot files` | `snponly.efi` and `undionly.kpxe` exist and are non-empty in the TFTP root | |
| `ipxe` | the TFTP root's `snponly.efi` matches the latest pin's `ipxe/ipxe.json`; the line reads `ipxe: pin <pin> <version>` | Otherwise a WARN reading `ipxe: image <Debian package version> (...)`: the latest pin has no iPXE, or the root does not hold it (see `docs/IPXE.md`). Only reads. |
| `dns ips`, `dns registry host` | dnsmasq answers for `ips.$DOMAIN` and for the first registry host with a `HOSTNAME` | No registry host is a WARN; no `dig` or `host` on the IPS is a WARN. |
| `ctrl-exec dispatcher`, `api`, `cli` | each is installed; `ctrl-exec-dispatcher --version` and `ctrl-exec-cli --version` are printed | The API server has no `--version`; its version is in the `api health` line. |
| `ctrl-exec api socket` | the `api_socket` of `ctrl-exec.conf` is a socket owned by the configured `api_socket_group` | |
| `ctrl-exec api health` | `ctrl-exec-cli --socket $SOCK health` succeeds (no target, no authentication needed) | |
| `rsyslog` | a `logger` message with a unique token appears in `ips/<date>.log` within 5 s | |
| `chrony` | a process named `chronyd` runs, and `chronyc tracking` answers with leap status Normal | The process is looked at first, without chronyc. No `chronyd` process is a FAIL reading `chronyd is not running`, with what can be read without credentials: the pid the pid file names and what that pid is now, supervisor's last line about chronyd in `supervisord.log` (`gave up: chronyd entered FATAL state`), and the last line chronyd wrote on stderr (`<log>/supervisor/chronyd.stderr.log`, which `hps-chronyd-start` writes: chronyd's stderr of the last start). Unsynchronised is a WARN (the cluster may have no upstream by design). `chronyd` running with `chronyc` unable to reach it is told apart by an NTP query to the IPS address (the address chronyd binds): answered is a WARN (`answering NTP on <address>:123; chronyc cannot reach its command socket from this caller`), not answered is a FAIL. |
| `disk resources`, `disk log` | space and inodes used on the filesystems of `$HPS_RESOURCES` and `$HPS_LOG` are below `monitor_disk_warn_pct` (default 80%) | At `monitor_disk_warn_pct` or more WARN, at `monitor_disk_crit_pct` (default 90%) or more FAIL; the higher of space and inodes counts (the grades of hps-monitor, `docs/MONITORING.md`). |
| `registry` | `cluster.db` of the active cluster is readable and the IPS address is set | |
| `pairing` | no host has `pair_failed_at` | A host with it is a WARN naming it: it missed its pairing window after every reboot the approver allows (ADR 0002, amendment 2026-11-12). Fix the cause and reboot it. |

## The chrony check and the command socket

`create-config-chrony.sh` writes `cmdport 0`. That closes the UDP command port of chronyd. chronyc then
reaches chronyd only through its Unix domain socket in the run directory (`/run/chrony/chronyd.sock`), which
a caller can open only when the file permissions of the socket and its directory allow it. The operator API
runs this check under the executor with the capabilities `0000000000000019` (CHOWN, FOWNER, FSETID: no
DAC_OVERRIDE and no DAC_READ_SEARCH) and groups `root,hps,ctrl-exec`, so a caller
can be refused the socket while chronyd runs and serves; which of the two applies here is not established. The chrony manual pages are not installed on the
build host, so the statement about the socket is chrony's documented behaviour as recalled, not read from
the pages here. What the check does not rest on it for:

- Whether chronyd runs is read from the process table (`/proc/<pid>/comm`), not from chronyc.
- Whether it serves is an NTP client query (perl; the image has no NTP client tool) to the IPS address
  that `bindaddress` names.
- `506 Cannot talk to daemon` is chronyc's text for any failure to reach chronyd. It is shown only as
  what chronyc said, never as the finding.

`bin/hps-chronyd-start` (the supervisor command of `program:chronyd`) removes the pid file and the command
socket of a previous run before it starts chronyd, because `/run` survives a restart of the container and
chronyd refuses to start when its pid file names a live process. Nothing is removed while a process named
chronyd exists, so a second start leaves a running chronyd alone. chronyd's stderr stays on syslog, as for every
program; the script also copies it to `<log>/supervisor/chronyd.stderr.log` (truncated at each start), so the reason it
exited can be read. chronyd remains the supervised process: the copy is a `tee` left behind by the `exec`.

## What is probed over HTTP, and why it is safe

The check is read-only. It sends boot_manager requests from the IPS's own
address, which has no registry host, so it probes only commands that change
no registry state for such a caller:

- `cmd=log_message` (POST, empty body): the handler calls `hps_log` and
  nothing else. `hps_log` writes one syslog line and only reads the registry.
  This probe is what catches a `411`.
- `cmd=cluster_variable&name=network_dns_domain` (GET): a registry read; a
  write (`value=`) is refused with 403 by the handler.
- `/nixos/<pin>/<profile>/boot.json` (GET): a static file.

`cmd=init` is not probed. From an address with no registry host the init
handler registers the caller as a held host, so probing it would add the IPS
address to the registry on every start. Commands that set state
(`set_status`, `host_variable` set or unset, `node_audit`) are not probed
either.

No secret is read or printed.

## Environment

`HPS_BASE` (default `/srv`), `HPS_SYSTEM_PATH` (default: the parent of
`bin/`), `CTRL_EXEC_DISPATCHER_CONF` (default
`/etc/ctrl-exec-dispatcher/ctrl-exec.conf`), `HPS_IPS_CHECK_SYSLOG_WAIT`
(seconds the rsyslog check waits, default 5).

# Boot readiness

`hps-ips-check --boot-ready [--wait SECONDS] [--json]` runs only the question
"do this IPS's boot services answer": dnsmasq running, DHCP and TFTP bound, the
first-stage files present, the HTTP boot path answering. Exit 0 ready, 1 not
ready, 3 cannot tell, 2 usage. It is the gate that `hps-workload start` of a
network-boot VM and `hps-bmc on` and `pxe-once` run first; see
`docs/BOOT-RELIABILITY.md`.
