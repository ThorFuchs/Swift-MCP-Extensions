# Releasing

A release is a signed, annotated git tag on `main` plus a GitHub release whose
notes are the version's `CHANGELOG.md` section. Only a maintainer tags, and
only after the release gate below is green on the exact commit.

## Versioning

- Semantic Versioning. `0.x` while the API settles: a minor version may change
  public API. From `1.0.0`, breaking changes need a major version.
- Release candidates are `X.Y.Z-rc.N`. SwiftPM only resolves them for
  dependents that ask for a pre-release explicitly.
- The official SDK requirement stays `.upToNextMajor(from: "1.0.0")`. Raising
  its lower bound is a minor release; a new official major is a major release.
- The Swift floor (6.2) changes only in a minor (pre-1.0) or major release.

## Release gate

All on the commit to be tagged:

1. CI green: every Linux and macOS job, documentation and coverage.
2. Official conformance workflow green, server and client legs, against the
   official SDK version in `Package.resolved` (run it manually if the last
   run is older than the last dependency change).
3. `Scripts/coverage.sh` locally on Swift 6.4 with all traits: every product
   at 90% of lines or more. Record the table in the release notes.
4. `Scripts/docs.sh --all` on Swift 6.4: every public symbol documented, no
   DocC warnings.
5. `Scripts/api-breakage.sh` (also the CI job of the same name): every
   breaking change against the previous tag is intended and listed in
   `CHANGELOG.md`. From 1.0 on, a breaking change needs a new major version.
6. A 6.2 consumer check: a scratch package on Swift 6.2.3 that depends on the
   tag candidate by revision, with no traits, resolves without Swift-SQLite and
   Swift-JSON and builds every product but `MCPTaskStoreSQLite`.
7. `CHANGELOG.md`: move "Unreleased" to the new version with today's date and
   add the compare link.
8. README: dependency snippets name the new version.

## Steps

```bash
git switch main && git pull --ff-only
git tag -s X.Y.Z -m "X.Y.Z"
git push origin X.Y.Z
```

Then create the GitHub release from the tag with the CHANGELOG section as its
notes, and mark release candidates as pre-releases. Swift Package Index picks
the tag up on its own; its documentation build uses `.spi.yml`.

## After a release

- Open a new "Unreleased" section in `CHANGELOG.md`.
- Dependents in this family (Swift-MCPFS) move their requirement in their
  own pull request.
