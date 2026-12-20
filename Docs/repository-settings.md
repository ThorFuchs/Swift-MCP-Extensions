# Repository settings

Settings that live in GitHub, not in files. A maintainer applies them once
under **Settings**; this page records what they should be and why.

## General

- Default branch: `main`.
- Pull requests: allow merge commits only (history of each add-on stays
  readable and bisectable); turn off squash and rebase merging.
- Automatically delete head branches: on.
- Issues on; Discussions optional; Wiki off (documentation lives in DocC).

## About (the repository's front page)

- Description: "Add-ons for the official MCP Swift SDK: Hummingbird hosting,
  durable SQLite tasks, AsyncHTTPClient transport, OpenTelemetry, schema
  validation, service lifecycle" (GitHub caps it at 350 characters).
- Website: the package's Swift Package Index page,
  `https://swiftpackageindex.com/ThorFuchs/Swift-MCP-Extensions`, once listed.
- Topics: `mcp`, `model-context-protocol`, `swift`, `swift-package-manager`,
  `server-side-swift`, `hummingbird`, `swift-nio`, `opentelemetry`,
  `json-schema`, `sqlite`, `llm`, `ai`.
- Releases on, Packages and Deployments off.

## Swift Package Index

1. Requirements, all met from 0.1.0: public repository, a semantic version
   tag, `Package.swift` at the root, an OSI license.
2. Add the package through
   [the Swift Package Index's add-a-package form](https://github.com/SwiftPackageIndex/PackageList/issues/new/choose)
   with the URL `https://github.com/ThorFuchs/Swift-MCP-Extensions.git`. Its
   bot opens the pull request to the package list.
3. After the first build, check the compatibility matrix and the
   documentation of each target listed in `.spi.yml`. The index builds
   with every product's full API.

## Branch protection for `main` (ruleset)

Under **Settings → Rules → Rulesets**, a branch ruleset targeting the default
branch:

- Restrict deletions; block force pushes.
- Require a pull request before merging, with conversation resolution.
  Required approvals: 0 while the repository has one maintainer. GitHub never
  lets the author of a pull request approve it, so with one maintainer who is
  also the author, "1 approval" or "require review from Code Owners" blocks
  every merge (the bypass list is empty). Raise it to 1, with Code Owners and
  "dismiss stale approvals", once a second maintainer joins.
- Require status checks to pass, branch up to date before merging. Required
  checks (names as CI reports them):
  - `Linux, Swift 6.2.3, debug`
  - `Linux, Swift 6.2.3, release`
  - `Linux, Swift 6.4.4, debug`
  - `Linux, Swift 6.4.4, release`
  - `macOS, Xcode 26`
  - `Documentation (DocC, warnings as errors, every public symbol documented)`
  - `Coverage (every product at or above 90% of lines)`
  - `API breakage against the last tag (reports only before 1.0)`
- Require signed commits: on. Commits made in the GitHub web interface, by
  GitHub's merge button and by Claude Code's cloud sessions are signed by
  GitHub; a maintainer without a signing key pushes through a pull request.
- Bypass list: empty. Maintainers merge through pull requests like everyone
  else.

The conformance workflow is not a required check: it runs only when wire
code changes, weekly, and before a release (see [RELEASING.md](RELEASING.md)).

## Tags

A tag ruleset for `*`: restrict creations, updates and deletions to
maintainers, so release tags cannot move.

## Security

Under **Settings → Code security**:

- Private vulnerability reporting: on (SECURITY.md points to it).
- Dependabot alerts and security updates: on (`.github/dependabot.yml` adds
  version updates for SwiftPM and Actions).
- Secret scanning and push protection: on.
- Code scanning: optional; CodeQL supports Swift on macOS runners.

## Actions

- Workflow permissions: read repository contents only (the workflows declare
  `permissions: contents: read`).
- Allow GitHub Actions to create and approve pull requests: off.
- Fork pull request workflows: require approval for first-time contributors.
