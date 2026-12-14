# ADR 0002 — Registry-bound auto-approval for ctrl-exec node enrolment

- Status: accepted
- Date: 2026-07-08
- Tags: security, enrolment, ctrl-exec, trust-bootstrap
- Amended 2026-12-03: the OpenSVC join path and the om3 hook named below are gone; OpenSVC left the design (ADR 0012).
- Amended 2026-12-09: the window of a netbooted node starts when the boot server has served it its boot image (see the amendment at the end).

## Context

ctrl-exec enrolment is deliberately manual: an agent submits a CSR to the
dispatcher's pairing port (7444), both sides derive a 6-digit code from
the CSR, and a human visually compares the codes before running
`ced approve <reqid>`. There is no auto-approve, no pre-shared enrolment
token and no trust-on-first-use mode, and approval is not exposed over the
HTTP API. HPS provisions nodes by PXE with no human present, so the
approval step must be automated — and automating it bypasses the 6-digit
visual check, ctrl-exec's only built-in MITM defence during pairing.

HPS, however, holds provisioning state ctrl-exec lacks: it allocated the
node's MAC, IP (DHCP lease), hostname and lifecycle STATE, and it drove
the node's boot. That state can bind a pairing request to an expected
node far more strongly than the current OpenSVC join path (a 15-second
join token issued to any caller presenting a known MAC).

## Decision

An IPS-side approver auto-approves pairing requests **only** when all of
the following bind the request to a node HPS is actively provisioning:

1. The reporting caller's MAC exists in the host registry and its STATE
   is enrolment-eligible (INSTALLING, CONFIGURING, or NETWORK_BOOT for a
   RAM-booted NixOS node, or HELD for a held node running the audit image,
   which pairs so it can be inspected over ctrl-exec).
