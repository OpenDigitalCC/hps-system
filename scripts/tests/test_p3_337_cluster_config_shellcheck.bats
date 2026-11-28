#!/usr/bin/env bats
#
# scripts/cluster-config.d/*.sh are fragments that run_cluster_configuration (cli/cluster-configure.sh)
# sources inside a function, so `local` and `return` are valid in them; shellcheck, reading one file
# alone, reports `local` outside a function (SC2168, error severity). 050-set-storage-network.sh said
# nothing about it and carried 16 such errors. A directive says it, and every fragment is clean at error
# severity.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "every cluster-config.d fragment is clean at shellcheck error severity" {
  command -v shellcheck > /dev/null || skip "shellcheck is not installed"
  run shellcheck -S error -f gcc "$ROOT"/scripts/cluster-config.d/*.sh
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the fragments are sourced inside a function, which is what makes their local and return valid" {
  run sed -n '/^run_cluster_configuration() {/,/^}/p' "$ROOT/cli/cluster-configure.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *'for script in "$script_dir"/*.sh; do'* ]]
  [[ "$output" == *'source "$script"'* ]]
}

@test "the directive sits in the one fragment that needs it, with its reason" {
  grep -q '^# shellcheck disable=SC2168$' "$ROOT/scripts/cluster-config.d/050-set-storage-network.sh"
  grep -q 'sourced by run_cluster_configuration' "$ROOT/scripts/cluster-config.d/050-set-storage-network.sh"
  [ "$(grep -l 'shellcheck disable=SC2168' "$ROOT"/scripts/cluster-config.d/*.sh | wc -l)" -eq 1 ]
}
