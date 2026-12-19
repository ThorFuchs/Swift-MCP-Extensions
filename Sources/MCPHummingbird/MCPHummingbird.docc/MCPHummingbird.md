# ``MCPHummingbird``

Serve an MCP endpoint, both protocol eras, over HTTP or HTTPS from Hummingbird 2.

## Overview

`MCPHummingbird` connects an `MCPHTTPEndpoint` to a
[Hummingbird 2](https://github.com/hummingbird-project/hummingbird) router.
One call adds the routes; a service starts the endpoint with the application
and stops its sessions on graceful shutdown.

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

What it adds over plain routes:

- A server-sent event stream ends as soon as its client goes away, instead of
  at the next keep-alive write. This needs ``MCPRequestContext`` (or another
  ``MCPConnectionAwareRequestContext``) and the `.mcpHTTP1()` or `.mcpTLS(...)`
  server builder, which add an ``MCPConnectionWatcher`` to each connection.
- Graceful shutdown ends open streams, so the application does not wait for
  them.
- `.mcpTLS(...)` closes TLS connections promptly; see <doc:HostingOverTLS>.
- Request bodies are limited (4 MiB by default, `413` beyond).
- An optional Server Card route (SEP-2127) at `<path>/server-card`.

## Topics

### Essentials

- <doc:GettingStarted>
- ``Hummingbird/RouterMethods/addMCPEndpoint(_:at:maximumBodyBytes:serverCard:)``
- ``MCPEndpointService``
- ``MCPRequestContext``

### HTTPS

- <doc:HostingOverTLS>

### Connections

- ``MCPConnectionAwareRequestContext``
- ``MCPConnectionWatcher``

### Building your own routes

- ``MCPHummingbirdBridge``
