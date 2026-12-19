# Swift MCP Extensions

[![CI](https://github.com/ThorFuchs/Swift-MCP-Extensions/actions/workflows/ci.yml/badge.svg)](https://github.com/ThorFuchs/Swift-MCP-Extensions/actions/workflows/ci.yml)
[![Official conformance](https://github.com/ThorFuchs/Swift-MCP-Extensions/actions/workflows/conformance.yml/badge.svg)](https://github.com/ThorFuchs/Swift-MCP-Extensions/actions/workflows/conformance.yml)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FThorFuchs%2FSwift-MCP-Extensions%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/ThorFuchs/Swift-MCP-Extensions)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FThorFuchs%2FSwift-MCP-Extensions%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/ThorFuchs/Swift-MCP-Extensions)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

Add-ons for the official [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
(`MCP`, 1.x). Each add-on is its own library product, plugs into one of the SDK's
public extension points, and depends on nothing it does not need.

## Relationship to the official SDK

This is an independent, community-maintained package; it is not part of the
Model Context Protocol project. It builds only on the official SDK's public
API, never forks or re-exports its types, and follows its major version. Where
an add-on fills a gap the official SDK plans to close (request middleware in
SEP-3371, schema validation in SEP-1613), we would rather see the code move
upstream than keep a parallel implementation, and will help port it.

The add-ons grew out of an earlier standalone Swift SDK (Swift-MCP-SDK), which
is retired in favour of the official one.

## Products

| Product | Extension point | Needs |
|---|---|---|
| `MCPTaskStoreSQLite` | `TaskStore`: durable tasks in SQLite | Swift 6.4, trait `SQLite` |
| `MCPHTTPEndpoint` | `HTTPServerTransport` routing (both eras on one path) | |
| `MCPHummingbird` | Hummingbird 2 hosting, HTTPS | |
| `MCPAsyncHTTPClientTransport` | `Transport` (Streamable HTTP client on AsyncHTTPClient) | |
| `MCPServiceLifecycle` | `Server` start/stop as a `Service`, readiness | |
| `MCPObservability` | `TransportWrapper` (OpenTelemetry MCP spans and metrics) | |
| `MCPSchemaValidation` | `addTool` / `callTool`: tool input and output validation | engine: Swift 6.4, trait `JSONSchema` |

Every product has a DocC catalog with getting-started and behaviour guides,
published on the [Swift Package Index](https://swiftpackageindex.com/ThorFuchs/Swift-MCP-Extensions) and built locally with
`Scripts/docs.sh`. The Swift Package Index builds documentation without
package traits, so it shows `MCPTaskStoreSQLite`'s guides but not its API and
leaves out `SwiftJSONSchemaValidator`; `Scripts/docs.sh` on Swift 6.4 builds
both. Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## Requirements

- Swift 6.2 or later, the same floor as the official SDK.
- `MCPTaskStoreSQLite` only: Swift 6.4 and the `SQLite` package trait (below).
- `SwiftJSONSchemaValidator` in `MCPSchemaValidation` only: Swift 6.4 and the
  `JSONSchema` package trait (below).
- macOS 15, iOS 18 or Linux.
- The official `MCP` package, 1.0.0 up to the next major version.

## Installation

Add the package next to the official SDK and depend on the products you use:

```swift
dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    .package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0"),
],
targets: [
    .target(name: "MyServer", dependencies: [
        .product(name: "MCP", package: "swift-sdk"),
        .product(name: "MCPHummingbird", package: "Swift-MCP-Extensions"),
    ]),
]
```

Only the products you name are built; each brings only its own dependencies.

## MCPTaskStoreSQLite

A durable task store for `TaskManager`: tasks survive restarts and crashes.
It is built on Swift-SQLite, which needs Swift 6.4, so it is opt-in. Enable
the `SQLite` trait where you depend on this package; without it, SwiftPM never
loads Swift-SQLite and the other products build on Swift 6.2:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0", traits: ["SQLite"]),
// ...
.product(name: "MCPTaskStoreSQLite", package: "Swift-MCP-Extensions"),
```

```swift
import MCP
import MCPTaskStoreSQLite

let store = try await SQLiteTaskStore.open(path: "/var/lib/my-server/tasks.sqlite")
let tasks = TaskManager(store: store, configuration: [.defaultTimeToLive(.seconds(600))])
await server.serveTasks(with: tasks)
// ...
await store.close()
```

- Every write commits with `synchronous=FULL` before it returns.
- `update(_:ifUnchangedFrom:)` is atomic (the SDK's default is not).
- `tasks/list` pages through an index instead of reading every task.
- On open, tasks that were working or waiting for input are marked failed:
  their work lived in the old process. Turn this off with
  `SQLiteTaskStore.Options(failsUnfinishedTasksOnOpen: false)`.
- Identifiers and owners compare byte for byte, as in `InMemoryTaskStore`.
- A task's encoding is limited to `Options.maximumRecordBytes` (8 MiB by default).

## MCPHTTPEndpoint and MCPHummingbird

The official SDK's HTTP server transports answer one request at a time and
leave routing to the app. `MCPHTTPEndpoint` is that routing, with no framework
dependency. Requests at 2026-07-28 go to one shared `Server`. A handshake
`initialize` starts a session that later requests reach by `Mcp-Session-Id`.
The endpoint caps the number of sessions, closes idle ones, and ends a session
on `DELETE`. `MCPHummingbird` serves an endpoint from Hummingbird 2:

```swift
import Hummingbird
import MCP
import MCPHTTPEndpoint
import MCPHummingbird

let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost(port: 8080))) {
    await makeServer()  // a configured, not yet started MCP.Server
}
let router = Router(context: MCPRequestContext.self)
router.addMCPEndpoint(endpoint)
let app = Application(
    router: router,
    server: .mcpHTTP1(),  // or: try .mcpTLS(tlsConfiguration: tls)
    configuration: .init(address: .hostname("127.0.0.1", port: 8080)),
    services: [MCPEndpointService(endpoint)])
try await app.runService()
```

- A server-sent event stream ends as soon as its client goes away. This needs
  `MCPRequestContext` and the `.mcpHTTP1()` or `.mcpTLS(...)` builder.
- Graceful shutdown ends open streams, so the server does not wait for them.
- `.mcpTLS(...)` works around a NIOSSL behaviour. When Hummingbird allows
  half-closed connections and the peer answers the server's close_notify, a
  server-initiated TLS close waits for NIOSSL's 5-second timeout. With this
  builder, shutdown with an open TLS stream takes about 0.1 s instead of 5 s;
  `TLSCloseTests` pins both.

## MCPAsyncHTTPClientTransport

A Streamable HTTP client transport on AsyncHTTPClient (SwiftNIO) instead of
`URLSession`, for Linux services and apps that already run on NIO. It is a
drop-in `Transport` for `MCP.Client` and serves both eras:

```swift
import MCP
import MCPAsyncHTTPClientTransport

let transport = AsyncHTTPClientTransport(
    endpoint: URL(string: "https://example.com/mcp")!,
    configuration: .init(authorizer: OAuthAuthorizer(configuration: oauth)))
let client = Client(name: "my-client", version: "1.0.0")
try await client.connect(transport: transport)
```

- 2026-07-28: one POST per message, `MCP-Protocol-Version` from the message's
  `_meta`, and `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*` from the client. Cancelling a
  request closes its POST.
- 2025-11-25 and earlier: the `initialize` reply's `Mcp-Session-Id` goes on every
  later request; after `notifications/initialized` a GET stream receives
  server-initiated messages and reconnects with `Last-Event-ID`; a response
  stream that ends early is resumed the same way; `disconnect()` sends `DELETE`.
- Authorization reuses the official `HTTPClientAuthorizer` (such as
  `OAuthAuthorizer`) with its `401`/`403` retries. Its own discovery and token
  requests still use `URLSession` (`Configuration.authorizationSession`).
- Without an `httpClient` argument the transport creates a client that never
  follows redirects and shuts it down at `disconnect()`. A client you pass stays
  yours, with its own redirect setting.
- Time spent in the authorizer (an interactive sign-in) is reported per request,
  so `Client` timeouts leave it out, as with the official transport.
- Not covered: per-request tracking inside JSON-RPC batches, and the official
  transport's `requestModifier` (use `Configuration.headers`).

The DocC catalog covers getting started, authorization, the wire behaviour of
each protocol revision and migrating from `HTTPClientTransport`; build it with
`Scripts/docs.sh`.

The official client conformance suite passes with this transport in place of
`HTTPClientTransport` in its `everything-client`: default, 2025-11-25 and
2026-07-28 legs, auth scenarios included.

## MCPSchemaValidation

The official SDK carries tool schemas as `Value` and does not check them
(SEP-1613 is partial upstream). `MCPSchemaValidation` checks tool arguments
against `inputSchema` and structured results against `outputSchema`, on the
server and on the client. The engine is pluggable (`ToolSchemaValidator`). The
`JSONSchema` trait adds `SwiftJSONSchemaValidator`, an offline Draft 2020-12
engine on Swift-JSON, which needs Swift 6.4. Without the trait, SwiftPM never
loads Swift-JSON, and the validation API builds on Swift 6.2 for an engine of
your own.

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0", traits: ["JSONSchema"]),
// ...
.product(name: "MCPSchemaValidation", package: "Swift-MCP-Extensions"),
```

On the server, register the tool through the validating `addTool`:

```swift
import MCP
import MCPSchemaValidation

try await server.addTool(weatherTool, validatingWith: SwiftJSONSchemaValidator()) { arguments, context in
    CallTool.Result(structuredContent: ["temperature": 18, "conditions": "cloudy"])
}
```

- The schemas compile once, at registration; an unusable schema throws and
  registers nothing.
- Arguments that do not match never reach the handler. The client gets a tool
  error result (`isError: true`) that names the failing keywords, as the
  2025-11-25 specification asks, or with
  `ToolValidationPolicy(onInvalidArguments: .invalidParams)` a JSON-RPC
  `invalid params` error. Arguments the engine cannot evaluate within its
  limits are refused the same way.
- A successful result whose `structuredContent` is missing or does not match
  the `outputSchema` becomes a JSON-RPC internal error, or a tool error with
  `onInvalidResult: .toolError`. Error results, input requests and task
  handles pass through unchecked.

On the client, compile the listed tools once and call through the catalog:

```swift
let catalog = try ToolSchemaCatalog(tools: try await client.listTools().tools,
                                    validator: SwiftJSONSchemaValidator())
let result = try await client.callTool(name: "get_weather", arguments: ["city": "Berlin"],
                                       validatingWith: catalog)
```

A result that does not match its `outputSchema` throws
`ToolSchemaValidationError`. A tool whose schema the engine cannot compile
(for instance one that declares draft-07) is left out of the catalog and
called unchecked; `catalog.unusable` says why, and
`onUnusableSchema: .fail` throws instead.

`SwiftJSONSchemaValidator` reads schemas without `$schema` as Draft 2020-12,
the MCP default, and refuses other dialects. `$ref` resolves inside the schema
and against `Options.documents` only; nothing is fetched. Every compile and
check runs under finite limits (`.conservative`, `.balanced`, `.generous`).
`format` is an annotation unless `assertsFormats` is set. See
[Docs/value-fidelity.md](Docs/value-fidelity.md) for how `Value` numbers reach
the engine.
## MCPObservability

`ObservedTransport` wraps any transport, on a server or a client, and records
spans and metrics that follow the OpenTelemetry semantic conventions for MCP,
through swift-distributed-tracing and swift-metrics. Bootstrap those systems
as usual (for example with swift-otel), or pass a tracer and a metrics factory:

```swift
import MCP
import MCPObservability

// One per process: it holds the metric handlers and the series limit.
let telemetry = MCPTelemetry(configuration: .init(networkTransport: "pipe"))

let transport = ObservedTransport(wrapping: StdioTransport(), role: .server, telemetry: telemetry)
try await server.start(transport: transport)
```

- Spans: `mcp.server` for each request or notification the peer sends,
  `mcp.client` for each one sent to it, named `tools/call echo`,
  `prompts/get p` or the method. Attributes: `mcp.method.name`,
  `jsonrpc.request.id`, `gen_ai.tool.name`, `gen_ai.prompt.name`,
  `mcp.protocol.version`, `mcp.session.id`, `error.type`, `rpc.status_code`,
  `network.*`. `mcp.resource.uri` only with `recordsResourceURIs`.
- Trace context goes out in `params._meta` (SEP-414), spliced into the encoded
  bytes so nothing else in the message changes; context the caller already put
  there wins. Incoming context there becomes the server span's parent, so a
  client and a server that both use this package share one trace.
- Metrics: `mcp.{server,client}.operation.duration` and
  `mcp.{server,client}.session.duration`, plus `mcp.transport.messages`,
  `mcp.transport.message.size` and `mcp.transport.requests.active`.
- Error classification: a JSON-RPC error sets `error.type` to its code, except
  -32700, -32600, -32601, -32602 and -32002 (the caller's mistake), which only
  set `rpc.status_code`. A `tools/call` result with `isError` is `_OTHER`;
  cancelled requests are `cancelled`, and requests open when the connection
  ends are `connection_closed`.
- Payloads, arguments and results are never recorded. Tool, prompt and unknown
  method names come from the peer, so after `maximumMetricSeries` (1000) they
  are reported as `_OTHER`, and at most `maximumTrackedRequests` (4096)
  requests per direction are tracked at a time.
- Limits: the server's handlers run in the SDK's own tasks, so the server span
  is not their current span; the request middleware planned for SDK 1.2
  (SEP-3371) would allow that. Batches are counted and traced, but trace
  context is only injected into single messages.

## MCPServiceLifecycle

`MCPServerService` runs one `Server` on one transport as a
[swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle)
`Service`: the service group starts the server and stops it on graceful
shutdown or cancellation. A stdio server that stops on SIGTERM or SIGINT:

```swift
import Logging
import MCP
import MCPServiceLifecycle
import ServiceLifecycle

let server = Server(name: "com.example/files", version: "1.0.0")
// ... register tools, resources and prompts ...
let mcp = MCPServerService(server: server, transport: StdioTransport(), logger: logger)
let group = ServiceGroup(configuration: .init(
    services: [.init(service: mcp, successTerminationBehavior: .gracefullyShutdownGroup)],
    gracefulShutdownSignals: [.sigterm, .sigint],
    logger: logger))
try await group.run()
```

- `run()` returns when the transport closes, for stdio when the client closes
  standard input. `successTerminationBehavior: .gracefullyShutdownGroup` turns
  that into the end of the process; ServiceGroup's default treats it as an error.
- Graceful shutdown calls `Server.stop()`: open `subscriptions/listen` streams
  end with their result, then the transport disconnects. A shutdown while the
  transport is still connecting ends the run cleanly.
- ServiceGroup stops services in reverse order. List what the handlers use (a
  database, an HTTP client) before the MCP service, so it is still there while
  the server stops.
- `readiness` says where the run is (`idle`, `starting`, `ready`, `draining`,
  `stopped`, `failed`); `waitUntilReady()` waits for the server to serve.
  A readiness route in Hummingbird:

  ```swift
  router.get("readyz") { _, _ -> HTTPResponse.Status in
      mcp.readiness.isReady ? .ok : .serviceUnavailable
  }
  ```
- `MCPServerService(server:logger:makeTransport:)` makes the transport only
  when the service runs.
- A service runs once. The HTTP endpoint serves many servers, one per session:
  run it with `MCPEndpointService` from `MCPHummingbird`, in the same group if
  the process also serves a local transport.

## Rules for add-ons

- Depend on the official `MCP` product within its major version; never fork or
  re-export its types.
- Each heavy dependency lives in exactly one product.
- Swift-JSON or other JSON libraries never appear in public signatures; the
  public JSON type is `MCP.Value`. See [Docs/value-fidelity.md](Docs/value-fidelity.md)
  for what `Value` keeps and loses.

## Testing

```bash
swift test                               # Swift 6.2 or later
swift test --traits SQLite,JSONSchema    # Swift 6.4: adds the SQLite store and SwiftJSONSchemaValidator
Scripts/docs.sh                          # DocC for every product, warnings as errors, all public symbols documented
Scripts/coverage.sh                      # line coverage per product; fails below 90%
# TLSCloseTests need python3 (MCP_TEST_PYTHON to override); they are skipped without it.
# The official conformance suite's server legs, with tasks kept in SQLite:
Scripts/conformance/run-official-conformance.sh 1.0.0
# Its client legs, with the everything-client on AsyncHTTPClientTransport:
Scripts/conformance/run-official-client-conformance.sh 1.0.0
```

The conformance scripts clone the official SDK at the given ref, swap in the
add-on (`SQLiteTaskStore` in `everything-server`, `AsyncHTTPClientTransport` in
`everything-client`), and run the default, 2025-11-25 and 2026-07-28 legs against
the official baselines. They need Node 24.

CI runs the tests on Linux (Swift 6.2.3 without traits; Swift 6.4.4 with each
trait combination; debug and release) and macOS, plus the documentation and
coverage gates. The conformance workflow runs when wire code changes, weekly,
and on demand.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the rules for add-ons and the
quality bar of a pull request, [SECURITY.md](SECURITY.md) to report a
vulnerability, and [Docs/RELEASING.md](Docs/RELEASING.md) for the release gate.

## License

Apache License 2.0. See [LICENSE](LICENSE).
