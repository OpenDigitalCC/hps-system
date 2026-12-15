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
Manage and status branch and the Cluster settings forms. New cluster is a placeholder that says the launch
comes with a later phase. Nothing in Manage and status changes the cluster.

Tree of the repository
: `operator-menu/hps/` is the ccfe tree that is installed (`hps.menu/`, the menus `hps-*.menu/`, the forms in
  `hps.d/`, and `hps.conf`). `operator-menu/bin/` holds the helper programs. `operator-menu/fixtures/` holds
  the catalogue the generator is tested with.

Helper programs
: `hps-menu-op` is the wrapper every item calls. `hps-menu-pick` fills the pick-lists. `hps-menu-settings` is
  what the settings forms run. `hps-menu-gen-settings` writes the settings forms from the question catalogue;
  it runs where the source is and is not installed.

# The menu

Three levels, as a person sees them.

```
HPS operator menu
  New cluster                     a text that says it comes with a later phase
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
    Hosts                         list, names and addresses, held hosts; show, resources,
                                  disks and network status of one host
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
