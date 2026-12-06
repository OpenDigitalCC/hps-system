# changelog.d

One file per change: `<YYYY-MM-DD>-<slug>.md`, holding the entry lines as they would stand in
`CHANGELOG.md` (`- **Added** ...`), no heading. `scripts/changelog-assemble` folds them into
`CHANGELOG.md` at a release cut and removes them. Do not edit `CHANGELOG.md` by hand.
See `docs/DEVELOPER.md`, "The changelog".
