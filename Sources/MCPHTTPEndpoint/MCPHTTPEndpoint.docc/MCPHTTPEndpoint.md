# ``MCPHTTPEndpoint``

One MCP endpoint that serves both protocol eras, for any HTTP framework.

## Overview

The official MCP Swift SDK ships `StatelessHTTPServerTransport` and
`StatefulHTTPServerTransport`, which turn one `HTTPRequest` into one
`HTTPResponse`, but it leaves routing to the application: which `Server`
answers a request, how sessions are created, found, capped and closed.
``MCPHTTPEndpoint/MCPHTTPEndpoint`` is that routing, with no dependency on an
HTTP framework.

- Requests at the per-request revision (2026-07-28) go to one shared `Server`.
- A handshake `initialize` (2025-11-25 and earlier) starts a session with its
  own `Server`; later requests reach it by their `Mcp-Session-Id` header, and
  `DELETE` ends it.
- The number of sessions is capped and idle sessions are closed.
- Every request passes the SDK's validation pipeline (origin, `Accept`,
  `Content-Type`, protocol version, session) plus any validators you add, such
  as a `BearerTokenValidator`.

`MCPHummingbird` serves an endpoint from Hummingbird 2. For another framework,
see <doc:WritingAFrameworkAdapter>.

```swift
import MCP
import MCPHTTPEndpoint

let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost(port: 8080))) {
    let server = Server(name: "com.example/notes", version: "1.0.0")
    // ... register tools, resources and prompts ...
    return server
}
try await endpoint.start()
// For each HTTP request: convert it, then write the response back.
let response = await endpoint.handle(request)
// On shutdown:
await endpoint.stop()
```

## Topics

### Essentials

- <doc:ServingBothEras>
- ``MCPHTTPEndpoint/MCPHTTPEndpoint``
- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration``

### Framework adapters

- <doc:WritingAFrameworkAdapter>

### Errors

- ``MCPHTTPEndpointError``
