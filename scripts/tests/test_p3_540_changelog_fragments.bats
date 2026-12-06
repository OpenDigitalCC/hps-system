#!/usr/bin/env bats
#
# The changelog is one small file per change (changelog.d/), folded into CHANGELOG.md by
# scripts/changelog-assemble at a release cut; scripts/changelog-check fails a branch that
# edits CHANGELOG.md by hand. Plus the gate's choice of base for its shellcheck step.

bats_require_minimum_version 1.5.0

setup() {
  TEST_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/p3-540.XXXXXX")"
  export TEST_DIR
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  A="$ROOT/scripts/changelog-assemble"
  C="$ROOT/scripts/changelog-check"
  R="$TEST_DIR/repo"
  mkdir -p "$R/changelog.d"
  git -C "$R" init -q -b main
  git -C "$R" config user.email t@example.org
  git -C "$R" config user.name t
  cat > "$R/CHANGELOG.md" <<'EOT'
---
title: "Changelog"
---

# Changelog

Intro text.

## 2026-12-04

- **Fixed** old four a
- **Fixed** old four b

## 2026-12-02

- **Added** old two

## A themed span (2026-12-01)

- **Added** span entry
EOT
  git -C "$R" add -A
  git -C "$R" commit -q -m base
}

teardown() {
  rm -rf "$TEST_DIR"
}

frag() { printf '%s\n' "${@:2}" > "$R/changelog.d/$1"; }
asm() { run "$A" --root "$R" "$@"; }

# --- assembler

@test "a new, newest date gets its heading above the others" {
  frag 2026-12-06-one.md '- **Added** six one'
  asm
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -n '^## ' "$R/CHANGELOG.md" | cut -d: -f2 | head -2 | paste -sd'|')" = "## 2026-12-06|## 2026-12-04" ]
  grep -qxF -- '- **Added** six one' "$R/CHANGELOG.md"
  [ "$(awk '/^## 2026-12-06/{f=1;next} /^## /{f=0} f&&NF' "$R/CHANGELOG.md")" = "- **Added** six one" ]
  [ ! -e "$R/changelog.d/2026-12-06-one.md" ]
}

@test "an existing date is reused and the entries go after the ones already there" {
  frag 2026-12-04-x.md '- **Added** four new'
  asm
  [ "$status" -eq 0 ]
  [ "$(grep -c '^## 2026-12-04$' "$R/CHANGELOG.md")" -eq 1 ]
  [ "$(awk '/^## 2026-12-04/{f=1;next} /^## /{f=0} f&&NF' "$R/CHANGELOG.md" | paste -sd'|')" = "- **Fixed** old four a|- **Fixed** old four b|- **Added** four new" ]
  # the next section is still separated by a blank line
  grep -B1 '^## 2026-12-02$' "$R/CHANGELOG.md" | head -1 | grep -q '^$'
}

@test "two fragments of one date go in name order, a fragment may hold several lines" {
  frag 2026-12-06-b.md '- **Fixed** b1' '- **Fixed** b2'
  frag 2026-12-06-a.md '- **Added** a1'
  asm
  [ "$status" -eq 0 ]
  [ "$(awk '/^## 2026-12-06/{f=1;next} /^## /{f=0} f&&NF' "$R/CHANGELOG.md" | paste -sd'|')" = "- **Added** a1|- **Fixed** b1|- **Fixed** b2" ]
}

@test "a date between two dates goes between them, and one older than all dates goes after the last date section" {
  frag 2026-12-03-mid.md '- **Added** three'
  frag 2026-11-30-old.md '- **Added** november'
  asm
  [ "$status" -eq 0 ]
  [ "$(grep '^## ' "$R/CHANGELOG.md" | paste -sd'|')" = "## 2026-12-04|## 2026-12-03|## 2026-12-02|## 2026-11-30|## A themed span (2026-12-01)" ]
}

@test "run twice it changes nothing the second time" {
  frag 2026-12-06-one.md '- **Added** six one'
  asm
  [ "$status" -eq 0 ]
  cp "$R/CHANGELOG.md" "$TEST_DIR/after1"
  asm
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to do"* ]]
  cmp "$R/CHANGELOG.md" "$TEST_DIR/after1"
}

