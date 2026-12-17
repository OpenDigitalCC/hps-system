---
title: "HPS operator menu"
subtitle: "Cluster settings and status from a console menu or a browser"
brand: plain
---

# What it is

The operator menu is a ccfe instance named `hps`. It shows the settings of a cluster as forms and the state of
a cluster as menus. The console and the browser show the same tree, because `ccfe-web` serves the files that
the console reads. Every item calls one operator verb through `hps-menu-op`, which reaches the cluster's own
boot server through the operator API (`docs/OPERATOR.md`).

This is the first part of the plan in `plans/ccfe-control-layer.md`. It has the menu skeleton, the read-only
Manage and status branch, the Cluster settings forms, New cluster, and the Hosts actions that take a machine from
its first boot request to a role (offered, adopt, ignore, audit facts, role, forget). The Status, Storage,
Workloads and Issues branches only read; the Hosts actions change the registry, and each asks first.

The menu is also in the boot server container image, where it is named the HPS Console TUI: a person who starts
the container on their own machine configures a new cluster from it. The sections "The HPS Console TUI in the
container image", "New cluster" and "New machines, adopt, ignore and the role" describe that use.

Tree of the repository
: `operator-menu/hps/` is the ccfe tree that is installed (`hps.menu/`, the menus `hps-*.menu/`, the forms in
  `hps.d/`, and `hps.conf`). `operator-menu/bin/` holds the helper programs. `operator-menu/fixtures/` holds
  the catalogue the generator is tested with.

Helper programs
: `hps-menu-op` is the wrapper every item calls. `hps-menu-pick` fills the pick-lists. `hps-menu-settings` is
  what the settings forms run. `hps-menu-newcluster` and `hps-menu-hosts` are what New cluster and the Hosts items
  that render a screen, adopt, or assign a role run. `hps-menu-local` is the client of the container image (it runs
  as root and is not on the account's `PATH`). `hps-console` starts the menu on a terminal. `hps-console-install`
  and `hps-console-web-start` are the container's start-time steps. `hps-menu-gen-settings` writes the settings
  forms from the question catalogue; it runs where the source is and is not installed.

# The menu

Three levels, as a person sees them.

```
HPS operator menu
  New cluster                     state; check, create, save to a file, check a file, create from a file
  Define and launch a cluster     machines seen; define (writes the definition file); where the files are;
                                  show a file; check the plan; launch in the background; progress; restart
  Cluster settings
    Cluster settings: check       a dry run of the original configure questions
    Cluster settings: apply       asks first, then writes
    Cluster settings: save to a file
    More settings: check          the further decisions of docs/IMPLEMENTOR.md
    More settings: apply
    More settings: save to a file
    Load a file and check it
    Load a file and apply it
  Manage and status
    Status                        cluster check, attention, open issues, capacity,
                                  state copy, key servers, maintenance window
    Hosts                         list, names and addresses; new machines (offered), adopt, ignore,
                                  ignored machines, stop ignoring (each with a check); held machines,
                                  audit facts and possible roles, choose the role of a held machine;
                                  forget a machine (check, then forget); show, resources, disks and
                                  network status of one host; power; drain and undrain
    Storage                       storage status of one storage host; volumes; storage up and down;
                                  take a disk out of a pool and put it back (each with a check)
    Workloads                     list; status, report and console tail of one workload; define from a
                                  file, create, start, stop, restart, destroy (each with a check)
    Maintenance                   show, open, close
    Tenants                       list, show, set and remove an allocation; logins: list, issue, revoke
    Issues and logs               open issues, all issues, show one; events, audit,
                                  boot server log, the log of one host
```

A pick-list opens with F2 on a host, workload or issue field. The list comes from the cluster through
`hps-menu-pick`. A log form has fields for the number of lines, a time limit (`30m`, `2h`, `1d`), a word to
match and the lowest level.

# Cluster settings

The first form asks the questions of the original `cli/cluster-configure.sh` in its order: description, DNS
domain, boot interface (with the interface address, which the script took from the interface), DHCP range size,
the storage networks (count, base VLAN, subnet base, mask, jumbo frames) and the syslog, DNS and time servers.
The second form, More settings, holds the further decisions that `docs/IMPLEMENTOR.md` names.

Type, default, required flag and prompt of every field come from `hps-cluster-config questions --json`.
`operator-menu/bin/hps-menu-gen-settings` writes the six forms of `operator-menu/hps/hps.d/` from it
(`settings-check`, `settings-apply`, `settings-save` and the three `settings-more-*`). A ccfe form has one
action, so Check, Apply and Save to file are three forms of the same fields. A test fails when the committed
forms differ from what the generator writes from the catalogue.

The form starts with the values the cluster holds now, read through `hps-cluster-config export`.

Check
: Runs `hps-cluster-config apply --dry-run` through the operator API's `hps-cluster-config-apply` form, with the
  `key = value` lines as the run's input. The output shows what would be written, or each refusal with its key.

Apply
: Asks for a confirmation, then writes. Every field with a value is sent, as the original script sent every
  answer. A field left empty is left out.

Save to file
: Writes the `key = value` file named in the file field (default `~/hps-cluster.conf`) with mode 0600, by a
  temporary file and a rename. `hps-cluster-config apply FILE` takes the file.

Load a file and apply it
: Reads a `key = value` file (or a JSON object) of at most 256 KiB, checks it as a dry run or applies it after a
  confirmation. A file written by hand follows the same route as the forms.

network_layout is shown in More settings as a read-only field. The workload network layout is a JSON object and
is edited in the file.

New machines and Audits at once
: The keys `onboard_new_machines` (`offer` or `audit`) and `audit_max_concurrent` (0 to 1000, 0 means no limit)
  are in More settings, generated from the catalogue like every other field. A cluster that has never set
  `onboard_new_machines` audits a new machine at once, so the field shows `audit` until it is set. The meaning is
  in "New machines, adopt, ignore and the role".

# The HPS Console TUI in the container image

The boot server image carries ccfe, the menu tree and the helpers. A person starts the container on a machine of
the hardware's network (the `hps-container` README gives the `docker run` and compose lines, with
`--network host` and `--privileged` as the image needs them) and opens the menu in either way below.

