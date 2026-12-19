# Getting started

Add an MCP endpoint to a Hummingbird application.

## Overview

### Add the dependency

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0"),
// ...
.target(name: "MyServer", dependencies: [
    .product(name: "MCP", package: "swift-sdk"),
    .product(name: "MCPHTTPEndpoint", package: "Swift-MCP-Extensions"),
    .product(name: "MCPHummingbird", package: "Swift-MCP-Extensions"),
    .product(name: "Hummingbird", package: "hummingbird"),
]),
```

### Make servers

The endpoint asks for a new `Server` for the per-request era and for each
handshake session. Register the same tools on each; keep shared state outside:

```swift
let notes = NotesDatabase()

@Sendable func makeServer() async -> Server {
    let server = Server(name: "com.example/notes", version: "1.0.0")
    await server.addTool(listNotes) { _, _ in .text(try await notes.summary()) }
    return server
}
```

### Serve the endpoint

```swift
let endpoint = MCPHTTPEndpoint(
    configuration: .init(originValidator: .localhost(port: 8080)),
    makeServer: makeServer)
let router = Router(context: MCPRequestContext.self)
router.addMCPEndpoint(endpoint)  // POST, GET and DELETE on /mcp
router.get("readyz") { _, _ in HTTPResponse.Status.ok }
let app = Application(
    router: router,
    server: .mcpHTTP1(),
    configuration: .init(address: .hostname("127.0.0.1", port: 8080)),
    services: [MCPEndpointService(endpoint)])
try await app.runService()
```

`runService()` installs the signal handlers; SIGTERM or SIGINT starts a
graceful shutdown that stops every MCP session and ends open streams.

### Choose a path and limits

``Hummingbird/RouterMethods/addMCPEndpoint(_:at:maximumBodyBytes:serverCard:)``
takes the path (default `/mcp`), the largest request body (default 4 MiB) and
an optional `ServerCardResponder`. Session limits and validators are part of
the endpoint's configuration; see the `MCPHTTPEndpoint` documentation.

### Use your own request context

Any `RequestContext` works. If yours conforms to
``MCPConnectionAwareRequestContext`` by exposing the request's `channel`,
streams end as soon as the client leaves; otherwise at the next keep-alive
write.