@test "--check says what it would do and changes nothing" {
  frag 2026-12-06-one.md '- **Added** six one'
  cp "$R/CHANGELOG.md" "$TEST_DIR/before"
  asm --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"2026-12-06  2026-12-06-one.md"* ]]
  cmp "$R/CHANGELOG.md" "$TEST_DIR/before"
  [ -e "$R/changelog.d/2026-12-06-one.md" ]
  [ -z "$(git -C "$R" status --porcelain -- CHANGELOG.md)" ]
}

@test "tracked fragments are git rm'd and CHANGELOG.md is staged; an untracked one is just removed; README.md stays" {
  frag 2026-12-06-one.md '- **Added** six one'
  echo "about" > "$R/changelog.d/README.md"
  git -C "$R" add -A
  git -C "$R" commit -q -m frags
  frag 2026-12-06-two.md '- **Added** six two'
  asm
  [ "$status" -eq 0 ]
  [ -e "$R/changelog.d/README.md" ]
  [ ! -e "$R/changelog.d/2026-12-06-one.md" ] && [ ! -e "$R/changelog.d/2026-12-06-two.md" ]
  git -C "$R" status --porcelain | grep -q '^D  changelog.d/2026-12-06-one.md'
  git -C "$R" status --porcelain | grep -q '^M  CHANGELOG.md'
}

@test "refused by name, and nothing at all changes: bad name, bad date, heading inside, empty" {
  cp "$R/CHANGELOG.md" "$TEST_DIR/before"
  frag 2026-12-06-good.md '- **Added** good'
  frag 'notes.md' '- **Added** x'
  frag 2026-13-01-month.md '- **Added** x'
  frag 2026-02-30-day.md '- **Added** x'
  frag 2026-12-06-Upper.md '- **Added** x'
  frag 2026-12-06-head.md '## 2026-12-06' '- **Added** x'
  frag 2026-12-06-head2.md '- **Added** x' '### sub'
  : > "$R/changelog.d/2026-12-06-empty.md"
  asm
  [ "$status" -eq 3 ]
  local n
  for n in notes.md 2026-13-01-month.md 2026-02-30-day.md 2026-12-06-Upper.md 2026-12-06-head.md 2026-12-06-head2.md 2026-12-06-empty.md; do
    [[ "$output" == *"$n:"* ]] || { echo "not named: $n"; false; }
  done
  [[ "$output" != *"2026-12-06-good.md:"* ]]
  [[ "$output" == *"notes.md: the name is not"* ]]
  [[ "$output" == *"2026-12-06-Upper.md: the name is not"* ]]
  [[ "$output" == *"2026-12-06-head.md: it has a heading line inside"* ]]
  cmp "$R/CHANGELOG.md" "$TEST_DIR/before"
  [ -e "$R/changelog.d/2026-12-06-good.md" ]
}

@test "never loses an entry: every old line stays in order and every fragment line lands exactly once" {
  frag 2026-12-06-a.md '- **Added** A1' '  continued A1' '- **Added** A2'
  frag 2026-12-04-b.md '- **Fixed** B1'
  frag 2026-12-04-c.md '- **Fixed** B1'
  frag 2026-12-02-d.md '- **Changed** D1'
  frag 2026-11-01-e.md '- **Changed** E1'
  grep -v '^$' "$R/CHANGELOG.md" > "$TEST_DIR/old-lines"
  asm
  [ "$status" -eq 0 ]
  grep -v '^$' "$R/CHANGELOG.md" > "$TEST_DIR/new-lines"
  # old lines, in order, are a subsequence of the new ones
  run bash -c 'o=$(wc -l < "$1"); n=$(diff <(cat "$1") <(cat "$2") | grep -c "^<"); echo "removed=$n"' _ "$TEST_DIR/old-lines" "$TEST_DIR/new-lines"
  [ "$output" = "removed=0" ]
  [ "$(grep -cx -- '- \*\*Added\*\* A1' "$R/CHANGELOG.md")" -eq 1 ]
  [ "$(grep -cx -- '  continued A1' "$R/CHANGELOG.md")" -eq 1 ]
  [ "$(grep -cx -- '- \*\*Added\*\* A2' "$R/CHANGELOG.md")" -eq 1 ]
  [ "$(grep -cx -- '- \*\*Fixed\*\* B1' "$R/CHANGELOG.md")" -eq 2 ]
  [ "$(grep -cx -- '- \*\*Changed\*\* D1' "$R/CHANGELOG.md")" -eq 1 ]
  [ "$(grep -cx -- '- \*\*Changed\*\* E1' "$R/CHANGELOG.md")" -eq 1 ]
  [ -z "$(ls "$R/changelog.d")" ]
}

