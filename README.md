# Swift MCP Extensions

Add-ons for the official [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
(`MCP`, 1.x). Each add-on is its own library product, plugs into one of the SDK's
public extension points, and depends on nothing it does not need.

These packages replace the matching parts of our earlier standalone SDK
(Swift-MCP-SDK), which is being retired in favour of the official SDK.

## Products

| Product | Extension point | Status |
|---|---|---|
| `MCPTaskStoreSQLite` | `TaskStore` | Merged |
| `MCPHTTPEndpoint` | `HTTPServerTransport` routing (both eras on one path) | Merged |
| `MCPHummingbird` | Hummingbird 2 hosting, HTTPS | Merged |
| `MCPAsyncHTTPClientTransport` | `Transport` (Streamable HTTP client on AsyncHTTPClient) | In review |
| `MCPServiceLifecycle` | `Server` start/stop | Planned |
| `MCPObservability` | `TransportWrapper` | Planned |
| `MCPSchemaValidation` | `addTool` / `callTool`: tool input and output validation | In review |

## Requirements

- Swift 6.2 or later, the same floor as the official SDK.
- `MCPTaskStoreSQLite` only: Swift 6.4 and the `SQLite` package trait (below).
- `SwiftJSONSchemaValidator` in `MCPSchemaValidation` only: Swift 6.4 and the
  `JSONSchema` package trait (below).
- macOS 15, iOS 18 or Linux.
- The official `MCP` package, 1.0.0 up to the next major version.

## MCPTaskStoreSQLite

A durable task store for `TaskManager`: tasks survive restarts and crashes.
It is built on Swift-SQLite, which needs Swift 6.4, so it is opt-in. Enable
the `SQLite` trait where you depend on this package; without it, SwiftPM never
loads Swift-SQLite and the other products build on Swift 6.2:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", branch: "main", traits: ["SQLite"]),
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
- Not covered: per-request tracking inside JSON-RPC batches, and the official
  transport's `requestModifier` (use `Configuration.headers`).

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
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", branch: "main", traits: ["JSONSchema"]),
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

## Rules for add-ons

- Depend on the official `MCP` product within its major version; never fork or
  re-export its types.
- Each heavy dependency lives in exactly one product.
- Swift-JSON or other JSON libraries never appear in public signatures; the
  public JSON type is `MCP.Value`. See [Docs/value-fidelity.md](Docs/value-fidelity.md)
  for what `Value` keeps and loses.

## Testing

```bash
swift test                  # Swift 6.2 or later
swift test --traits SQLite  # Swift 6.4: adds the SQLite store's tests
swift test --traits JSONSchema  # Swift 6.4: adds SwiftJSONSchemaValidator's tests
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

## License

Apache License 2.0. See [LICENSE](LICENSE).
