# Developer guide

How to work on this tree: where things are, how the tests run, what the checks
are, how a node script reaches a node, and which files are generated. Everything
here is stated by the repository or by the documents named beside it. For what
HPS does and the status of each feature see `docs/FEATURES.md`; for what to
provide when installing it see `docs/IMPLEMENTOR.md`.

## Layout

The directory map is in `README.md` ("Directory Structure"). What matters when
changing code:

| Path | What |
| --- | --- |
| `bin/` | The `hps-*` tools. Perl tools open with a `perl` shebang, the others are Bash (`hps-ips-check`). The operator tools reach the IPS through `ips-admin/` (`docs/OPERATOR.md`). |
| `lib/perl/HPS/` | The controller's modules (`HPS::Registry`, `HPS::Workload`, `HPS::Issues`, ...). The tools in `bin/` are thin front doors to them. |
| `lib/functions.d/`, `lib/*.sh` | The Bash library of the IPS: boot state machine, registry calls, services. |
| `http/cgi-bin/`, `http/api/` | The CGI boot manager and the JSON API (lighttpd, `docs/adr/0004-lighttpd.md`). |
| `node-manager/nixos-26/scripts/` | The node scripts of the NixOS images, one script per action. `node-manager/bundle/` is the node bundle of the stock starters (`docs/BUNDLE.md`). |
| `nix/` | The flake modules and the image builder `nix/build.sh` (`docs/BUILDER.md`). `flake.lock` pins the inputs. |
| `scripts/` | `run-hps.sh` (IPS start), `cluster-bootstrap.sh`, `hps-run.sh`, and the wrappers `perl-lint` and `sbom-generate`. `scripts/tests/` holds the bats suite. |
| `t/` | The Perl tests (`Test::More`, run with `prove`). `t/lib/` holds their helpers. |
| `docs/` | Reference documents, one subject each, and `docs/adr/` (decision records). |
| `lab/` | Rig scripts for the NixOS lab trial. |

`alpine/`, `cli/`, `DOCUMENTATION/`, `node-manager/alpine-3`, `node-manager/base`
and `node-manager/rocky-10` are the earlier design: `.nonfunctional-report.md` (section 2) records that no
NixOS path uses them, and what happens to them is an open decision. `docs/FEATURES.md`
says which features are built.

## Languages and conventions

HPS is Bash and Perl, with Nix for the images (`README.md`, Principles:
"Plain files, Bash and Perl, no database"). The shared rules documents of the
project are `rules/bash.md`, `rules/perl.md`, `rules/tests.md` and `rules/git.md`
(they live beside the repositories, in the `rules/` directory of the projects
tree). The points that matter in this tree:

- Every Perl file opens with `use strict; use warnings; use feature
  qw(signatures); no warnings 'experimental::signatures';` and the controller uses core modules
  (`JSON::PP`, `Fcntl`, `Test::More`). Debian packages, not CPAN, for anything
  else (`rules/perl.md`).
- Every Bash script opens with `set -euo pipefail`, quotes its expansions and
  passes `shellcheck` (`rules/bash.md`). The shellcheck gate ratchets: a changed
  file may not have more warning-level findings than its previous version, and a
  new file must be clean.
- Node scripts are Bash, one script per action; each logs every command as `+ <command>` on stderr and prints one result
  line last on stdout (`docs/VM-LIFECYCLE.md`).
- A bare `return` in Perl list context returns an empty list, not undef. Code that
  builds a hash or passes an argument list from a sub that can return nothing
  says `scalar f(...)` (`scripts/perl-lint` fails on `return undef` for the same
  reason).
- A commit that an AI assisted ends with `Assisted-by: Claude:<model-id>` and never
  `Co-Authored-By` (`rules/git.md`). One commit is one logical change.
- A change to behaviour ships with its test in the same commit. Docs are British
  English, statements only, no dates in manuals.

## Tests

Two suites, both run from the repository root.

