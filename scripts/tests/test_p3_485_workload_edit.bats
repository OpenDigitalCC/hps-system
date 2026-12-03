#!/usr/bin/env bats
#
# define --replace of a machine that exists (HPS::Workload::Edit): t/480 in process on a simulated node runner. Its exit status is the verdict.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export PERL5LIB="$ROOT/lib/perl"
}

@test "edit of a machine that exists: classification, refusals, networks live and stopped, failures and re-run, tenant rules, kept disk, IPS-63 G3" {
  run perl "$ROOT/t/485-workload-edit.t"
  [ "$status" -eq 0 ]
}