On a terminal
: `docker exec -it NAME hps-console`. It needs a terminal. A serial line or a terminal whose `TERM` curses does
  not know (empty, `dumb`, `unknown`) is given `vt100`.

In a browser
: `https://ADDRESS:8017`, where ADDRESS is an address of the machine that runs the container. The certificate is
  self-signed. The page asks for the account `hpsconsole` and its password.

The web TUI listens when the boot server has no cluster and when it has one. `HPS_CONSOLE_WEB_LISTEN` (default
`0.0.0.0:8017`) sets the address and port; `HPS_CONSOLE_WEB=off` leaves the web TUI out.

Password of the web account
: Generated at the first start and set on the account `hpsconsole`. Its verifier, a SHA-512 hash and never the
  password, is stored in the replicated state, `hps-config/console-web.hash` (mode 0600), so the boot server keeps
  the same login when it floats: after a cutover or a takeover the new instance gives the account that hash at its
  start and accepts the password it had before. The plain password is written once to `/srv/console-web-password`
  (the `srv` directory on the volume, beside `hps.conf`), mode 0600, root, for you to read and then delete; it is
  never in a log, an event, a registry or the state. A boot server that has only that file from an earlier version
  has its hash stored in the state at the first start of this version (the file is kept; the migration runs once).
  If the state is frozen at that start nothing is stored and the old password stays in force until the first start
  after the thaw. To set a new password, run the operator verb `hps-console-password-reset`
  (`hps-op --cred FILE hps-console-password-reset`, or `hps-console-password reset` in the container): it prints
  the new password once on standard output, stores the hash in the state and removes the old plain file. It is
  refused while the state is frozen, because it writes state (`hps-state thaw` first).

Login model
: `ccfe-web` starts as root with `--auth pam --users hpsconsole`. A PAM login in the container is the first
  form. Signing in with an operator credential comes later and is not built.

The unconfigured state
: With no cluster, `run-hps.sh` brings up the ctrl-exec dispatcher, writes the core supervisor configuration and
  the web program, and starts supervisord with that one program. No cluster service runs: there is no DHCP, DNS
  or boot service until a cluster is created. After New cluster creates a cluster and starts its services, the
  services run beside the web program.

At every start `hps-console-install` copies the helpers to `/usr/local/bin` (and `hps-menu-local` to
`/usr/local/sbin`), writes `/etc/hps-menu/cluster.conf` with `HPS_MENU_OP = local`, installs the instance with
`ccfe-build install-instance hps --system`, and sets up the web account, its `sudoers.d` line and its PAM service.
Each step changes a file only when it differs, so a second start changes nothing. When ccfe is not in the image
it logs one line and the menu is not installed.

The local client
: `HPS_MENU_OP = local` makes `hps-menu-op` run `hps-menu-local op TOOL ARGS`, as root (through `sudo -n` for the
  web account, whose one sudo line is that program). The tool must be a wrapper in `ips-admin/`, the list of the
  operator API's agent, and goes through `ips-admin/ips-admin-exec`, the gate the operator API uses: the fixed
  tool table, the argument rule, the narrowed verbs and the freeze rule. A verb the gate refuses is refused, with
  the gate's message and exit 2, and the call is recorded under the syslog tag `ips-admin`. The environment is
  cleared, `setpriv --no-new-privs` is applied, and the caller is named `console-USER`. The difference to the
  operator API is that the agent's capability-bounding profile does not apply; the gate is the same.

New cluster is the one route outside the operator API, because no operator exists before the first cluster.
`hps-menu-local bootstrap` runs `scripts/cluster-bootstrap.sh` with a fixed list of options (`--force` and
`--network-add` are not among them; `--onboard-new-machines` and `--audit-max-concurrent` are) and is refused
once a cluster is active.

# New cluster

The entry shows the state first: no cluster yet, or `A cluster already exists: NAME.` and the forms refuse to
run. The fields are the first questions of the original script, with its defaults.

Name
: The cluster name. Required.

Description
: Defaults to the name.

DNS domain
: Default `cluster.local`.

Interface
: A pick-list (F2) of the interfaces that have an IPv4 address. The network, the boot server address and the
  broadcast address are read from the interface. `cluster-bootstrap.sh` does not give an interface an address, so
  an interface without one is refused with that said.

DHCP range
: A size (default 100) taken from the top of the network, or an explicit `START-END`.

Storage network
: Yes or no (default yes), with a network (default `10.31.0.0/24`, VLAN 31). One storage network is built by
  this route.

Start services
: Yes by default: after the bootstrap, the form starts the cluster's services as question 20 of the original
  script did.

New machines
: `offer` (the default) or `audit`: what a machine the cluster does not know gets at its first boot request.
  `offer` holds it until a person adopts or ignores it; `audit` audits it at once. It is the cluster key
  `onboard_new_machines`, written into the new cluster.

Audits at once
: How many audits run at the same time, 0 to 1000 (default 5; 0 means no limit). It is the cluster key
  `audit_max_concurrent`, written into the new cluster. Left out of the file it is 5.