# --- the direct-edit check

branch() { git -C "$R" checkout -q -b work; }
commit() { git -C "$R" add -A; git -C "$R" commit -q -m "$1"; }
chk() { run bash -c 'cd "$1" && "$2"' _ "$R" "$C"; }

@test "check: a fragment alone passes; a hand edit of CHANGELOG.md fails; nothing at all passes" {
  branch
  chk
  [ "$status" -eq 0 ]
  frag 2026-12-06-one.md '- **Added** six one'
  commit frag
  chk
  [ "$status" -eq 0 ]
  printf -- '- **Added** by hand\n' >> "$R/CHANGELOG.md"
  commit hand
  chk
  [ "$status" -eq 3 ]
  [[ "$output" == *"added, not from a removed fragment: - **Added** by hand"* ]]
}

@test "check: an uncommitted hand edit fails too, and removing an entry fails" {
  branch
  sed -i 's/^- \*\*Added\*\* old two$/- **Added** old two, rewritten/' "$R/CHANGELOG.md"
  chk
  [ "$status" -eq 3 ]
  [[ "$output" == *"removed: - **Added** old two"* ]]
}

@test "check: an assembler run passes, also when its fragments were committed on the branch before" {
  frag 2026-12-06-one.md '- **Added** six one'
  commit frag
  branch
  frag 2026-12-06-two.md '- **Added** six two'
  commit frag2
  asm
  [ "$status" -eq 0 ]
  commit cut
  chk
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "check: a cut with a hand-written line added to it fails" {
  branch
  frag 2026-12-06-one.md '- **Added** six one'
  commit frag
  asm
  [ "$status" -eq 0 ]
  printf -- '- **Added** smuggled\n' >> "$R/CHANGELOG.md"
  commit cut
  chk
  [ "$status" -eq 3 ]
  [[ "$output" == *"smuggled"* ]]
}

@test "check: this repository passes it" {
  cd "$ROOT"
  run "$C"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# --- the gate's base for shellcheck

gate_repo() {
  command -v shellcheck > /dev/null || skip "no shellcheck"
  [ -x "$ROOT/scripts/gate" ] || skip "scripts/gate is not in this tree"
  G="$TEST_DIR/g"
  mkdir -p "$G"
  git -C "$G" init -q -b main
  git -C "$G" config user.email t@example.org
  git -C "$G" config user.name t
  printf '#!/bin/bash\necho ok\n' > "$G/a.sh"
  printf '#!/bin/bash\necho ok\n' > "$G/b.sh"
  git -C "$G" add -A; git -C "$G" commit -q -m base
}
gate() { run env HPS_GATE_ROOT="$G" HPS_GATE_ONLY=shellcheck "$ROOT/scripts/gate"; }

@test "gate: on a branch the shellcheck step compares against the merge base, so every commit of the branch is linted" {
  gate_repo
  git -C "$G" checkout -q -b work
  printf '#!/bin/bash\nd=$1\nrm -rf "$d/"\n' > "$G/a.sh"      # new findings in the FIRST commit
  git -C "$G" commit -q -am first
  printf '#!/bin/bash\necho fine\n' > "$G/b.sh"
  git -C "$G" commit -q -am second
  gate
  [[ "$output" == *"FAIL a.sh"* ]] || { echo "$output"; false; }
  [[ "$output" == *"ok   b.sh"* ]]
}

@test "gate: on main it is still HEAD~1, and an uncommitted tree is still HEAD" {
  gate_repo
  printf '#!/bin/bash\nx=1\ncat $x\n' > "$G/a.sh"
  git -C "$G" commit -q -am last
  printf '#!/bin/bash\necho fine\n' > "$G/b.sh"
  git -C "$G" commit -q -am last2
  gate
  [[ "$output" == *"b.sh"* && "$output" != *"a.sh"* ]] || { echo "$output"; false; }
  printf '#!/bin/bash\necho changed\n' > "$G/b.sh"
  gate
  [[ "$output" == *"b.sh: 0 -> 0"* && "$output" != *"a.sh"* ]] || { echo "$output"; false; }
}

# --- the gate on an archive with no .git (gate-pack)

@test "gate-pack: the archive has relative paths and the baseline, and the gate run from it judges the branch as a checkout does" {
  gate_repo
  git -C "$G" checkout -q -b work
  printf '#!/bin/bash\nd=$1\nrm -rf "$d/"\n' > "$G/a.sh"
  git -C "$G" commit -q -am first
  printf '#!/bin/bash\necho fine\n' > "$G/b.sh"
  git -C "$G" commit -q -am second
  run bash "$ROOT/scripts/gate-pack" "$G" work "$TEST_DIR/p.tgz"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "$(sha256sum "$TEST_DIR/p.tgz" | cut -d' ' -f1)  $TEST_DIR/p.tgz" ]]
  run tar -tzf "$TEST_DIR/p.tgz"
  [[ "$output" != *$'\n/'* && "$output" != *".."* ]]
  mkdir -p "$TEST_DIR/u"
  tar -xzf "$TEST_DIR/p.tgz" -C "$TEST_DIR/u"
  [ ! -e "$TEST_DIR/u/.git" ]
  [ "$(cat "$TEST_DIR/u/.gate-base/changed")" = $'a.sh\nb.sh' ]
  [ -f "$TEST_DIR/u/.gate-base/old/a.sh" ]
  mkdir -p "$TEST_DIR/u/scripts"
  cp "$ROOT/scripts/gate" "$TEST_DIR/u/scripts/gate"
  run env HPS_GATE_ONLY=shellcheck bash "$TEST_DIR/u/scripts/gate"
  [[ "$output" == *"FAIL a.sh"* ]] || { echo "$output"; false; }
  [[ "$output" == *"ok   b.sh: 0 -> 0"* ]]
  [ "$status" -eq 1 ]
}