Bats (`scripts/tests/*.bats`, `bats-core`):

    scripts/tests/run-bats.sh                    the whole suite (parallel with GNU parallel,
                                                 HPS_BATS_JOBS=1 forces serial; --integration adds the
                                                 tests that start real services)
    bats scripts/tests/test_p3_341_sbom_drift.bats   one file

Perl (`t/*.t`, `prove`):

    prove -l t/                  the whole suite
    prove -l t/223-issue-watch.t one file (add -v for each test)
    prove -lj4 t/                four jobs

Conventions:

- Test names: `scripts/tests/test_p<phase>_<number>_<topic>.bats` and
  `t/<number>-<topic>.t`; a new test takes a number no other file has.
- Test files carry the execute bit (`test_p3_338_test_files_executable.bats` fails
  otherwise).
- The tests do not need Nix, ZFS, libvirt, QEMU or a dispatcher. They put shims for
  `nix`, `zfs`, `virsh`, `qemu-img`, `curl`, `sha256sum` and the dispatcher
  on `PATH` (`docs/VM-LIFECYCLE.md`: "The unit tests do not use real
  libvirt or QEMU"). The real runs are the lab's, so a shim-tested change is not
  lab-tested; say which of the two a change is.
- Several tests pin lists on purpose, so that a change to the list is also a
  change to its tests and docs: the registry key catalogue and its generated page,
  the job kinds (`%KINDS` in `lib/perl/HPS/Jobs.pm`, listed in `docs/SECURITY.md`),
  the node allowlist against the bundle's (`docs/BUNDLE.md` "The preset
  allowlist"), the shipped issue rules (`t/223-issue-watch.t`), and the test
  files' execute bit. Run the test of the list you touched.

## The gate

The project's gate is `scripts/gate` of this repository. It runs from the tree it is in, a checkout or an unpacked
archive with no `.git` (`scripts/gate-pack <repo> <ref> <out.tar.gz>` makes the archive and puts the shellcheck baseline in
`.gate-base/`), so it can run on a machine other than the one the work is done on. Its bats jobs are `HPS_BATS_JOBS`, else
the processors of the machine, or 2 when `HPS_GATE_HOST_IS_SHARED` is set (ai-dev); `HPS_PROVE_JOBS` sets the prove jobs,
default the same. It runs the bats suite, `prove`
over `t/`, `perl -c` over every Perl file, and the shellcheck ratchet, and exits
non-zero on any failure. Run the tests of the area you changed while you work and
the gate before you hand over. The Perl lint (`scripts/perl-lint`) is part of the
bats suite (`test_p3_342_perl_lint.bats`), so the gate runs it.

The shellcheck ratchet compares each changed `.sh` file with its version at the merge base with `main`
when you are on another branch (so every commit of the branch is linted, not only the last), with
`HEAD~1` on `main`, and with `HEAD` while the tree has uncommitted changes.

Checks you can run on their own:

    scripts/perl-lint            perlcritic at severity 5 over lib/perl and the Perl tools in bin
    scripts/perl-lint 3          the same at the floor severity, listing what is not yet zero
    scripts/sbom-generate        print the SBOM the tree declares (compare with sbom.json)

## How a node script reaches a node

An operator or a tool on the IPS asks for a script by node and name:

    scripts/hps-run.sh <mac-or-hostname> <script> [args...]

`hps-run.sh` resolves the host to its agent name, `<registry HOSTNAME>.<network_dns_domain>`
(`docs/NAMING.md`), and calls the IPS's own ctrl-exec dispatcher, which runs the
script on the node's agent. Output and exit status are the dispatcher's. With
`--input` the script's stdin is sent as confidential run input; with `--json` the
reply carries the script's own exit status (`results[0].exit`), and `hps-run.sh`
itself exits 0 unless the API call failed. The Perl tools do the same through
`HPS::Storage`'s runner.

On the node the agent runs only what its allowlist names, with the arguments the
action itself checks. On the NixOS images the allowlist is in
`nix/modules/hps-ctrl-exec.nix`, under the `node` profile (`docs/SECURITY.md`
"Node scripts under the executor", ADR 0008). On a node booted from a stock
starter it is `node-manager/bundle/allowlist`, which is the images' list plus
`bundle-refresh`; a test keeps the two the same (`docs/BUNDLE.md`).

To change a node script: edit the file under `node-manager/nixos-26/scripts/`, then
`hps-run <host> bundle-refresh` on a running starter node, or build the images again (`nix/build.sh`). To
add one: add the script, add it to the allowlist in `hps-ctrl-exec.nix` and to
`node-manager/bundle/allowlist`, and give it a bats test with the shims above.
The pairing, the trust decision and the privilege split behind this are
`docs/adr/0001-orchestration-split.md`, `0002`, `0006` and `0008`.

## Hashing a file

Code that hashes a file for a comparison (`hps-pins verify`, `hps-starter verify`,
`hps-cnh-publish`) uses `HPS::FileHash`, not `Digest::SHA::addfile`, which ignores a read
error and so can hash a short read. `HPS::FileHash::sha256($file)` counts the bytes it
hashed and compares them with the file's size taken before and after; on a mismatch it
hashes once more, warns (file, both hashes, both byte counts) when the second pass is
whole, and otherwise dies with the file, the hash found, the bytes hashed and the size.
`HPS::FileHash::check($file, $expected)` does the same against an expected digest: a size
or hash mismatch is hashed once more, a pass on the second try is warned about, and a
failure carries `sha256 <found>, expected <expected>; hashed <n> of <size> bytes`. There
is no silent retry. Tests: `t/322-file-hash.t` (the reader is replaced to give a short read).

## Generated files

| File | Generated by | Checked by |
| --- | --- | --- |
| `docs/REGISTRY-KEYS.md` | `bin/hps-registry-keys --markdown > docs/REGISTRY-KEYS.md`, from `lib/perl/HPS/Registry/Keys.pm` | `test_p3_96_registry_keys.bats` |
| `sbom.json` | `scripts/sbom-generate > sbom.json`, from `flake.lock` and `lib/starter/*.packages` (scope in `docs/POLICY.md`) | `test_p3_341_sbom_drift.bats` |

Edit the source, not the generated file, then regenerate it in the same commit.

## The changelog

`CHANGELOG.md` is written by one tool only. A change does not edit it; it adds one small file:

    changelog.d/<YYYY-MM-DD>-<slug>.md

holding its entry lines exactly as they would stand in `CHANGELOG.md` (`- **Added** ...`,
`- **Fixed** ...`; no heading: the date is the file name). Branches therefore stop conflicting on
the changelog. At a release cut the person cutting it runs

    scripts/changelog-assemble --check     what it would fold; changes nothing
    scripts/changelog-assemble             fold every fragment into CHANGELOG.md, git rm them, stage CHANGELOG.md

which puts each fragment under its `## <date>` heading (an existing heading is reused and the
entries are appended after the ones there; a new date gets a heading, newest first; fragments of one
date go in name order). Run again it finds nothing to do. A fragment with a malformed name, an
impossible date, no entry line or a heading line inside is refused by name and nothing is changed.

`scripts/changelog-check` (run by `test_p3_540_changelog_fragments.bats`, so by the gate) fails a
branch whose `CHANGELOG.md` differs from its merge base with `main` other than by an assembler run:
a removed line, or an added line that is neither a `## <date>` heading nor a line of a fragment that
has since been removed. What it cannot catch: a hand edit on `main` itself (there is no base to
compare with), a hand edit made in the same commit series as a cut whose added text copies a line of
a fragment, a hand edit of a line that the branch also removes in a fragment, and a fragment that is
never folded. The check reads the branch as a whole, not commit by commit.

## Decisions

`docs/adr/` records the decisions that shape the code and the reason behind each.
Read the ones for the area before changing it, and add one when a change makes or
reverses a decision of that weight. `docs/POLICY.md` is the regime the project is
declared under; `docs/SECURITY.md` is the threat model and the trust boundaries.