Check
: A dry run: `cluster-bootstrap.sh --check` accepts or refuses the arguments, prints the plan and writes nothing.

Create
: Shows the command, asks for a confirmation, runs `scripts/cluster-bootstrap.sh` and, when Start services is
  yes, `scripts/cluster-start-services.sh`. For the sample answers name `lab`, interface `eth1` at
  `192.0.2.1/24`, DNS domain `lab.test`, range size 100 and the default storage network, the command is
  `scripts/cluster-bootstrap.sh --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1
  --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain lab.test --storage-network 10.31.0.0/24
  --onboard-new-machines offer --audit-max-concurrent 5`.

Save to a file, Check a file, Create from a file
: The answers as `key = value` lines (`name`, `description`, `dns_domain`, `interface`, `network`, `ips_ip`,
  `dhcp_range_size`, `dhcp_range`, `storage_network`, `start_services`, `onboard_new_machines`,
  `audit_max_concurrent`), written with mode 0600 (default `~/hps-new-cluster.conf`). Check a file and Create from
  a file read the same file and follow the route of the forms. An unknown key and a key given twice are refused.

# New machines, adopt, ignore and the role

A machine that boots from this server and is not in the registry is handled by the cluster key
`onboard_new_machines` (`docs/OPERATOR.md`, "Adopt, audit, role"). A new cluster offers (`offer`): the machine
waits, unaudited, for a person to adopt or ignore it. A cluster that has never set the key audits at once
(`audit`). The Hosts menu has one item for each step, in this order. Each form that writes has a check form beside
it (a dry run), and asks first.

New machines (offered)
: `hps-menu-hosts offered`, which reads `hps-onboard offered --json`. Each waiting machine is shown with its MAC,
  the address it asked from, the number of boot requests, vendor, product and serial when the boot request carried
  them, and when it was first and last seen. When the cluster is in `audit` mode the screen says in one sentence
  that new machines are audited at once and that New machines is set to `offer` in Cluster settings, More cluster
  settings.

Adopt a machine
: The machine is picked with F2 from the offered ones, or `all`. Check runs `hps-onboard adopt TARGET --dry-run`.
  Adopt asks first and runs `hps-menu-hosts adopt TARGET`, which runs `hps-onboard adopt TARGET` and then says that
  each machine is audited next and that it is watched under Held machines.

Ignore a machine
: The machine is picked from the offered and the held ones. An ignored machine is not audited and not offered
  again: its later boot attempts from this server are sent to the machine's own disk. Check runs
  `hps-onboard ignore HOST --dry-run`; Ignore asks first and runs `hps-onboard ignore HOST`. A machine that has a
  role is refused by the product.

Ignored machines and Stop ignoring a machine
: Ignored machines is `hps-menu-hosts offered --ignored` (`hps-onboard offered --ignored --json`, with the time
  each was ignored). Stop ignoring picks from the ignored ones; Check runs `hps-onboard unignore HOST --dry-run`
  and the action, after asking, runs `hps-onboard unignore HOST`. The machine is offered again.

Held machines
: An adopted machine waits here once it is audited. `hps-menu-hosts held` says so in two lines and then lists the
  machines with `hps-onboard list`, whose AUDIT column says for each whether its audit is stored.

Audit facts and possible roles of a machine
: A held machine is picked (F2). `hps-menu-hosts roles HOST` reads `hps-onboard roles HOST --json` and shows it
  in at most 80 columns: the facts first (vendor, product and serial; CPUs; hardware virtualisation; memory; each
  disk with its size and kind, and a note on a disk a pool cannot use; the network interfaces with their speed;
  the GPU; the labels, among them the `hw-` ones the audit sets), then each role the product knows with its name,
  AVAILABLE or NOT BUILT, ELIGIBLE, NOT ELIGIBLE or NOT CHECKED, and the reason on the lines under it. A role that
  is not built shows `-` for eligibility. The screen is rendered here, because the product's plain output of
  `roles` has no NOT CHECKED state and its role lines run past 80 columns.

```
FACTS FROM THE AUDIT
  Machine         Dell Inc. PowerEdge R640, serial ABC1234
  Virtualisation  NO (no vmx or svm: no KVM guests)
  Disks           3, 2 usable for a pool
    sda       447.1 GiB  ssd     INTEL SSDSC2KB48
ROLES
  Role                           Built     Audit
  Storage host (SCH)             AVAILABLE ELIGIBLE
      2 whole disks for a pool (largest 3.7 GiB)
  Compute host (KVM) (TCH)       AVAILABLE NOT ELIGIBLE
      no hardware virtualisation (neither vmx nor svm in the CPU flags): ...
  Disaster recovery host (DRH)   NOT BUILT -
      not designed yet
```

Choose the role of a held machine
: One form. The held machine is picked first (F2). F2 on Role then lists the roles of that machine, from
  `hps-onboard roles MAC --json`: only the roles with `available` true that `assign` hands out (`BSL` is
  registered by hand, so it is left out), each with its eligibility and reason, a role the audit rules out marked
  NOT ELIGIBLE. F2 on Profile lists the profiles of the chosen role. OS release (F2 lists the synced ones, the
  newest is the default), Pin (optional) and Override eligibility follow. Override eligibility is `no` unless set
  to `yes`. Enter asks first, then runs `hps-menu-hosts assign MAC --type T --profile P --os OS [--pin PIN]
  --override yes|no`, which runs `hps-onboard assign MAC --type T --profile P --os OS [--pin PIN]`, with
  `--override-eligibility` added only for `yes`. With `yes` the helper first prints the requirement the audit says
  the role fails and that the role is assigned over it. With `no` a role the audit rules out is refused by the
  product (exit 3) when the cluster offers; when the cluster audits at once the product notes it and assigns.

