#!/usr/bin/env bats
#
# Every test file has the execute bit (owner rule: new test files need +x). The runners pass files by name,
# so a file without the bit still ran; the bit is what tells a reader, and a tool that lists executables,
# that the file is a test. Twenty-four Perl test files under t/ lacked it.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "every t/*.t file is executable" {
  run find "$ROOT/t" -maxdepth 1 -type f -name '*.t' ! -perm -u+x
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "every scripts/tests/*.bats file is executable" {
  run find "$ROOT/scripts/tests" -maxdepth 1 -type f -name '*.bats' ! -perm -u+x
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "there are test files to check (the finds above are not vacuous)" {
  [ "$(find "$ROOT/t" -maxdepth 1 -type f -name '*.t' | wc -l)" -gt 60 ]
  [ "$(find "$ROOT/scripts/tests" -maxdepth 1 -type f -name '*.bats' | wc -l)" -gt 150 ]
}
