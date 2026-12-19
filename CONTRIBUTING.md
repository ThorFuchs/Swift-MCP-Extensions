# Contributing

Thank you for helping. This package adds to the official
[MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk); it does not
fork it. Changes that belong in the SDK itself go there, and we are glad to
help move code upstream when the maintainers want it.

## Before you start

- For a bug, open an issue with the bug template: Swift version, platform,
  package traits, the official SDK version from `Package.resolved`, and the
  smallest code that shows it.
- For a new add-on or a public API change, open an issue first so the design
  can be agreed before the code is written.
- Security problems: do not open a public issue. See [SECURITY.md](SECURITY.md).

## Rules for add-ons

- Depend on the official `MCP` product within its major version
  (`.upToNextMajor(from: "1.0.0")`); never fork or re-export its types.
- Each heavy dependency lives in exactly one product.
- No JSON library other than `MCP.Value` appears in a public signature.
- Swift 6.2 is the floor. A dependency that needs a newer toolchain goes behind
  an opt-in package trait (see `SQLite` and `JSONSchema` in `Package.swift`), so
  a 6.2 consumer never loads it.
- Swift 6 language mode, strict concurrency, no `@unchecked Sendable` without a
  comment that says why it is safe.

## Quality bar for a pull request

Every pull request keeps these true; CI checks the first four.

1. `swift build` and `swift test` pass on Swift 6.2.3 (no traits) and Swift 6.4
   (no traits, each trait, all traits), on Linux and macOS.
2. Every public symbol has a documentation comment, and the product's DocC
   catalog builds with warnings as errors: `Scripts/docs.sh <Target>`.
3. `Package.resolved` does not change unless the pull request is about
   dependencies.
4. No compiler warnings in our own targets.
5. New behaviour has tests. Line coverage of the changed product stays at 90%
   or above (`Scripts/coverage.sh`).
6. `CHANGELOG.md` has an entry under "Unreleased".
7. If the change touches the wire (transports, endpoint, task store), the
   official conformance suite still passes:
   `Scripts/conformance/run-official-conformance.sh` and
   `Scripts/conformance/run-official-client-conformance.sh`.

## Running the checks locally

```bash
swift test                                   # Swift 6.2 or later
swift test --traits SQLite,JSONSchema        # Swift 6.4: everything
Scripts/docs.sh --all                        # DocC for every product, warnings as errors
Scripts/coverage.sh                          # per-product line coverage
Scripts/api-breakage.sh                      # public API breaks against the last tag
```

`TLSCloseTests` need `python3` (`MCP_TEST_PYTHON` overrides it); they are
skipped without it. The conformance scripts need Node 24 and npm.

## Commits and pull requests

- One topic per pull request; keep the history readable (squash fixups).
- Write commit subjects in the imperative ("Add …", "Fix …").
- Pull requests are merged with a merge commit after one approving review and
  green CI.

## License

By contributing you agree that your contribution is licensed under the
[Apache License 2.0](LICENSE), the same license as the official SDK.