How the Role list depends on the machine
: ccfe lets a pick-list command read the other fields of the form: they reach it as the environment variables
  `CCFE_FIELD_<id>` (`ccfe_form(5)`, "Output, pick-lists and confirmation"). `hps-menu-pick roles` reads
  `CCFE_FIELD_MAC` and `hps-menu-pick profiles` reads `CCFE_FIELD_MAC` and `CCFE_FIELD_TYPE`. So the choice is one
  form. With no machine chosen the list says to choose it first. The text of a confirmation is fixed by ccfe, so
  the failed requirement is shown in the Role list while choosing and in the first lines of the output, not in the
  confirmation.

Forget a machine
: A check form (`hps-onboard forget HOST --dry-run`) and a form that asks first and forgets. Forget works on an
  offered or an ignored machine as on a held one.

# Management actions

Under Manage and status, Hosts (Power, Drain), Storage, Workloads, Maintenance and Tenants hold the actions that
change the cluster. Every item runs one operator verb through `hps-menu-op`, so the `ips-admin` gate decides what is
admitted. A verb that has a dry run has a Check item beside the item that acts; a verb that has none says so in the
text of its form and says what will happen. An item that writes asks first. Every form fits an 80-column terminal.

Reads and writes
: The read items change nothing and need no confirmation. While the state is frozen the gate refuses every write and
  shows its own message (`ips-admin: refused: the state is frozen`). Reads that the gate keeps open while frozen
  (power state, host VM list, maintenance show, workload list and status, storage volumes) still work. The tenant
  reads are not on the gate's frozen-open list, so they are refused while the state is frozen.

The first line names the target
: The confirmation text of ccfe is fixed ("Confirm selection") and cannot name the target. Each destructive form
  therefore runs `hps-menu-manage`, which prints one line that names the target and what will happen, then runs the
  verb through `hps-menu-op`. This covers clean power off, force off, host VM stop, workload stop, restart, destroy
  and drain, maintenance close, remove an allocation, revoke a login, storage down, and taking a disk out of a pool or
  putting it back. A Check item runs the dry run alone and prints no such line.

Text above the fields
: ccfe shows three lines above the fields of a form and cuts each line at the width of the window; it does not wrap
  them. Each form therefore has at most three lines of at most 78 characters, and `t/603-operator-menu-manage-gate.t`
  holds each form to that.

| Menu path | Command | Check | Confirm |
|---|---|---|---|
| Hosts, Power, Power state | `hps-bmc status HOST` | not needed | no |
| Hosts, Power, Power on | `hps-bmc on HOST` | no dry run | yes |
| Hosts, Power, Power off cleanly | `hps-node power-off HOST [--force-after SECONDS]` (with `--restart`, through the operator API only, a clean restart) | no dry run | yes, first line names the host |
| Hosts, Power, Force off through the BMC | `hps-bmc force-off HOST` | no dry run | yes, first line names the host |
| Hosts, Power, Host VMs, list | `hps-bootstrap host-vm-list HOST` | not needed | no |
| Hosts, Power, Host VMs, start and resume | `hps-bootstrap host-vm-start\|host-vm-resume HOST NAME [--any-reason] --apply` | yes, the same without `--apply` | yes |
| Hosts, Power, Host VMs, stop | `hps-bootstrap host-vm-stop HOST NAME --apply` | yes, the same without `--apply` | yes, first line names the VM |
| Hosts, Drain | `hps-workload drain HOST [--include-nodes] [--migrate\|--no-migrate]` | yes, `--dry-run` | yes, first line names the host |
| Hosts, Undrain | `hps-workload undrain HOST` | yes, `--dry-run` | yes |
| Maintenance, Show | `hps-maintenance show` | not needed | no |
| Maintenance, Open | `hps-maintenance open --reason R --scope all\|HOSTS --until T` | no dry run | yes |
| Maintenance, Close | `hps-maintenance close [--id ID]` | no dry run | yes, first line names the window |
| Workloads, Define from a file | `hps-workload-define NAME [--replace]`, file on stdin | yes, `--dry-run` | yes |
| Workloads, Create | `hps-workload create NAME` | yes, `--dry-run` | yes |
| Workloads, Start | `hps-workload start NAME [--vm VM]` | yes, `--dry-run` | yes |
| Workloads, Stop | `hps-workload stop NAME [--vm VM] [--force]` | yes, `--dry-run` | yes, first line names the workload |
| Workloads, Restart | `hps-workload restart NAME [--force]` | yes, `--dry-run` | yes, first line names the workload |
| Workloads, Destroy | `hps-workload destroy NAME [--forget]` | yes, `--dry-run` | yes, first line names the workload and says its disks are destroyed |
| Storage, Volumes of a host | `hps-storage HOST zvol-list` | not needed | no |
| Storage, Storage up | `hps-storage HOST up` | yes, `--dry-run` | yes |
| Storage, Storage down | `hps-storage HOST down` | yes, `--dry-run` | yes, first line names the host |
| Storage, Take a disk out of a pool | `hps-storage HOST pool-detach POOL DISK` | yes, `--dry-run` | yes, first line names the disk |
| Storage, Put a disk back | `hps-storage HOST pool-attach POOL DISK [--wipe]` | yes, `--dry-run` | yes, first line names the disk |
| Tenants, List | `hps-tenant-admin list` | not needed | no |
| Tenants, Show | `hps-tenant-admin show TENANT` | not needed | no |
| Tenants, Set the allocation | `hps-tenant-admin set TENANT --mem-mib N --vcpus N --disk-gib N --workloads N --net NET ...` | no dry run | yes, first line names the tenant |
| Tenants, Remove the allocation | `hps-tenant-admin unset TENANT` | no dry run | yes, first line names the tenant |
| Tenants, Logins of one tenant, of all tenants | `hps-tenant-admin login-list [TENANT]` | not needed | no |
| Tenants, Issue a login | `hps-tenant-login-issue TENANT NAME` | no dry run | yes |
| Tenants, Revoke a login | `hps-tenant-admin login-revoke TENANT NAME` | no dry run | yes, first line names the login |

