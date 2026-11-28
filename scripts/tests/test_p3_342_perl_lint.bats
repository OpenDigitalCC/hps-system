#!/usr/bin/env bats
#
# scripts/perl-lint runs perlcritic with .perlcriticrc over lib/perl and the Perl tools of
# bin at severity 5 (the policies brought to zero: `return undef`, `return sort`, sleep via
# select, the interactive test) and exits non-zero on a finding. Non-functional report
# 2.1, 2.3.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  command -v perlcritic > /dev/null || skip "perlcritic is not installed"
}

@test "the profiles exist at the repository root" {
  [ -f "$ROOT/.perlcriticrc" ]
  [ -f "$ROOT/.perltidyrc" ]
}

@test "scripts/perl-lint passes on the tree at severity 5" {
  run "$ROOT/scripts/perl-lint"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "scripts/perl-lint refuses a severity that is not 1 to 5" {
  run "$ROOT/scripts/perl-lint" 9
  [ "$status" -eq 2 ]
}

@test "scripts/perl-lint fails on a return undef, naming the policy and the line" {
  mkdir -p "$BATS_TEST_TMPDIR/t/scripts" "$BATS_TEST_TMPDIR/t/lib/perl/HPS" "$BATS_TEST_TMPDIR/t/bin"
  cp "$ROOT/scripts/perl-lint" "$BATS_TEST_TMPDIR/t/scripts/perl-lint"
  cp "$ROOT/.perlcriticrc" "$BATS_TEST_TMPDIR/t/.perlcriticrc"
  printf 'package HPS::Bad;\nuse strict;\nuse warnings;\nsub f { return undef }\n1;\n' > "$BATS_TEST_TMPDIR/t/lib/perl/HPS/Bad.pm"
  printf '#!/usr/bin/env perl\nuse strict;\nuse warnings;\nprint "ok\\n";\n' > "$BATS_TEST_TMPDIR/t/bin/tool"
  run "$BATS_TEST_TMPDIR/t/scripts/perl-lint"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Bad.pm:4"* ]]
  [[ "$output" == *"ProhibitExplicitReturnUndef"* ]]
}

@test "scripts/perl-lint fails on a return sort" {
  mkdir -p "$BATS_TEST_TMPDIR/t/scripts" "$BATS_TEST_TMPDIR/t/lib/perl/HPS" "$BATS_TEST_TMPDIR/t/bin"
  cp "$ROOT/scripts/perl-lint" "$BATS_TEST_TMPDIR/t/scripts/perl-lint"
  cp "$ROOT/.perlcriticrc" "$BATS_TEST_TMPDIR/t/.perlcriticrc"
  printf 'package HPS::Bad;\nuse strict;\nuse warnings;\nsub f { my @x = (2, 1); return sort @x }\n1;\n' > "$BATS_TEST_TMPDIR/t/lib/perl/HPS/Bad.pm"
  printf '#!/usr/bin/env perl\nuse strict;\nuse warnings;\nprint "ok\\n";\n' > "$BATS_TEST_TMPDIR/t/bin/tool"
  run "$BATS_TEST_TMPDIR/t/scripts/perl-lint"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ProhibitReturnSort"* ]]
}

@test "no return undef or return sort is left outside the recorded exceptions" {
  # Registry.pm keeps four, annotated with the reason; nothing else may.
  run grep -rnE 'return[[:space:]]+(undef|sort)\b' "$ROOT/lib/perl" "$ROOT/bin"
  [ "$status" -eq 1 ] || {
    [ -z "$(echo "$output" | grep -v 'no critic (Subroutines::ProhibitExplicitReturnUndef)')" ]
  }
}