@test "gate: an archive with neither .git nor a baseline fails, saying so; the jobs default follows HPS_GATE_HOST_IS_SHARED" {
  command -v shellcheck > /dev/null || skip "no shellcheck"
  mkdir -p "$TEST_DIR/n/scripts"
  cp "$ROOT/scripts/gate" "$TEST_DIR/n/scripts/gate"
  run env -u HPS_BATS_JOBS -u HPS_GATE_HOST_IS_SHARED HPS_GATE_ONLY=shellcheck bash "$TEST_DIR/n/scripts/gate"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the shellcheck baseline is missing"* ]]
  [[ "$output" == *"== bats ($(nproc) jobs)"* ]]
  run env -u HPS_BATS_JOBS HPS_GATE_ONLY=shellcheck HPS_GATE_HOST_IS_SHARED=1 bash "$TEST_DIR/n/scripts/gate"
  [[ "$output" == *"== bats (2 jobs)"* ]]
  run env HPS_GATE_ONLY=shellcheck HPS_GATE_HOST_IS_SHARED=1 HPS_BATS_JOBS=5 bash "$TEST_DIR/n/scripts/gate"
  [[ "$output" == *"== bats (5 jobs)"* ]]
}

# --- scripts without an extension are shell scripts too, by their shebang

@test "gate: a script with no extension and a bash or sh shebang is linted; .bats, perl and plain files are not" {
  gate_repo
  git -C "$G" checkout -q -b work
  mkdir -p "$G/bin"
  printf '#!/usr/bin/env bash\nd=$1\nrm -rf "$d/"\n' > "$G/bin/tool"        # new findings
  printf '#!/bin/sh\necho fine\n' > "$G/bin/other"
  printf '#!/usr/bin/env bats\n@test "x" {\n  rm -rf "$d/"\n}\n' > "$G/bin/t.bats"
  printf '#!/usr/bin/perl\nprint "hi";\n' > "$G/bin/p"
  printf 'rm -rf "$d/"\n' > "$G/bin/notes"
  git -C "$G" add -A; git -C "$G" commit -q -m work
  gate
  [[ "$output" == *"FAIL bin/tool"* ]] || { echo "$output"; false; }
  [[ "$output" == *"ok   bin/other: 0 -> 0"* ]]
  [[ "$output" != *"t.bats"* && "$output" != *"bin/p:"* && "$output" != *"notes"* ]]
  [ "$status" -eq 1 ]
  # and the archive carries it with its baseline
  run bash "$ROOT/scripts/gate-pack" "$G" work "$TEST_DIR/p.tgz"
  [ "$status" -eq 0 ]
  mkdir -p "$TEST_DIR/u"
  tar -xzf "$TEST_DIR/p.tgz" -C "$TEST_DIR/u"
  [ "$(cat "$TEST_DIR/u/.gate-base/changed")" = $'bin/other\nbin/tool' ]
}
