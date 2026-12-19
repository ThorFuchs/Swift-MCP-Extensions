# ``MCPServiceLifecycle``

Run an MCP server as a swift-service-lifecycle service, with readiness and graceful shutdown.

## Overview

[swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle)
starts a process's services together, and on SIGTERM or SIGINT shuts them
down in reverse order. ``MCPServerService`` makes one MCP `Server` on one
transport such a service: the service group starts the server and stops it on
graceful shutdown or cancellation.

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

``MCPServerService/readiness`` reports where the run is, for readiness
probes and for code that must wait until the server serves.

The module depends only on the official `MCP` product, ServiceLifecycle and
swift-log.

## Topics

### Essentials

- <doc:RunningAServerAsAService>
- ``MCPServerService``

### Readiness

- ``MCPReadiness``

### Errors

- ``MCPServiceLifecycleError``
