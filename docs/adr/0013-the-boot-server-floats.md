# ADR 0013: the boot server floats

- Status: accepted
- Date: 2026-12-10
- Tags: boot server, availability, state, bootstrap layer
- Follows: ADR 0012, which left open what moves the boot server and keeps it
  available

## Context

The boot server is the most critical service after boot. Today a disk host of the
bootstrap layer runs it "for ONE host that starts itself: no standby, no holder
rule" (`docs/BOOTSTRAP.md`, "The boot server on a disk host"). The state is copied
one way to every paired layer host (`docs/STATE.md`), and a start is refused while
another machine answers for the boot server's address or a foreign DHCP server
offers. Nothing notices a lost boot server and nothing takes
over.

The owner's ruling of 2026-12-10: the boot server floats. It can be started in a
few places and runs in one. An instance checks whether others are available, by
discovery on the network. The configuration is replicated, so any instance is
valid. The others run warm with one active. A warm instance takes over by itself
("self heal"). In normal use the boot disks of the disk hosts run it. The
mechanism is HPS's own. The DR host is not part of the float (below, "The DR
host").

## Terms

- Instance: the boot server of one layer host: the unit `hps-ips.service`, the
  image in the host's store, `srv/` and `hps-system/` on its state volume.
- Active: the one instance of a segment that serves (DHCP, DNS, TFTP, HTTP, the
  operator API, the dispatcher) and writes the state.
- Warm: an instance that holds the image, the code, the resources and a current
  verified replica, watches the active one and does not serve.
- Segment: the layer-2 network the service address lives on.
- Float daemon: `hps-ips-float`, a unit of the bootstrap layer on every host that
  names `IPS_IMAGE`.

## Decision

### One mechanism on the layer

The float daemon runs on the layer, outside the container, so it works when no
boot server runs anywhere. It decides whether this host's `hps-ips.service` runs.
The container does not decide; an operator verb does not decide in normal running.

### Discovery: a signed beacon on the segment

Every float daemon broadcasts a beacon on the boot server's bridge every
`ips_float_beacon_seconds` (default 2), UDP, port 7447, and listens for the
others. A beacon carries: cluster name, host name, role (`active`, `warm`,
`starting`, `held`), the generation of the state it holds (`srv/` when active,
`replica/current` when warm), the host's rank, a boot id and a sequence number.
It is authenticated with HMAC-SHA256 under the float key, a random key made once
per cluster in the state set (`hps-config/float.key`, mode 0600), which every
instance holds because the state is replicated. A beacon with a wrong or missing
MAC, another cluster's name, or a sequence that does not advance is dropped and
counted.

