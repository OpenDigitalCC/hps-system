#!/usr/bin/env bats
#
# IPS-42 row 7: the date suffix rule; rename exists since D2 (stopped machines, the guest's own host name is the guest's); the skill and the docs say plainly that the date
# suffix of a workload name marks "destroy me after this task", and that a VM
# which may live beyond one task is named without the date. The skill lives
# outside this repository, so its half is checked where it is present.

@test "docs/WORKLOADS.md states the date suffix rule and what rename does and needs" {
  doc="${BATS_TEST_DIRNAME}/../../docs/WORKLOADS.md"
  grep -q 'date suffix marks "destroy me after this task", not "made on"' "$doc"
  grep -q 'named without the date from the start' "$doc"
  grep -q '`hps-workload rename <old> <new>` changes it' "$doc"
  grep -q 'for a workload whose machines are stopped' "$doc"
  grep -q "the guest's own host name is the guest's" "$doc"
}

@test "the workload tool has a rename verb: it wants two names" {
  run perl -I"${BATS_TEST_DIRNAME}/../../lib/perl" "${BATS_TEST_DIRNAME}/../../bin/hps-workload" rename a
  [ "$status" -eq 2 ]
  [[ "$output" == *"rename takes <old> <new>"* ]]
}

@test "the skill says the date means destroy me and names a long-lived VM without it" {
  SKILL="${HPS_SKILL_DIR:-/home/claude/.claude/skills/hps-workloads}"
  [ -f "$SKILL/SKILL.md" ] || skip "no $SKILL/SKILL.md"
  grep -q 'The date suffix means "destroy me after this task"' "$SKILL/SKILL.md"
  grep -q 'named without the date from the start' "$SKILL/SKILL.md"
}
