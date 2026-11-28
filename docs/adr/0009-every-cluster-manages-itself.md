# ADR 0009: Every cluster is managed through its own IPS, and the same at every level

- Status: accepted (recorded after the fact; the decision is built)
- Date: 2026-11-28
- Tags: operator, ctrl-exec, nesting, ips-admin, fractal

## Context

HPS clusters nest: a cluster's IPS can run as a container on a container host of
another cluster (`docs/CONTAINER-HOST.md`). The lab IPS, a nested cluster's inner
IPS (the scale-test clusters) and a real site's IPS are the same image. A way to
drive the lab that needed the outer cluster to reach inside, or the inner cluster
to know the outer, would exist only in the lab and would not be the way a site is
operated.

The owner's rulings of 11 November are recorded in `docs/OPERATOR.md`: "using
inside c-e is better representation of how it would be normally used - inside
clusters are not aware of the outside world", and "inside cluster should be
fractal of outside".

## Decision

A cluster is operated only through its own IPS, with a credential that IPS
issued, and nothing inside a cluster knows about anything outside it:

- No outside dispatcher pairs with the IPS and no outer HPS has access to it.
  The IPS's own ctrl-exec dispatcher is the only dispatcher.
- The IPS runs a local ctrl-exec agent, `ips.<cluster DNS domain>`, bound to
  `127.0.0.1` on port 7446, whose scripts are the `ips-admin` allowlist: one thin
  wrapper per tool, all through `ips-admin/ips-admin-exec`, which accepts only
  conservative argument tokens and never a file name.
- The operator API is the IPS's `ctrl-exec-api` with a TLS listener on
  `operator_api_listen`:7445, and `scripts/ctrl-exec-auth-hook.sh` lets an
  operator credential run only `ips-admin` scripts on `ips.<domain>`. Who may do
  what is ctrl-exec's decision (ADR 0007).
- `hps-op` is the client: it runs one `ips-admin` script and exits with its
  status. Nodes are never driven directly; an operator uses the IPS tools
  (`hps-node`, `hps-storage`, `hps-workload`), which use the IPS's dispatcher.
- The same image, agent, `ips-admin` scripts and operator API exist at every
  level, so `hps-op --cred <cluster>-operator hps-onboard list` is the same call
  against the lab, a nested cluster and a site.

## Consequences

- Whatever works one level down works one level up and on a real site; the lab
  is a test of the operator path itself.
- An operator tool is an `ips-admin` script or it is not available remotely. A
  value that does not fit the token grammar goes through a script whose input is
  not an argument (`hps-cluster-config-apply`, `hps-workload-define`,
  `hps-issues-input`, `hps-bmc-credential`).
- A credential works on the one cluster that issued it. An outer operator
  manages an inner cluster with a credential the inner IPS issued.
- Credentials and their scope are ADR 0007's and `bin/hps-operator`'s business;
  this decision says only where the boundary is.

## What to watch

- The IPS image has no executor, so the `ips-admin` profile (`run_as = root`,
  `no_new_privileges`) is declared and not applied: the agent runs the scripts as
  its own user, root (`docs/OPERATOR.md`, "The local agent").
- Anything a script reads from outside its arguments (a file, an environment
  variable) is outside the gate's token grammar and is reviewed as such.
