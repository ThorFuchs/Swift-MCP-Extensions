# ``MCPAsyncHTTPClientTransport``

A Streamable HTTP client transport for the official MCP Swift SDK, built on AsyncHTTPClient.

## Overview

The official SDK's `HTTPClientTransport` sends requests with `URLSession`. This
module offers the same role on [AsyncHTTPClient](https://github.com/swift-server/async-http-client)
and SwiftNIO: ``AsyncHTTPClientTransport`` conforms to the SDK's `Transport`
protocol, so an `MCP.Client` uses it like any other transport.

Choose it when:

- your client runs on Linux, where `URLSession` comes from
  swift-corelibs-foundation;
- your process already runs on SwiftNIO (Hummingbird, Vapor, gRPC Swift) and should
  share its event loops and connection pool;
- you want one HTTP stack for MCP and the rest of your service.

The transport serves both eras of the protocol: the per-request 2026-07-28 revision
and the session-based handshake revisions (2025-11-25 and earlier). It reuses the
official SDK's authorization, so `OAuthAuthorizer` and any other
`HTTPClientAuthorizer` work unchanged.

```swift
import MCP
import MCPAsyncHTTPClientTransport

let transport = AsyncHTTPClientTransport(endpoint: URL(string: "https://example.com/mcp")!)
let client = Client(name: "my-client", version: "1.0.0")
try await client.connect(transport: transport)
let tools = try await client.listTools().tools
await client.disconnect()
```

The official client conformance suite passes with this transport in place of
`HTTPClientTransport` in its `everything-client`, on its default, 2025-11-25 and
2026-07-28 legs.

## Topics

### Essentials

- <doc:GettingStarted>
- ``AsyncHTTPClientTransport``
- ``AsyncHTTPClientTransport/Configuration``

### Guides

- <doc:Authorization>
- <doc:ProtocolBehavior>
- <doc:MigratingFromHTTPClientTransport>