Workloads, list, status, report and console tail were built earlier and are unchanged.

Define a workload from a file
: No product verb renders a flavour: a flavour is only a label on a stored definition, and rendering one is the
  `hps-flavour render` skill, outside the product. The menu therefore offers Define a workload from a file. The form
  takes the name and the path of a JSON file on the machine where the menu runs. `hps-menu-manage define` reads the
  file (at most 256 KiB) and sends it to `hps-workload-define` as its input, so the content is in no argument. Check
  is `--dry-run`. Create then makes the machines from the stored definition.

Issue a login
: The login is confidential. `hps-menu-manage login-issue` prints one line that names the tenant and the login, one
  line that says the login below is confidential and is shown once, then the output of `hps-tenant-login-issue`
  straight to the screen. The form has no `log` option, `log_level` of the instance is 1 so ccfe does not log output,
  and neither `hps-menu-op` nor `hps-menu-manage` writes a file or a log. The login is in no argument, and the gate
  records the tool and the names, not the output.

Tenant allocation
: The form takes comma lists for networks, segments, hosts, disk hosts and labels; `hps-menu-manage tenant-set`
  turns each into a repeated option. Set replaces the whole allocation, and the first line says so. Two disk hosts
  mirror every disk; one needs Single copy.

Power and what is closed
: `hps-bmc off`, `reset`, `pxe-once`, `identify`, `credential` and `device` are closed to the operator role by
  design, and there is no verb that cycles a host. The menu offers a clean power off (`hps-node power-off`) and a
  force off (`hps-bmc force-off`), then Power on. A cycle is a power off followed by a power on. The text of the
  Power menu says this.

Pick-lists
: `hps-menu-pick` gained `tenants`, `logins` (the tenant is the argument or the form field TENANT), `scopes` (all,
  then the hosts) and `defined` (the stored workload definitions).

Not offered
: Storage `--no-consumer-check` is not offered. A flavour render is not offered (see above). BMC credentials and
  device actions are closed by the gate. Host VM start, stop and resume run a dry run unless `--apply` is given, so
  the Check item is the same command without `--apply`.

# Pointing the menu at a cluster

`hps-menu-op` runs the operator client that the account has configured. The settings are `key = value` lines.
A key is taken from the environment first, then from the file named by `HPS_MENU_CONF`, then from
`~/.config/hps-menu/cluster.conf`, then from `/etc/hps-menu/cluster.conf`.

`HPS_MENU_OP`
: The full path of an executable that takes `--timeout S [--input] TOOL [ARG ...]`, as `hps-op` and the lab's
  `scripts/lab-op` do. It is the way to use a client that already holds its credential.

`HPS_MENU_CRED`
: The credential file that `hps-operator issue NAME` printed on the boot server, saved with mode 0600. With this
  key and no `HPS_MENU_OP`, the wrapper runs `hps-op --cred FILE`.

`HPS_MENU_API`
: The address of the operator API, `https://ADDRESS:7445`. Optional when the credential holds a `url` line.

`HPS_MENU_HPS_OP`
: The full path of `hps-op`, when it is not on the `PATH`. The client needs `ctrl-exec-cli` as
  `docs/OPERATOR.md` describes.

