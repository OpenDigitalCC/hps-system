#!/usr/bin/env bats
#
# A disk that outlives its machine (docs/WORKLOADS.md "A disk that outlives its machine"): the kept disk's definition rules
# (t/470), the lifecycle on a simulated node runner (t/471: destroy keeps and says so, create attaches without writing, every create
# refusal, drop-disk, --forget refused, counting, define --replace, status, list --kept) and the command lines (t/472). Each Perl
# test is run on its own and its exit status is the verdict; the usage texts are checked here directly.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export PERL5LIB="$ROOT/lib/perl"
}

@test "keep disk: the definition accepts keep on a later disk and refuses it where there is nothing to keep" {
  run perl "$ROOT/t/470-keep-disk-define.t"
  [ "$status" -eq 0 ]
}

@test "keep disk: destroy keeps, create attaches and refuses a mismatch, drop-disk, forget, counting, define --replace" {
  run perl "$ROOT/t/471-keep-disk-lifecycle.t"
  [ "$status" -eq 0 ]
}

@test "keep disk: the command lines (hps-tenant and hps-workload)" {
  run perl "$ROOT/t/472-keep-disk-cli.t"
  [ "$status" -eq 0 ]
}

@test "keep disk: a release moves a kept disk's exports to the new compute host and refuses what else differs" {
  run perl "$ROOT/t/473-keep-disk-release.t"
  [ "$status" -eq 0 ]
}

@test "keep disk: hps-workload usage names drop-disk and list --kept" {
  run perl "$ROOT/bin/hps-workload" --help
  [[ "$output" == *"hps-workload drop-disk <name> <vm> <disk>"* ]]
  [[ "$output" == *"hps-workload list --kept"* ]]
}

@test "keep disk: hps-tenant usage names drop-disk and list --kept" {
  run perl "$ROOT/bin/hps-tenant" --help
  [[ "$output" == *"hps-tenant <tenant> drop-disk <workload> <machine> <disk>"* ]]
  [[ "$output" == *"hps-tenant <tenant> list --kept"* ]]
}
