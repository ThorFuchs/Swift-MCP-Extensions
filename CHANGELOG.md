# Changelog

All notable changes to this package are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the package
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before
1.0.0, a minor version may change public API; from 1.0.0 on, only a major
version does.

## [Unreleased]

### Added

- README: Swift Package Index badges, a section on how the package relates to
  the official SDK, and where each product's documentation lives.
- `Docs/repository-settings.md`: repository description, topics and Swift
  Package Index registration.
- `Scripts/api-breakage.sh` and a CI job that report public API changes that
  break callers, compared with the last tag. Before 1.0 the job only warns.

### Changed

- `.spi.yml` no longer pins a Swift version for documentation builds.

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

[Unreleased]: https://github.com/ThorFuchs/Swift-MCP-Extensions/compare/0.1.0...HEAD
[0.1.0]: https://github.com/ThorFuchs/Swift-MCP-Extensions/releases/tag/0.1.0
