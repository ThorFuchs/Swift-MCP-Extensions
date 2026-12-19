# Getting started

Add the package, create a transport and connect a client.

## Add the dependency

The module needs Swift 6.2 or later and the official SDK 1.x:

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    .package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", branch: "main"),
],
targets: [
    .executableTarget(
        name: "MyClient",
        dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "MCPAsyncHTTPClientTransport", package: "Swift-MCP-Extensions"),
        ]),
]
```

## Connect a client

```swift
import MCP
import MCPAsyncHTTPClientTransport

let transport = AsyncHTTPClientTransport(endpoint: URL(string: "https://example.com/mcp")!)
let client = Client(name: "my-client", version: "1.0.0")
try await client.connect(transport: transport)

let result = try await client.callTool(name: "echo", arguments: ["text": "hello"])
await client.disconnect()
```

`Client` picks the protocol revision. By default (`.automatic`) it tries
2026-07-28 first and falls back to the `initialize` handshake; pass
`Client.Configuration(protocolMode: .handshake)` or `.stateless(version:)` to choose.
The transport follows whatever the client negotiates; see <doc:ProtocolBehavior>.

A transport serves one connection. After ``AsyncHTTPClientTransport/disconnect()``
create a new one to connect again.

## Configure the transport

``AsyncHTTPClientTransport/Configuration`` holds every setting:

```swift
let transport = AsyncHTTPClientTransport(
    endpoint: endpoint,
    configuration: .init(
        maximumMessageBytes: 32 << 20,                // larger tool results
        readTimeout: .minutes(30),                    // long silent tool calls
        headers: { ["X-Api-Key": try await keychain.apiKey()] }))
```

- ``AsyncHTTPClientTransport/Configuration/maximumMessageBytes`` limits a JSON body
  and each SSE line or event (16 MiB by default).
- ``AsyncHTTPClientTransport/Configuration/headers`` runs before every request, so it
  can read a rotating credential.
- ``AsyncHTTPClientTransport/Configuration/opensStandaloneStream``,
  ``AsyncHTTPClientTransport/Configuration/terminatesSessionOnDisconnect`` and
  ``AsyncHTTPClientTransport/Configuration/resumptionAttempts`` tune the
  handshake revisions.

Request deadlines belong to the client: set `Client.Configuration.requestTimeout`.
The transport's ``AsyncHTTPClientTransport/Configuration/readTimeout`` only ends a
connection that sends nothing at all for that long.

## Share an HTTP client

Without an `httpClient` argument the transport creates its own `HTTPClient` and
shuts it down at disconnect. To share connections with the rest of your service,
pass yours:

```swift
import AsyncHTTPClient

let http = HTTPClient(
    eventLoopGroup: HTTPClient.defaultEventLoopGroup,
    configuration: .init(
        redirectConfiguration: .disallow,
        connectionPool: .init(idleTimeout: .seconds(60), concurrentHTTP1ConnectionsPerHostSoftLimit: 64)))
let transport = AsyncHTTPClientTransport(endpoint: endpoint, httpClient: http)
// ...
try await http.shutdown()  // yours to shut down, after every transport using it disconnected
```

Keep two settings when you pass a client:

- **Redirects.** Use `.disallow` when requests carry credentials. A transport-created
  client never follows redirects; yours follows its own configuration.
- **Connections per host.** Over HTTP/1.1 every request in flight holds a
  connection, and the GET stream holds one more. A server-to-client request
  (sampling, elicitation, roots) needs a connection for its reply, so a low limit
  can deadlock concurrent calls. The transport-created client allows 64.
