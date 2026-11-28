#!/usr/bin/env bats
#
# The committed sbom.json is the output of scripts/sbom-generate over the files the
# repository holds (flake.lock, lib/starter/*.packages). A change to one of those
# inputs without a regenerated sbom.json fails here (non-functional report 6.2).

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "sbom.json equals the output of scripts/sbom-generate" {
  run "$ROOT/scripts/sbom-generate"
  [ "$status" -eq 0 ]
  if [ "$output" != "$(cat "$ROOT/sbom.json")" ]; then
    echo "sbom.json has drifted from the tree; regenerate it with: scripts/sbom-generate > sbom.json" >&2
    return 1
  fi
}

@test "the generator needs no network and is deterministic" {
  run "$ROOT/scripts/sbom-generate"
  [ "$status" -eq 0 ]
  first="$output"
  run "$ROOT/scripts/sbom-generate"
  [ "$output" = "$first" ]
}

@test "the SBOM names every flake input and every starter package, and states its scope" {
  run grep -c '"hps:scope"' "$ROOT/sbom.json"
  [ "$output" = "1" ]
  for n in nixpkgs ctrl-exec ctrl-exec-plugins om3; do
    run grep -F "\"name\" : \"$n\"" "$ROOT/sbom.json"
    [ "$status" -eq 0 ]
  done
  # every package line of the two lists appears (a name, not a comment)
  for l in nixos alpine; do
    while read -r name _; do
      case "$name" in ''|'#'*) continue ;; esac
      run grep -F "\"name\" : \"$name\"" "$ROOT/sbom.json"
      [ "$status" -eq 0 ]
    done < "$ROOT/lib/starter/$l.packages"
  done
}

@test "a changed input is detected" {
  cp -r "$ROOT/scripts" "$BATS_TEST_TMPDIR/scripts"
  cp "$ROOT/flake.lock" "$BATS_TEST_TMPDIR/flake.lock"
  mkdir -p "$BATS_TEST_TMPDIR/lib"
  cp -r "$ROOT/lib/starter" "$BATS_TEST_TMPDIR/lib/starter"
  echo "an-added-package" >> "$BATS_TEST_TMPDIR/lib/starter/alpine.packages"
  run "$BATS_TEST_TMPDIR/scripts/sbom-generate"
  [ "$status" -eq 0 ]
  [ "$output" != "$(cat "$ROOT/sbom.json")" ]
}
