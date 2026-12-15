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
Manage and status branch, the Cluster settings forms, New cluster, and the first Hosts actions (the role of a
held machine, forget). Nothing in Manage and status changes the cluster.

The menu is also in the boot server container image, where it is named the HPS Console TUI: a person who starts
the container on their own machine configures a new cluster from it. The sections "The HPS Console TUI in the
container image", "New cluster" and "Held machines and their roles" describe that use.

Tree of the repository
: `operator-menu/hps/` is the ccfe tree that is installed (`hps.menu/`, the menus `hps-*.menu/`, the forms in
  `hps.d/`, and `hps.conf`). `operator-menu/bin/` holds the helper programs. `operator-menu/fixtures/` holds
  the catalogue the generator is tested with.

Helper programs
: `hps-menu-op` is the wrapper every item calls. `hps-menu-pick` fills the pick-lists. `hps-menu-settings` is
  what the settings forms run. `hps-menu-newcluster` and `hps-menu-hosts` are what New cluster and Held machines
  run. `hps-menu-local` is the client of the container image (it runs as root and is not on the account's
  `PATH`). `hps-console` starts the menu on a terminal. `hps-console-install` and `hps-console-web-start` are
  the container's start-time steps. `hps-menu-gen-settings` writes the settings forms from the question
  catalogue; it runs where the source is and is not installed.

# The menu

Three levels, as a person sees them.

```
HPS operator menu
  New cluster                     state; check, create, save to a file, check a file, create from a file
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
    Hosts                         list, names and addresses, held machines; show, resources,
                                  disks and network status of one host; choose the role of a
                                  held machine; forget a machine (check, then forget)
    Storage                       storage status of one storage host; volumes
    Workloads                     list; status, report and console tail of one workload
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
: Generated at the first start, set on the account `hpsconsole` and written once to `/srv/console-web-password`
  (the `srv` directory on the volume, beside `hps.conf`), mode 0600, root. The log names the file and never the
  password. The file is kept at later starts and the account is given the same password again, so a new container
  on the same volume keeps it. To change it, replace the `password =` line and restart the container.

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
`--network-add` are not among them) and is refused once a cluster is active.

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

Check
: A dry run: `cluster-bootstrap.sh --check` accepts or refuses the arguments, prints the plan and writes nothing.

Create
: Shows the command, asks for a confirmation, runs `scripts/cluster-bootstrap.sh` and, when Start services is
  yes, `scripts/cluster-start-services.sh`. For the sample answers name `lab`, interface `eth1` at
  `192.0.2.1/24`, DNS domain `lab.test`, range size 100 and the default storage network, the command is
  `scripts/cluster-bootstrap.sh --name lab --dhcp-iface eth1 --network 192.0.2.0/24 --ips-ip 192.0.2.1
  --dhcp-range 192.0.2.155-192.0.2.254 --dns-domain lab.test --storage-network 10.31.0.0/24`.

Save to a file, Check a file, Create from a file
: The answers as `key = value` lines (`name`, `description`, `dns_domain`, `interface`, `network`, `ips_ip`,
  `dhcp_range_size`, `dhcp_range`, `storage_network`, `start_services`), written with mode 0600 (default
  `~/hps-new-cluster.conf`). Check a file and Create from a file read the same file and follow the route of the
  forms. An unknown key and a key given twice are refused.

# Held machines and their roles

A machine that boots from this server is audited and held without being asked. Adopt or ignore before the audit
is not built; the Held machines item says so in one line above the list.

Held machines
: `hps-onboard list`: each held machine and whether it has been audited.

Choose the role of a held machine
: A form with the held machine (F2), the role (`SCH`, `TCH`, `DRH`, `CNH`, `BLD`), the profile (default
  `STARTER`), the OS release (F2 lists the synced ones, the newest is the default) and an optional pin. Enter asks
  for a confirmation, then runs `hps-onboard assign MAC --type T --profile P --os OS [--pin PIN]` through the
  gate. `hps-onboard assign` has no dry run, so this form has no Check. `BSL` and `BASE` are left out: a `BSL`
  is registered by hand and `BASE` needs the `STARTER` profile.

Forget a machine
: A check form (`hps-onboard forget HOST --dry-run`) and a form that asks first and forgets.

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

# Tests

`scripts/tests/test_om_01_menu_ccfe.bats` checks every menu and form with `ccfe -k -W` and builds the tree with
`ccfe-build test-instance`; it skips with a message when `ccfe` is missing. `scripts/tests/test_om_02_menu_op.bats`
runs the wrapper and the pick-list helper against a fake client that records its arguments, its input and its
environment. `t/600-operator-menu-settings.t` checks the generator against the catalogue (the fixture and the
live one), the order, defaults and required flags of the fields, and runs the settings helper against a
temporary registry. `t/601-operator-menu-gate.t` runs every verb the menu calls through the `ips-admin` gate.
