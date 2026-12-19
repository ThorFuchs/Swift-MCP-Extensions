# Repository settings

Settings that live in GitHub, not in files. A maintainer applies them once
under **Settings**; this page records what they should be and why.

## General

- Default branch: `main`.
- Pull requests: allow merge commits only (history of each add-on stays
  readable and bisectable); turn off squash and rebase merging.
- Automatically delete head branches: on.
- Issues on; Discussions optional; Wiki off (documentation lives in DocC).

## Branch protection for `main` (ruleset)

Under **Settings → Rules → Rulesets**, a branch ruleset targeting the default
branch:

- Restrict deletions; block force pushes.
- Require a pull request before merging: 1 approval, dismiss stale approvals
  on new commits, require review from Code Owners, require conversation
  resolution.
- Require status checks to pass, branch up to date before merging. Required
  checks (names as CI reports them):
  - `Linux, Swift 6.2.3, debug, traits none`
  - `Linux, Swift 6.2.3, release, traits none`
  - `Linux, Swift 6.4.4, debug, traits none`
  - `Linux, Swift 6.4.4, debug, traits SQLite`
  - `Linux, Swift 6.4.4, debug, traits JSONSchema`
  - `Linux, Swift 6.4.4, debug, traits SQLite,JSONSchema`
  - `Linux, Swift 6.4.4, release, traits SQLite,JSONSchema`
  - `macOS, Xcode 26, traits none`
  - `Documentation (DocC, warnings as errors, every public symbol documented)`
  - `Coverage (every product at or above 90% of lines)`
- Require signed commits: recommended once every maintainer signs.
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