Why a beacon of HPS's own and not DNS-SD: the layer image carries `avahi-daemon`
for the names of the key servers and disables it by default, it carries no
browser, and an unauthenticated record could hold a takeover back or force a
demotion. The beacon needs core Perl only, runs in the gate on loopback and is
"similar discovery" in the owner's words. The DHCP guard's probe stays as a second
signal: it sees a boot server that is not a layer host (the seed of a new site,
the lab's external one).

A host with no float key yet (never seeded) cannot check beacons; it is `held`
and starts nothing until it is seeded.

### Warm

A warm instance is kept ready to serve within the takeover bound with no fetch
from anywhere. The owner's sentence of 10 December 2026: "warm can mean stopped,
as long as a method of syncing the data and state is running". Here the container
of a warm instance is stopped and the syncing is the float's own supply:

- the state: the existing push, every `ips_state_sync_seconds` (15);
- the code: the published `hps-system` tarball of the active instance's version,
  delivered when it changes;
- the resources and the image archive: delivered when they change
  (`ips-resources`, `ips-image` as loops of the active instance, with the room
  check they have);
- the container image loaded in the store.

The container of a warm instance does not run. A running second container would
read a replica while it is replaced and would hold the dispatcher's key in a
second live process; the receiver's rule that a holder never receives a copy
stays simple. The takeover is then a copy of the replica to `srv/` and a
container start. Its time is measured in the proof; if it is too long, a warm
container with its programs stopped (the stand-down form) is the next step.

`hps-bootstrap ips-status HOST` and the beacon say what a warm instance lacks
(state behind, code, resources, image); an instance that lacks one is `warm` with
`ready=no` and is a takeover candidate only when no ready one exists. A `state-lag`
issue exists already; `warm-not-ready` is added.

### The holder

`hps-ips-launch start` writes `<state>/live.holder` (host, boot id, generation,
time) before the container starts, and `stop-post` removes it. The receiver's
refusal reads that file (it replaces the `live/.holder` that nothing wrote).
`HPS::Bootstrap::Deploy::refuse_holder` reads the active host from the beacons
through the registry key `ips_active_host`, which the active instance writes at
its start.

### Takeover: self heal

A warm instance declares the active one gone when, for `ips_float_takeover_seconds`
(default 20), no authenticated `active` or `starting` beacon was heard AND the DHCP
probe from the bridge got no answer from the service address. Then:

1. Candidates are the ready warm instances heard in that time, itself included.
   The winner is the one with the highest generation, then the lowest rank
   (`ips_float_rank` of the host, default 100), then the lowest host name. A
   loser keeps listening; when the winner's `starting` beacon does not follow in
   10 seconds it runs the election again without it.
2. The winner beacons `starting`, runs the lone-host rule when it heard no other
   instance at all (below), copies `replica/current` to `srv/` (the seed's own
   code, with no generation floor: the active one is gone and cannot be asked),
   writes the holder file, puts the service address on the bridge, sends
   gratuitous ARP for it (`arping -U`, in the image), and starts the container.
3. The container starts as any boot server does. Paired nodes and layer hosts
   accept it with no new pairing: the replica carries the dispatcher's CA, key and
   certificate. It writes `ips_active_host`, which moves the generation, and the
   push makes the others current.
4. The winner beacons `active`. The issue `ips-takeover` records who took over,
   from whom, both generations and the time taken.

When two instances elect themselves within seconds of each other (each saw
only itself as a candidate), the loser's `hps-ips.service` is refused by the
holder check and is tried again every 15 seconds. A daemon that decides
`stay-warm` because it hears an authenticated `active` peer stops its own
`hps-ips.service` when the unit is not serving (`activating`, which includes
the wait for the next try, or `failed`), and logs one line saying so. A unit
that is `active` is not touched by this rule, and neither is one that is
`inactive`. The election rules are unchanged.

State written by the old active instance after its last completed push is lost
with it. That window is `ips_state_sync_seconds` plus one push; a new keysafe key
already waits for the targets before it is used, so a pool key is never in that
window.

### The lone-host rule

Carried over from the ruling of 28 November 2026. An instance that hears no other
instance at all, in a cluster whose state names other layer hosts, waits
`ips_lone_wait_seconds` (default 120; set from measurement) from the later of its
boot and the last beacon heard. Then it sends ARP requests for
`network_upstream_router`: with an answer it starts alone, without one it starts
nothing and tries again. A cluster whose state names one layer host only has no
wait: the host starts at once, as today. A cluster with no `network_upstream_router`
set starts after the wait and raises `ips-lone-no-router`.

### Two active instances meet

Detected by an `active` beacon heard by an active instance, or by the receiver's
refusal of a push to a holder. The higher generation keeps serving; a tie goes to
the lower rank, then the lower host name. The loser stops its container, removes
the address, moves `srv/` to `archive/<time>-gen<N>`, becomes warm and receives the
winner's push. Both raise `ips-met`; the loser's names the archive and the files
that exist on its side only or differ, by name. Nothing is merged. With
`ips_meeting_rule=person` the loser stops and archives in the same way and stays
`held` until `hps-bootstrap ips-float HOST --release`.

No fence is built. Two instances that cannot hear each other on one segment both
serve until they can; the lone-host rule and the two signals bound that case, and
the DHCP guard reports it.

### A returning instance

A host that boots finds an active beacon and becomes warm: it never starts its
container while an active one is heard, whatever `srv/` it holds. A `srv/` it still
has from a time it was active is archived when its generation differs from the
replica it then receives.

### The person's verbs

- `hps-bootstrap ips-float HOST`: role, peers heard, generations, readiness, the
  last election.
- `hps-bootstrap ips-float HOST --hold` and `--release`: a held instance never
  takes over (maintenance, an update of the standby first).
- `hps-bootstrap ips-float HOST --move --apply`: on the active instance's side,
  the state frozen and pushed to HOST, a signed grant to HOST, and as the last
  call the stop of the active instance (the grant is given before the stop, and
  outlives it by its 120 seconds, because the old instance can send nothing
  afterwards); the planned move, with no state lost.

The single-host cutover (`ips-standdown`) stays for a boot server that is not a
layer host.

### The DR host

The owner's ruling of 10 December 2026:

- The DR host is activated by a person only, when a human decides to invoke the DR
  plan.
- DR is used only when the business continuity built into HPS (the float among the
  instances of the cluster) has suffered an unanticipated catastrophic failure.
- DR may mean reinstalling on a new cluster, or reusing the existing one or parts
  of it.
- The DR host may be remote, reached over a VPN.
- The backup means is not yet defined, so the DR host is the last component to be
  built.
- The float has no DR form. A DR host is never a float instance and never takes
  over by itself.

### The lab

The lab has one physical machine. The second instance is a layer host outside it
on the same segment. Before any hardware, the float is proved on two test layer
hosts that share a segment.

## Build order

1. The holder file, the receiver's refusal on it, `ips_active_host`, and the seed
   form for a takeover.
2. The beacon: key, packet, sender, listener, the peers table, the status verb.
   No decision yet.
3. The decision loop: warm and active, the election, the lone-host rule, the
   address and gratuitous ARP, `--hold`, `--release`, the issues.
4. Warm readiness: code, resources and image kept current by the active instance.
5. The meeting of two active instances and the returning instance.
6. `--move`, the update rule (`refuse_holder` enforced, standby first).
7. The proof on two test layer hosts: the active one stopped hard, the time to
   serve again, a node booted and a workload started through the new one, the old
   one returning as warm, a split and a meeting.

## Consequences

- A lost boot server is noticed and replaced with no person.
- Every layer host that may serve holds the resources: the room on its state
  volume is that of the active one.
- Up to one sync interval of state changes can be lost at an unplanned takeover.
- The float key is one more secret in the state set.
- A cluster of one layer host behaves as today.
- Two layer hosts that float the boot server are each the other's key server
  (`key-server HOST setup --port 7500`, named in the other's `--key-server`), because the
  boot server lives on them and cannot hold the keys that open its own state volume.
  The role is recorded in `bootstrap.conf` (`KEY_SERVER`, `KEY_SERVER_PORT`,
  `KEY_SERVER_KEEP_PORT`) and `init` applies it again at every start of the host, before
  the state volume is opened and before anything waits for a key server. The keys are on
  `/hps-persist/tang`, which is mounted without the state volume. After a power cut of
  both hosts each one serves its keys at boot, so the pair opens its state volumes and
  comes back by itself. Not covered: a host set up before the record existed has no
  record until `key-server HOST setup` is run again, and a recovery key server remains
  the fallback for every other loss of both key servers; it is not built here.