2. The pairing request visible in `ced list-requests --json` matches the
   registry allocation: the hostname's first label equals the allocated
   hostname (the agent registers under an FQDN whose domain is not
   HPS's to decide), source IP equals the node's DHCP lease address.
3. The request arrives within a short window of the end of the node's boot
   fetch (default 300 seconds, `CTRL_EXEC_PAIR_WINDOW`, matching the agent's
   `request-pairing --background --timeout`). The time is the host key
   `pair_window_at` (epoch), written when the boot server has finished serving
   the node its boot image (amendment 2026-12-09). A node with no
   `pair_window_at` has no window and is told as a late node is; an
   unreadable value refuses.
4. No approval has already been granted for this host in this
   provisioning cycle (`ctrl_exec_paired_at` unset in the host registry; the pre-IPS-07 name
   `ctrl_exec_paired` is read as a fallback).

On approval, `ctrl_exec_paired_at=<epoch>` is recorded in the host registry,
and for one release the same epoch under the old name `ctrl_exec_paired` (the
name reads as a boolean; it is not one: see `docs/REGISTRY-KEYS.md`).
A boot script of a RAM node clears both keys (`nixos_pairing_boot_begin`), since
it loses its certificate on every boot, and the end of the node's boot fetch
opens the dispatcher pairing window (`pairing-mode start`, one window at a
time; amendment 2026-12-09). The
approver closes the window shortly after approval (delayed, so the
dispatcher can deliver the certificate on the agent's next poll).
Requests failing any check are denied and logged. The node reports its
pairing reqid over the existing HPS API channel; the reqid itself is not
treated as a secret.

## Rationale

The compensating controls replace the visual code with a four-way binding
(identity allocation, network address, lifecycle state, time). An
attacker on the provisioning LAN must race a legitimate node during its
own provisioning window while presenting its allocated IP and hostname —
strictly harder than defeating the current MAC-only join-token issuance,
which requires only a spoofed MAC at any time. The provisioning network
is by design an isolated segment, further limiting the attacker
population. All post-enrolment traffic is mutually authenticated TLS, so
the exposure is confined to the pairing window.

## Consequences

- The residual risk is an on-LAN attacker racing a node inside its
  provisioning window with a spoofed IP and hostname. Accepted for the
  isolated provisioning segment; documented in docs/SECURITY.md when the
  threat model is written.
- An HMAC single-use pairing ticket from `HPS::Keysafe`, if ever needed, can
  be layered as a second factor later without redesign — the reporting call
  gains a ticket parameter and the approver gains a validation step.
- The approver must run on the IPS (where `ced` and the CA live);
  approval never crosses the network.
- Re-provisioning a node requires clearing `ctrl_exec_paired_at` (and `ctrl_exec_paired`,
  and unpairing/revoking the old cert) as part of the reinstall path.
- From ctrl-exec 0.14.3 the agent registers under the HPS-chosen name
  (`request-pairing --name`) and the approver passes `approve --replace`,
  so re-pairing a node replaces its previous registration; older agents
  and dispatchers are detected and used without those options.
- ctrl-exec's short pairing timeout means the approver must poll promptly;
  it is triggered by the node's report rather than by periodic scan.

## Amendment 2026-11-12: when pairing does not go through at once

Incident, s1 after a host reboot: six nodes booted and asked to pair at once.
The approval jobs waited behind a 30 s `storage-up` in the one serial job
runner, the approver's 15 s wait gave up and the request read as missing (403),
the first approval closed the pairing window under the five others, and their
retries (hps-node-init, Restart=on-failure, 30 s apart) came after their own
windows and were refused by check 3. Rebooting each VM by hand was the only recovery. Check 3 is
unchanged and stays the security control; what changed is around it.

The approver answers with a reason
:   `ce_approve_pair_request` returns 0 approved, 3 not yet, 4 outside the
    window, 1 refused, and sets `CE_PAIR_REASON`. The API
    (`action ctrl_exec_pair_request`) turns that into the HTTP code the node
    acts on, with a JSON body `{error, code, reason, details, window_left,
    last_boot_at, timestamp}`:

| HTTP | reason | meaning | the node |
|---|---|---|---|
| 200 | `paired` | approved | waits for the certificate |
| 503 | `pending` | a pairing job did not finish within `CTRL_EXEC_PAIR_REQUEST_TIMEOUT` | retries |
| 503 | `unknown_request` | the dispatcher holds no pending request with that reqid | requests pairing again, retries |
| 503 | `no_request` | no reqid was given (the node has none yet); inside the window | retries |
| 410 | `outside_window` | the request came after the window (check 3); `pair_reboots` counted | reboots into netboot |
| 403 | `reboots_exhausted` | outside the window after `CTRL_EXEC_PAIR_MAX_REBOOTS` (3) reboots; `pair_failed_at` set | stops, logs at error |
| 403 | `refused` | any other failed check (state, address, hostname, already paired, malformed reqid, no `last_boot_at`) | stops |

Approval never waits behind other jobs
:   The root job runner runs the pairing kinds in their own lane (ADR 0006).
    One approval waits at most `CTRL_EXEC_PAIR_REQUEST_TIMEOUT` (300 s) in
    total for its pairing jobs: the node's own request timeout
    (`HPS_PAIR_TIMEOUT` in `hps-pair`, the `request-pairing --timeout`), so the
    IPS never gives up on a request the node still holds open. The two
    constants are kept equal (a bats test checks the IPS one is not shorter).

The window is not closed under other waiting nodes
:   After an approval (and after a refusal for check 3) the dispatcher's
    pairing listener is closed only when no other host is still within its own
    window and unpaired (eligible STATE, `pair_window_at` at most
    `CTRL_EXEC_PAIR_WINDOW` ago, no `ctrl_exec_paired_at`); otherwise it stays
    open, and the log names how many wait and when the last window ends.

The node retries, then reboots, then stops
:   `hps-pair` (run by `hps-node-init` and `hps-audit-pair`) reports its reqid
    and retries a 503 after 5, 10, 20, 40, 60, 60 ... s, each wait cut so the
    next ask lands no later than just after its window ends (the window is
    counted from its own boot until the IPS's `window_left` replaces it; the
    node's boot is a little after the end of its fetch). A
    410 makes it run `systemctl reboot`: the netboot issues a new boot script,
    which renews `pair_window_at` and with it the window (a new boot script clears it, the end of the next fetch writes it). The IPS counts these
    reboots in the host key `pair_reboots` and allows three; the next late
    request is a 403 `reboots_exhausted` and records `pair_failed_at`. A
    pairing removes both keys. A 403 makes `hps-pair` exit 3, and the units
    carry `RestartPreventExitStatus = 3`, so the node stays up, unpaired, with
    the reason in its journal. `hps-monitor` logs `state=PAIR_FAILED` for it
    (every 10 minutes) and `hps-ips-check` reports a WARN `pairing` naming it.
    Every attempt is logged on the node with the code and reason. Recovery:
    fix the cause, then reboot the node (a pairing clears the keys).

Still one listener for the IPS (IPS-17)
:   The dispatcher listener is opened for `CTRL_EXEC_PAIR_WINDOW` by the first
    end of a boot fetch and an open while it runs does not extend it, so a host that
    boots late in another host's window can find it stopped before its own
    window ends. Its retries then get no reqid and ask with an empty one
    (503 `no_request` until its window ends, then 410 and a reboot, which
    reopens the listener). A per-node window (IPS-17) removes this.

## Amendment 2026-12-01: a host HPS does not boot, registered by hand

Owner ruling of 1 December 2026. Until now an agent paired only on a machine the
IPS had just netbooted: the node's last boot script (`last_boot_at`) was the
event that opened its window. The ruling adds one other case: a machine HPS does
not boot (a plain Debian "bootstrap layer" host, role `BSL`) is registered by hand,
an operator opens a pairing window for it, and a script on that machine
(`bootstrap/scripts/agent-setup`) installs its packages and the ctrl-exec agent
and pairs.

The case
:   `hps-onboard add` records the host with `STATE=UNMANAGED`, the address and
    name the operator chose, `added_by` and `added_at`. `hps-onboard pair-open
    <host> [--seconds N]` (60 to 600, default `CTRL_EXEC_PAIR_WINDOW`) is the
    only thing that opens its window: it writes `pair_open_at` (epoch),
    `pair_open_seconds` and `pair_open_by`, clears `ctrl_exec_paired_at`,
    `ctrl_exec_paired` and `pair_open_used_at` as the boot path does, and opens
    the dispatcher's pairing window. `ce_approve_pair_request` approves a host
    with `STATE=UNMANAGED` only when that window is open now and unused.

What binds it, unchanged
:   Checks 2 and 4 hold as written: the request's source address equals the
    registry `IP`, the request's name equals the host's FQDN
    (`<HOSTNAME>.<cluster dns domain>`), the reqid is well formed and held by the
    dispatcher, and the host is not already paired in this window
    (`ctrl_exec_paired_at` unset). One pairing uses the window: the approval
    writes `pair_open_used_at`, and a used window approves nothing more. Check 1's
    list of states gains `UNMANAGED` and no other; check 3 for `UNMANAGED` reads
    the hand-opened window in place of `last_boot_at`.

The answer
:   An `UNMANAGED` host with no window, an ended one, a used one or an unusable
    one is refused: return 1, reason `no_window` (HTTP 403, `reason` in the body),
    which the host-side script tells from the other refusals. It is never the
    reboot answer (410, `outside_window`): a host HPS does not boot has nothing to
    reboot into, and no `pair_reboots` is counted. A request with no reqid yet,
    inside the window, is the usual 503 `no_request`.

What it does not change
:   Every other state behaves exactly as before; `scripts/tests/test_p3_400`
    pins each state's answer and was written and run before the change. A
    netbooted host's rules, windows and reboot counting are untouched. The
    dispatcher's window is still one listener: it is closed after an approval
    unless another host waits, and an `UNMANAGED` host inside its open window
    counts as waiting. The `api_*_after_pair` hooks do nothing for such a host
    (the storage, net and om3 hooks by their own conditions; the workload
    autostart by a guard on `STATE=UNMANAGED`). `ctrl_exec_paired_at` is
    recorded as before, so `hps-onboard forget` unregisters the agent as for any
    host.

Residual risk
:   An on-LAN attacker must still race the operator's window with the registered
    address and the host's FQDN, as for a netbooted node; the window is opened by
    a person, for a named host, for at most 600 seconds, and serves one pairing.
    The binding to the registered address is the strong check; an operator who
    registers a wrong address makes the host unable to pair, not another one able
    to.

## Amendment 2026-12-09: the window starts when the boot image has been served

Owner ruling of 9 December 2026. The window of a netbooted node started when the
boot server issued its boot script. A slow boot spent the window downloading its
boot image (the initrds are about 1.5 GB; the Debian bootstrap image is a
squashfs) over a slow link and asked to pair after the window had gone: 410, a reboot,
and the same again until `pair_failed_at`. The window now starts when the boot
server has finished serving that node its boot image, and has the same length
(`CTRL_EXEC_PAIR_WINDOW`).

The rule
:   A boot script that makes a node pair (`nixos_emit_boot`,
    `nixos_emit_starter_boot`, `alpine_emit_starter_boot`, `ipxe_boot_debian`)
    calls `nixos_pairing_boot_begin`: it clears `ctrl_exec_paired_at`,
    `ctrl_exec_paired` and `pair_window_at`, and writes `pair_fetch_at`. It
    opens no listener. `ce_pairing_window_start` (called at the end of the fetch)
    needs `pair_fetch_at`: it writes `pair_window_at`, removes `pair_fetch_at`
    and opens the dispatcher's listener for `CTRL_EXEC_PAIR_WINDOW`. Check 3,
    the list of hosts that keep the listener open and the reboot counting read
    `pair_window_at`. A node that never finishes the fetch keeps `pair_fetch_at`
    and has no `pair_window_at`: it gets no window, and its pairing request, if it
    ever comes, is answered 410 `outside_window` (`pair_reboots` counted). A
    second fetch by the same node is a new boot script: it clears the window and
    the next end of fetch starts another. `last_boot_at` is unchanged and is no
    longer read by the approver.

The end of the fetch, per path
:   The boot server serves kernel, initrd and the extra initrds as static files
    through lighttpd, which has no hook at the end of a response, and its access
    log goes to syslog; the boot script is the one place the end is known. The
    script of a kernel and initrd boot (NixOS pinned and audit images, the NixOS
    starter, the Alpine starter) carries, after its last `initrd` line and
    before `boot`, `imgfetch --name hpsfetched <cgi>?cmd=boot_fetched` and
    `imgfree hpsfetched` (`ipxe_with_fetch_done`): iPXE runs the lines in order,
    so the request is made when the last of those files has arrived, and the
    boot manager answers it with `ce_pairing_window_start` for the requesting
    host. The Debian bootstrap image fetches its `rootfs.squashfs` in its
    initramfs, after iPXE has ended, so its script carries no such request; the
    end is the first request the booted system makes, the hook's
    `cmd=node_bootstrap`, which calls `ce_pairing_window_start` too. For a
    starter that request is a fallback when the iPXE request was lost, and does
    nothing when it was not.

First contact of a built image (amendment 2026-12-14)
:   The iPXE request was never seen to take effect on a live boot server, and a
    built NixOS image (the builder) makes no `cmd=node_bootstrap` request, so it
    got no window and was refused for ever. The first request such an image
    makes after its kernel has booted, `cmd=get_remote_functions` (made by
    `hps-node-init`), calls `ce_pairing_window_start` too. It starts a window
    only when `pair_fetch_at` is pending, and removes it, so a repeat request in
    the same boot, or a host whose iPXE request arrived, changes nothing and
    does not move `pair_window_at`. The request is tied to the host by the
    source address as before. The `cmd=boot_fetched` branch now logs every
    request it receives.

What the signal is
:   It is the host's own request, made from the boot script the boot server
    issued, not an observation of the transfer. A host that asks for
    `cmd=boot_fetched`, `cmd=get_remote_functions` or `cmd=node_bootstrap` without having fetched the image
    gets the window it would have had from asking for the boot script (it
    needs a boot script issued to it first, and the answer binds the request to
    the registered address and FQDN as before), and one request per boot script
    starts a window.

Not covered
:   The Alpine starter's stock initramfs installs its base packages from the
    IPS's repository after iPXE has ended; the window starts when the kernel and
    initramfs have been served, so a slow package install still spends it
    (`cmd=node_bootstrap` of the apkovl hook comes after it and is only the
    fallback). A hand-opened window (`hps-onboard pair-open`, the amendment of
    2026-12-01) is unchanged.