`HPS_MENU_OP = local`
: The word `local` in place of a path: the client of the container image (see "The HPS Console TUI in the
  container image"). `HPS_MENU_LOCAL` names another `hps-menu-local` and `HPS_MENU_LOCAL_SUDO = no` runs it
  without `sudo -n`.

`HPS_MENU_TIMEOUT`
: Seconds to wait for an answer, 1 to 86400. The default is 120. The status checks that read many nodes ask for
  300.

An example of `~/.config/hps-menu/cluster.conf`:

```
HPS_MENU_CRED = /home/alice/.config/hps-menu/lab-operator
HPS_MENU_API  = https://10.0.0.1:7445
```

The wrapper passes the tool and its arguments to the client as a list and never through a shell. Arguments with
spaces and shell characters reach the client as they were written. A value that has to stay confidential is
read from a named environment variable (`--input-env VAR`), written to the client's standard input as the run's
input and removed from the client's environment. The credential file is named to the client and is read,
printed and logged by nothing in this tree. When no cluster is configured the wrapper prints one line that
names the keys and exits with status 78.

# Installing it for one account

The packages are `ccfe` (version 3.2 or later) and `perl`.

Install the helper programs in a directory that ccfe puts on the `PATH` of its commands. For one account that is
`$HOME/bin` (the default `path` of `ccfe.conf`):

```
install -d "$HOME/bin"
install -m 0755 operator-menu/bin/hps-menu-op operator-menu/bin/hps-menu-pick \
  operator-menu/bin/hps-menu-settings "$HOME/bin/"
```

Install the instance:

```
ccfe-build install-instance hps --from operator-menu/hps --conf operator-menu/hps/hps.conf
```

This checks every menu and form with `ccfe -k -W`, copies the tree to `~/.local/share/ccfe/hps/`, writes
`~/.config/ccfe/hps.conf` and links `~/.local/bin/hps` to ccfe. Running it again replaces the tree.
`ccfe-build uninstall-instance hps` takes it away.

Write `~/.config/hps-menu/cluster.conf` as above, then start the menu on a console:

```
hps
```

`hps hps-manage` starts at Manage and status. `ccfe-build test-instance hps --from operator-menu/hps --in DIR`
builds a private copy that is run without installing anything (`DIR` is in a directory that only the account can
write).

# Installing it for every account

Root installs the helpers in `/usr/local/bin`, which is on every command path, and the instance into the system
directories:

```
install -m 0755 operator-menu/bin/hps-menu-op operator-menu/bin/hps-menu-pick \
  operator-menu/bin/hps-menu-settings /usr/local/bin/
ccfe-build install-instance hps --from operator-menu/hps --conf operator-menu/hps/hps.conf --system
```

The tree is owned by root, the link is `/usr/local/bin/hps`, and the configuration is `/etc/ccfe/hps.conf`. The
settings for all accounts go in `/etc/hps-menu/cluster.conf` (mode 0644). The file names the credential and
holds no secret. Each account keeps the credential file itself, mode 0600, and may override the file with its
own `~/.config/hps-menu/cluster.conf`.

Restricted mode (`--restricted`) is not set up here.

# The menu in a browser

`ccfe-web` serves the instance as web pages. A menu is a list to click, a form is a page of fields, a pick-list
is a list to choose from, and the output of an item scrolls on the page with its exit status. The same files
and helpers are used as on a console.

Run by an ordinary account, `ccfe-web hps` serves that account alone on `127.0.0.1:8017`. The login is the account's system
password when `libauthen-pam-perl` is installed and a one-time key otherwise (`--auth pam|key` chooses). That
needs no root.

To serve every account on a LAN address, root does the following.

Install the packages for the login, https and the terminal pane:

```
apt install ccfe libauthen-pam-perl libio-socket-ssl-perl openssl libjs-xterm
```

Install the helpers and the instance system-wide as in the section above, and write
`/etc/hps-menu/cluster.conf`.

Write the arguments of the service into `/etc/ccfe/web.conf`, with the address of the host in place of the
example:

```
CCFE_WEB_ARGS=--listen 192.0.2.10:8017 hps
```

Start it:

```
systemctl enable --now ccfe-web
```

Any account of the host but root may log in with its system password. `--users alice,bob` limits it to named
accounts:

```
CCFE_WEB_ARGS=--listen 192.0.2.10:8017 --users alice,bob hps
```

Each account gets a session of its own, run as that account, so the menu reads that account's
`~/.config/hps-menu/cluster.conf` over `/etc/hps-menu/cluster.conf`. Any address other than loopback is served
over https. A self-signed certificate is made at the first use and kept in `~/.local/state/ccfe/web`;
`--cert FILE --key FILE` name another. To serve one account alone, `systemctl enable --now ccfe-web@ACCOUNT`
reads `/etc/ccfe/web/ACCOUNT.conf`, which holds the same `CCFE_WEB_ARGS` line.

What needs root
: Installing the packages, `ccfe-build install-instance --system`, writing to `/usr/local/bin`,
  `/etc/hps-menu/cluster.conf`, `/etc/ccfe/web.conf` and `/etc/ccfe/web/ACCOUNT.conf`, and `systemctl enable`.
  The installation for one account, the files under `~/.config/hps-menu`, the console and `ccfe-web` on the
  loopback address need no root.

# Boot server address and storage networks (New cluster)

Boot server address
: A field of the Check, Create and Save forms, after Interface. It is the address the cluster's boot server answers on
  (`--service-address`, `docs/CLUSTER-CONFIG.md`, "The service address"). The default is the interface's own address plus
  one, offered only when that is inside the network and below the broadcast address; the person checks that no machine
  has it. Empty: the interface's own address, which cannot move. When the container starts, it adds the
  address only if no other machine answers for it, and says so when one does.

Storage networks
: A field after the storage network: how many, 1 to 10 (default 1). More than one needs a /24.

Every New cluster now writes the layout of the provisioning network (`--prov-network`): its own network, bridge `br-prov`,
uplink `boot`. The Check output shows it under `network layout`. An assignment of a compute host copies that bridge
to the host's `boot_bridge`, so the layout must exist first.

# Machines waiting for you

The first item of the top menu. Its title is fixed: a ccfe menu title is static text, so the counts are the first line of
the screen it opens, `Machines waiting for you: N (A offered, B held without a role)`. Below it, the offered machines
(waiting to be adopted or ignored) and the held machines (waiting for a role), each with one line that says the next step.
It calls `hps-menu-hosts waiting`, which reads `hps-onboard offered --json` and `hps-onboard list --json` and changes
nothing. `hps-menu-hosts waiting --json` gives `{offered, held, waiting, machines[{mac, group, next}]}`.

# Launch from a definition file

New cluster, Launch from a definition file. A definition file names the cluster, its settings and its machines
(`docs/CLUSTER-LAUNCH.md`, with a commented example at `operator-menu/examples/cluster.conf`). Each form asks for one file,
default `~/hps-cluster.conf`.

Check a definition file
: Reads the file and checks every key and the New cluster answers. Writes nothing.

Dry run
: Runs every step with reads only and says what each step would run.

Launch the cluster
: Asks first, then creates the cluster, adopts and audits the listed machines, assigns their roles and brings up their
  networks. It waits for the machines and can take a quarter of an hour or more. The output is logged.

Continue a launch
: Asks first, then resumes the recorded launch at the step that stopped.

The forms call `hps-menu-newcluster launch-check`, `launch-dry`, `launch` and `launch-continue`, which run the local
client's `launch` verb (`hps-menu-local launch check|dry-run|run|continue FILE`) and so `bin/hps-cluster-launch`. FILE is an
absolute path of plain characters. The launch is a local route only: a path does not pass the plain-token rule of the
operator API, and there is no API form of it. New cluster already runs through the local client, so these items work in the
console inside the boot server container, as New cluster does.

Save the cluster as it is to a definition file
: New cluster, one form with a file (default `~/hps-cluster.conf`). It writes the running cluster as a definition file
  (`hps-cluster-launch --save`), with the role of each held machine left empty to be chosen.

# Define and launch a cluster

The second item of the top menu, for a person who defines a cluster and launches it from the menu, in the terminal (`hps-console`)
or in a browser (`ccfe-web`, "The menu in a browser"). The definition file is the one `hps-cluster-launch` reads
(`docs/CLUSTER-LAUNCH.md`); the form writes it and a person may write or edit it with any editor instead.

The path a person follows:

1. Define the cluster. No machine is seen yet, so the file holds the cluster only.
2. Check the plan, then Launch. The launch creates the cluster and starts its services, in the background.
3. Power on the machines. They boot from the boot server and are offered.
4. Define the cluster again. The form opens with the file's values and lists the machines seen, each in the list of its proposed
   class; confirm or move them. Replace is `yes` when the form opens on a file. A setting added to the file by hand since
   the first Define (`launch.wait_vm`, `description`, `audit_max_concurrent`, the lines of a machine) is kept, and the output
   lists each one.
5. Launch. It goes on with the machines now in the file, from step 1, with no Restart and no typed word.
6. Progress, as often as needed. A launch that stops resumes at its step with Launch.

Launch goes on in step 5 because the recorded launch defined the cluster only and nothing failed in it; the launch says so in one
line. Any other change of the file after a launch began is refused, and Restart begins again. A `launch.*` line added by hand
between the two Defines does not change the cluster keys, so Launch still goes on. A cluster key changed by hand between them
(for example `audit_max_concurrent`) is a real change: Launch refuses and names the key.

Machines the boot server has seen
: `hps-menu-newcluster define-seen`. The offered and the held machines, each with the class Define proposes. A machine whose
  audit found disks for a pool is proposed as storage-class; every other machine is proposed as compute-class. The list
  comes from `hps-onboard offered` and `hps-onboard list`, and `hps-onboard roles` for the audit facts of a held machine.
  It reads only.

Define the cluster
: One form; Enter writes the definition file and nothing else. No cluster is created and nothing is started. The questions and
  their defaults:

  `name`
  : The cluster name. No default; when one file exists in the launch directory the form opens with its values.

  `dns_domain`
  : The DNS domain. Default `cluster.local`.

  `interface`
  : The interface that faces the hardware. Default the one interface that has an address; F2 lists them.

  `service_address`
  : The address that moves with the boot server to the storage-class machines. Default the address after the interface's own
    (the same rule as New cluster); empty keeps the interface's own address, which cannot move.

  `dhcp_range_size`
  : The number of DHCP addresses, the last of the network. Default 100.

  `storage_network`
  : The storage network, or `none`. Default `10.31.0.0/24`.

  `pool`
  : The pool name of the storage-class machines. Empty: the cluster name.

  `storage_machines`, `compute_machines`
  : The MACs of the storage-class and of the compute-class machines, separated by commas; F2 lists the machines seen
    (multi-value pick-lists). The form opens with each machine seen in the list of its proposed class, so a person confirms
    or moves a MAC. A machine in neither list is left alone by the launch. A machine that is only offered has no audit, so it is
    proposed as compute-class until a person moves it.

  `replace`
  : `yes` or `no`, default `no`. The file of a cluster that exists is written anew only with `yes`; the old file is kept as
    `NAME.conf.previous`. When one file exists the form opens with `replace` set to `yes`.

: Defining again keeps what a person set in the file by hand. Every uncommented setting of the old file that the form does not
  ask is carried into the new file as it was: the cluster keys the form does not ask (`description`, `audit_max_concurrent`,
  `network` and the rest), every `launch.*` key and `adopt`, and, for a machine that is still listed under the same MAC, its
  `host.N.*` lines (name, address, disks, pool and the like), renumbered to the machine's new number. A line set by hand wins over
  the value the form would derive. A key the form asks (`name`, `dns_domain`, `interface`, `service_address`, `dhcp_range_size`,
  `storage_network`, `pool`) takes the form's value. The commented default line of a carried key is not written as well. The
  output lists each carried line (`kept from the file: launch.wait_vm = 5400`) and each line dropped with the reason: a machine
  no longer listed, a storage-class line of a machine that is now compute-class, a key the form asked and left empty. The new
  file is read by the launch's own parser before it is written; a carried line the parser refuses fails the Define with the
  parser's message and nothing is written. The old file stays as `NAME.conf.previous`.

: Everything else takes the product's default. The file lists it as comments (a line that starts with `#`), each with a
  sentence on what it does, so a person removes the `#` to change one. A storage-class machine gets the host name
  `bsl-001`, `bsl-002` in order and an address from the top of the part of the network that the DHCP range leaves free, going
  down, never the address of the interface or the service address; each is a line of the file. `adopt = listed` is written,
  so the launch takes the machines of the file only.

Where the definition files are
: `hps-menu-newcluster run-where`. The directory (`/srv/launch`, `BASE/launch` in general), the files there, and the words to
  edit one with an editor. Each file is `NAME.conf`, mode 0600, owned by the account that defined it.

Show a definition file
: Prints the file. After an edit, Check the plan reads it again.

Check the plan
: `hps-cluster-launch FILE --dry-run`. Every step says what it would run. Reads only; nothing is recorded. On machines that
  are only offered, a condition that an earlier step of the same check would bring about (the adoption and the audit) is
  reported as `would be checked once step N has run`, and the check goes on through all 21 steps and ends with exit 0 when
  nothing is really wrong.

Launch the cluster
: Asks first, then `hps-cluster-launch FILE --detach` through the local client. The launch runs as a process of its own in a
  session of its own, with its output in the log beside the record, so it continues when the menu, the terminal or the browser
  session ends. The command returns at once and prints the process number and the log path. A launch that stopped resumes at the
  step that stopped it: the launch does that by itself, so the same item is the resume. A second launch of one cluster is
  refused while one runs (exit 3); a file that changed since the record is refused (except the case of step 5 above), and Restart begins again.

Progress of the launch
: `hps-cluster-launch FILE --status`. It says whether the launch is running (with its process) or ended (finished, stopped at
  a step, or ended without finishing), lists the 21 steps with their state (`ok`, `skipped`, `failed`, `running`, `waiting`) and
  detail, shows the steps that have ended while the launch still runs and marks the step that runs now as `running (for 40 s)`,
  names the changed cluster keys when the file has changed since the record (`(the cluster key changed: KEY)`), shows the last lines of the log, and, for a launch that stopped, prints what the launch printed at that step (the
  verb and the end of its output, with the remedy) and that Launch resumes at that step. It reads only and may be used as
  often as a person likes. A value that follows a word for a secret (`password`, `token`, `secret`, `credential`) shows as `***`.

Start the launch again from step 1
: Asks for the word `restart`, then asks to confirm, then `hps-cluster-launch FILE --detach --restart`. The record is discarded
  and the log begins again. Use it after the file changed, or to begin afresh.

Where things are
: The definition file is `BASE/launch/NAME.conf`. The record is `HPS_CONFIG_BASE/launch/NAME.json` (default
  `/srv/hps-config/launch/NAME.json`). The log is `NAME.log` and the lock is `NAME.lock`, in the same directory as the record.
  The lock is held by the running launch for as long as it runs and is dropped by the system when the process ends, however it
  ends; it is the test for "already running" and for the state "running" in Progress.

The items call `hps-menu-newcluster` (`define-seen`, `define-init`, `define-machines`, `define`, `run-where`, `run-show`,
`run-check`, `run-start`, `run-progress`, `run-restart`). `define` checks the answers as New cluster does, then calls the local
client's `launch define NAME` (`hps-menu-local launch define NAME [--replace] [--set KEY=VALUE ...] [--machine MAC=CLASS[,name=N][,address=A]]`),
which runs `hps-cluster-launch --define` as root and gives the file to the account that asked. That is the one writer of a
definition file, in `HPS::ClusterLaunch` beside `--save`; it writes a text only when the launch's own parser accepts it. The
verbs `start`, `restart` and `status` of the same client take the cluster name and use `BASE/launch/NAME.conf`. All of these are local
routes of the console inside the boot server container, as New cluster is: a path does not pass the plain-token rule of the
operator API, and there is no API form. The earlier items (Launch from a definition file, under New cluster) run a launch in the
foreground on a file anywhere; they remain.

# Tests

`scripts/tests/test_launch_03_console.bats` covers Define and launch a cluster: the menu and form pins, the init and the
pick-lists against the fake client, the file the form writes read back by the launch's own parser, the refusal to overwrite, the
addresses of the storage-class machines, and the local client's verbs by name. `t/605-cluster-launch-console.t` covers the
writer, the detached start (a real process that outlives its parent, with a fake runner that holds step 1 until the test lets it
go), the refusal of a second start, and the progress reader against a recorded state and log.
`scripts/tests/test_om_01_menu_ccfe.bats` checks every menu and form with `ccfe -k -W` and builds the tree with
`ccfe-build test-instance`; it skips with a message when `ccfe` is missing. `scripts/tests/test_om_02_menu_op.bats`
runs the wrapper and the pick-list helper against a fake client that records its arguments, its input and its
environment. `t/600-operator-menu-settings.t` checks the generator against the catalogue (the fixture and the
live one), the order, defaults and required flags of the fields, and runs the settings helper against a
temporary registry. `t/601-operator-menu-gate.t` runs every verb the menu calls through the `ips-admin` gate.
`scripts/tests/test_om_06_adopt_ignore_role.bats` covers the adopt, ignore, audit facts and role items: the
command line of each form, the pick-lists from fixture JSON (offered, ignored, roles with an ineligible and an
unavailable role), the offered and roles screens (80 columns, the `audit` mode sentence), the override, the New
cluster answers and the file round trip, and the local client admitting the verbs while the state is frozen.
`t/602-operator-menu-adopt-gate.t` runs each call the helpers make through the real gate, unfrozen and frozen.
`scripts/tests/test_p3_602_adopt_cluster_bootstrap.bats` covers the two `cluster-bootstrap.sh` options.
`t/603-operator-menu-manage-gate.t` holds the list of management forms against the files on disk, builds the command
line of each from sample field values, checks the confirm and log options, the text above the fields, runs each
recorded call through the real gate (unfrozen, and frozen where writes must be refused), and checks `hps-menu-manage`.
`scripts/tests/test_om_07_manage.bats` covers the menus, the new pick-lists from fixture JSON, the first lines, define
from a file, the tenant allocation, the path of an issued login (no argument, no file, no log) and the local client.
