# ADR 0003 — ctrl-exec agent packaging and delivery to nodes

- Status: accepted
- Date: 2026-07-08
- Tags: packaging, ctrl-exec, alpine, rocky, node-manager
- Amended 2026-12-03: the OpenSVC apk and its build pipeline named below are gone; OpenSVC left the design (ADR 0012).

## Context

Every provisioned node must run the ctrl-exec agent — a Perl mTLS server
(port 7443) requiring `perl`, `perl-io-socket-ssl`, `perl-json` and the
`openssl` binary. Upstream ships Debian packages and a source tarball;
there is no Alpine apk and no rpm. Upstream's `install.sh` handles Alpine
package-manager mapping and service-user creation but installs no service
unit on OpenRC systems (it recognises only systemd and procd), and its
cert-renewal adoption timer is systemd-only. HPS already serves
self-built packages to nodes from its package repo (the OpenSVC apk,
built by `node-manager/alpine-3/TCH/BUILD/`) and delivers function
bundles plus `.init` sequences over CGI.

## Decision

- **Alpine nodes**: runtime dependencies install from the HPS-mirrored
  Alpine repo (`perl`, `perl-io-socket-ssl`, `perl-json`, `openssl`); the
  agent itself installs from the upstream release tarball served from
  `hps-resources/packages/`, driven by a new `n_install_ctrl_exec`
  function. HPS supplies its own OpenRC init script (delivered with the
  function bundle) because upstream has none.
- **Rocky nodes**: same tarball path until upstream gains rpm packaging
  (a planned contribution back to ctrl-exec).
- **Cert renewal adoption**: a renewed certificate is staged on the agent
  and promoted when the agent next starts (`ctrl-exec-agent promote-cert`).
  The boot server restarts its own agent after each maintenance pass when
  `ctrl-exec-agent cert-staged` reports a staged certificate
  (`hps-ctrl-exec-maintain`, amendment 2026-11-29). NixOS nodes that run
  ctrl-exec's NixOS module have its daily timer. The OpenRC init script
  promotes at start and HPS schedules no periodic agent restart on Alpine
  nodes; the boot server asks each node that reports a staged certificate to
  restart its own agent (the node action `agent-cert-adopt`, amendment
  2026-11-29). An Alpine node of the legacy `node-manager/base` path has no
  such action and adopts a staged certificate at its next boot or agent
  restart.
- **The privileged C executor is not deployed initially.** It needs
  libcap and kernel ≥ 5.12, is optional, and is mutually exclusive with
  async runs; it becomes a hardening phase once per-script privilege
  profiles are wanted.

## Rationale

The tarball is upstream's supported non-deb path and keeps HPS on
released artefacts instead of maintaining a fork or a bespoke apk build
(the OpenSVC apk build pipeline exists because upstream OpenSVC offers no
Alpine artefact at all — ctrl-exec's tarball plus four stock Alpine
packages makes that machinery unnecessary). Serving the tarball from
hps-resources keeps node installs offline-capable, consistent with every
other HPS-delivered artefact. A native apk (and rpm) remain the better
long-term answer and belong upstream, not in HPS.

## Consequences

- HPS pins a ctrl-exec release tarball in `hps-resources/packages/`;
  updating the agent fleet-wide means dropping in a new tarball and
  re-running `n_install_ctrl_exec` via ctrl-exec itself.
- The OpenRC init script is HPS-owned and must track upstream agent CLI
  changes (pre-1.0 upstream; breaking changes documented in its
  CHANGELOG).
- Without the C executor, scripts run as the agent user with no
  namespace/capability sandbox; the per-node `scripts.conf` allowlist and
  the single `hps-node` entry point are the containment boundary until
  the executor phase.

## Amendment 2026-11-09 (NixOS nodes)

The NixOS node and audit images (`nix/modules/hps-ctrl-exec.nix`) enable the
executor (`services.ctrl-exec-agent.executor.enable = true`): node operations
need root and device access (`/dev/zfs`, `/proc/self/mounts`), which the
unprivileged agent user under `PrivateDevices` cannot have. The statements
above about running without the executor describe the Alpine/OpenRC nodes as
first designed. A node booted from the stock starter, Alpine included, runs the
executor too (a static build in the local packages, `docs/BUNDLE.md`).
- Diskless TCH nodes rebuild their root on every boot, so agent install
  and pairing state must live in the apkovol/overlay or be re-established
  each boot — the enrolment flow (ADR 0002) must therefore be idempotent
  per boot cycle.

## Amendment 2026-11-29 (adoption of renewed certificates)

`hps-ctrl-exec-maintain` runs `ctrl-exec-dispatcher maintain` every 4 hours on
the boot server, and the agents stage the renewed certificates. Adoption is a
restart of the agent, which runs `promote-cert` first.

- The boot server's agent is the supervisor program `ctrl-exec-agent`. After
  each pass `hps-ctrl-exec-maintain` runs `ctrl-exec-agent cert-staged` and,
  when it exits 0, `supervisorctl restart ctrl-exec-agent`.
- A restart leaves running work to finish. The agent forks a child per
  connection (`bin/ctrl-exec-agent`, accept loop), an async run is a detached
  grandchild (`lib/Exec/Agent/AsyncRunner.pm`, `_spawn_detached`: `setsid` and
  a double fork), and ctrl-exec's own unit sets `KillMode=process` for that
  reason (`nix/module.nix`). The agent exposes no query for work in progress,
  and none is needed for this restart.
- The node bundle (`node-manager/bundle/init`) starts the agent and its
  executor as run-time services on NixOS and on Alpine, and it schedules no
  restart: no timer and no unit on the node. The agent promotes a staged
  certificate each time the bundle restarts it. The OpenRC init script of
  `n_ctrl_exec_install_openrc` has no schedule either. Alpine nodes keep their
  root in RAM and rebuild it at every boot.
- The boot server asks. After `adopt_staged`, `hps-ctrl-exec-maintain` runs
  `ctrl-exec-dispatcher ping --json` on the registered agents (the ping reply
  carries `staged`; `maintain --json` does not) and runs the allowlisted node
  action `agent-cert-adopt` on each agent that reports a staged certificate,
  except the boot server's own. The action runs `ctrl-exec-agent cert-staged`
  and, when it exits 0, schedules a restart of the node's agent a few seconds
  later (NixOS: a transient timer, as `svc_restart_later` does; OpenRC: the
  node's `hps-refresh-watch`, which runs in the init namespace, because the
  executor's private mount namespace has the agent's configuration read-only).
  The action is in the node bundle's allowlist and in
  `nix/modules/hps-ctrl-exec.nix`. A node without it is skipped. Bundle nodes
  on NixOS and on Alpine therefore adopt a staged certificate at the next pass
  without a reboot. Nodes of the `node-manager/base` path (their allowlist is
  `hps-node` only) and nodes whose bundle predates the action adopt it at their
  next boot or agent restart; an Alpine node booted before the action existed
  needs a reboot for the new watcher as well.
