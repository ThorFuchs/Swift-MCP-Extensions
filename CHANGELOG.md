# Changelog

All notable changes to this package are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before
1.0.0, a minor version may change public API; from 1.0.0 on, only a major
version does.

## [Unreleased]

### Added

- A [documentation website](https://thorfuchs.github.io/Swift-MCP-Extensions/)
  with an example, an overview of the add-ons and the API of every product.

### Changed

- CI checks that the package accepts the newest release of every platform
  package it depends on. No change to the library.

## [0.2.1] - 2026-12-22

### Security

- `MCPHummingbird`: the endpoint now receives the request's `Host`. Before,
  `OriginValidator` never saw it and skipped its host check, which protects
  local servers against DNS rebinding. A request with a host that is not
  allowed now gets `421`.

### Changed

- `MCPSchemaValidation` also accepts Swift-JSON 2.x: the requirement is now
  1.14.0 up to, but not including, 3.0.0. The public API is unchanged, and a
  host that stays on Swift-JSON 1.14 needs no change.

## [0.2.0] - 2026-12-20

### Added

- README: Swift Package Index badges, a section on how the package relates to
  the official SDK, and where each product's documentation lives.
- `Docs/repository-settings.md`: repository description, topics and Swift
  Package Index registration.
- `Scripts/api-breakage.sh` and a CI job that report public API changes that
  break callers, compared with the last tag. Before 1.0 the job only warns.

### Changed

- `.spi.yml` no longer pins a Swift version for documentation builds.

### Breaking

These changes prepare the public API for 1.0; see "Migrating to 0.2.0" below.

- `MCPTaskStoreSQLite`: no Swift-SQLite type is public any more.
  `SQLiteTaskStore.database`, `SQLiteTaskStore.migrations` and
  `SQLiteTaskStore.open(_:options:)` (with a `SQLiteConfiguration`) are
  internal. Use `open(path:options:)`; the new `Options.busyTimeout` and
  `Options.flushesDriveCache` cover the settings it did not. The new
  `SQLiteTaskStore.schemaVersion` names the file's schema.
- `SQLiteTaskStoreError` is a struct with a `code` (`duplicateID`,
  `recordTooLarge`, `invalidRecord`, `invalidOptions`, `storage`), a
  `message`, the `taskID` and the `underlying` error. Database failures are now
  `storage` errors instead of Swift-SQLite's `SQLiteError`.
- `MCPHTTPEndpointError`, `MCPServiceLifecycleError` and
  `ToolSchemaValidationError` are structs with an open `Code`, so later
  releases can add failure modes without breaking a `switch`. The former case
  names remain as static factories (`.alreadyStarted`, `.alreadyRun`,
  `.endedBeforeReady(_:)`, `.invalidArguments(tool:issues:)`, ...), so creating
  and comparing errors compiles unchanged; only pattern matching on cases
  changes. `ToolSchemaValidationError` exposes `tool`, `kind`, `issues` and
  `reason`; `MCPServiceLifecycleError` exposes `state`.
- `MCPHTTPEndpoint.Eras` is now the struct `MCPHTTPEndpoint.ProtocolEras`,
  with the same `.all`, `.statelessOnly` and `.handshakeOnly` values.
- `SwiftJSONSchemaValidator.Limits` is a struct with the same three presets.
- `MCPHummingbird`: `MCPConnectionWatcher` and `MCPHummingbirdBridge` are
  internal. `.mcpHTTP1()` and `.mcpTLS(...)` still install the watcher, and
  `addMCPEndpoint` covers what the bridge was for.
- `ToolSchemaValidation.appliesOutputSchema(to:)` is internal;
  `validateResult(_:)` applies the same rule.
- `MCPTelemetry.Configuration.networkTransport` takes an
  `MCPTelemetry.NetworkTransport` (`.tcp`, `.udp`, `.pipe`, `.unix`, `.quic`)
  instead of a string.

- No package traits any more. Swift-SQLite 1.7.0 and Swift-JSON 1.14.0 build
  on Swift 6.2, so `MCPTaskStoreSQLite` and `SwiftJSONSchemaValidator` are
  available on every supported toolchain. Remove `traits: ["SQLite"]` and
  `traits: ["JSONSchema"]` from your dependency on this package. Minimum
  versions: Swift-SQLite 1.7.0, Swift-JSON 1.14.0.

### Fixed

- `SwiftJSONSchemaValidator` converts deeply nested values without recursion.
  Before, a debug build on Apple platforms crashed with a stack overflow on
  values near the 512-level nesting limit.

- On Apple platforms, a local `$ref` such as `#/$defs/city` in a schema without
  `$id` failed to compile: Foundation resolves it against Swift-JSON's default
  `urn:` base to `urn://#/$defs/city`. Schemas without `$id` now compile with
  the base URI `https://tool-schema.invalid/root`, which is never fetched.

- A transport test that waited a fixed 150 ms for the authorizer's challenge
  now waits for the challenge itself; it failed under load on Swift 6.2.3.

- `SQLiteTaskStore.update(_:ifUnchangedFrom:)` now throws `CancellationError`
  like every other operation when the calling task is cancelled while it waits
  for the database.

### Migrating to 0.2.0

| 0.1.0 | 0.2.0 |
|---|---|
| `SQLiteTaskStore.open(SQLiteConfiguration(path: p), options: o)` | `SQLiteTaskStore.open(path: p, options: o)` |
| `catch SQLiteTaskStoreError.duplicateID(let id)` | `catch let error as SQLiteTaskStoreError where error.code == .duplicateID` (the id is `error.taskID`) |
| `catch let error as SQLiteError` | `catch let error as SQLiteTaskStoreError where error.code == .storage` |
| `catch ToolSchemaValidationError.invalidArguments(let tool, let issues)` | `catch let error as ToolSchemaValidationError where error.code == .invalidArguments` (then `error.tool`, `error.issues`) |
| `case .endedBeforeReady(let state)` on `MCPServiceLifecycleError` | `error.code == .endedBeforeReady`, then `error.state` |
| `MCPHTTPEndpoint.Eras` | `MCPHTTPEndpoint.ProtocolEras` |
| `switch limits { case .balanced: ... }` | `if limits == .balanced { ... }` |
| `.init(networkTransport: "pipe")` | `.init(networkTransport: .pipe)` |
| `.http1()` plus `MCPConnectionWatcher()` in `additionalChannelHandlers` | `.mcpHTTP1()` |

## [0.1.0] - 2026-12-19

First release: seven add-on products for the official MCP Swift SDK
(`MCP` 1.0.0 up to the next major version). Swift 6.2 is the floor; two
products' engines need Swift 6.4 and sit behind opt-in package traits.

### Added

- `MCPTaskStoreSQLite` (trait `SQLite`, Swift 6.4): `SQLiteTaskStore`, a
  durable `TaskStore` on Swift-SQLite. Writes commit with `synchronous=FULL`;
  atomic `update(_:ifUnchangedFrom:)`; indexed listing and expiry; unfinished
  tasks are failed on open.
- `MCPHTTPEndpoint`: one endpoint that serves the per-request revision
  (2026-07-28) and handshake sessions (2025-11-25 and earlier) for any HTTP
  framework, with a session cap, idle reaping, `DELETE` and session-principal
  binding.
- `MCPHummingbird`: `addMCPEndpoint(_:at:maximumBodyBytes:serverCard:)`,
  `MCPEndpointService`, `MCPRequestContext`, the `.mcpHTTP1()` and
  `.mcpTLS(...)` server builders (streams end as soon as the client leaves;
  TLS shutdown in about 0.1 s instead of NIOSSL's 5-second timeout).
- `MCPAsyncHTTPClientTransport`: `AsyncHTTPClientTransport`, a Streamable
  HTTP client transport on AsyncHTTPClient for both eras, with GET streams,
  `Last-Event-ID` resumption, `DELETE` on disconnect and the official
  `HTTPClientAuthorizer`.
- `MCPSchemaValidation`: tool argument and structured-result validation on
  servers (`Server.addTool(_:validatingWith:policy:handler:)`) and clients
  (`ToolSchemaCatalog`, `Client.callTool(name:arguments:meta:validatingWith:checksArguments:)`),
  with a pluggable engine; trait `JSONSchema` (Swift 6.4) adds
  `SwiftJSONSchemaValidator`, an offline Draft 2020-12 engine.
- `MCPObservability`: `ObservedTransport`, a `TransportWrapper` that records
  OpenTelemetry MCP spans and metrics and propagates trace context in
  `params._meta`; `MCPTelemetry` with bounded series and tracked requests.
- `MCPServiceLifecycle`: `MCPServerService` runs a `Server` as a
  swift-service-lifecycle `Service`; `MCPReadiness` for probes.
- A DocC catalog for every product, built with warnings as errors, and a
  check that every public symbol is documented (`Scripts/docs.sh`).
- Per-product line coverage report and gate (`Scripts/coverage.sh`).
- CI on Linux (Swift 6.2.3 and 6.4.4, every trait combination, debug and
  release) and macOS; documentation and coverage gates; the official
  conformance suite's server and client legs with the add-ons swapped in.
- Contributor, security and conduct policies; issue and pull request
  templates; release and repository-settings guides.

[Unreleased]: https://github.com/ThorFuchs/Swift-MCP-Extensions/compare/0.2.1...HEAD
[0.2.1]: https://github.com/ThorFuchs/Swift-MCP-Extensions/compare/0.2.0...0.2.1
[0.2.0]: https://github.com/ThorFuchs/Swift-MCP-Extensions/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/ThorFuchs/Swift-MCP-Extensions/releases/tag/0.1.0
