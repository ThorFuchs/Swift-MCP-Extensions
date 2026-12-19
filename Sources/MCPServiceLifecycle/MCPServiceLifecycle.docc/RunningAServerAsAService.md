# Running a server as a service

Start, stop and probe an MCP server with the rest of the process.

## Overview

### Ending the process when the client leaves

``MCPServerService/run()`` returns when the transport closes; for stdio, when
the client closes standard input. ServiceGroup treats a service that returns
on its own as an error unless you say otherwise, so give the service
`successTerminationBehavior: .gracefullyShutdownGroup`: the client going away
then shuts the process down cleanly.

### Shutdown order

ServiceGroup shuts services down in reverse order. List what the MCP handlers
use (a database, an HTTP client, a task store) before the MCP service, so it
is still there while the server stops:

```swift
let group = ServiceGroup(configuration: .init(
    services: [
        .init(service: database),
        .init(service: mcp, successTerminationBehavior: .gracefullyShutdownGroup),
    ],
    gracefulShutdownSignals: [.sigterm],
    logger: logger))
```

On graceful shutdown the service calls `Server.stop()`: open
`subscriptions/listen` streams end with their result, then the transport
disconnects. A shutdown while the transport is still connecting ends the run
cleanly. Cancelling the task that runs the group stops the server too, and
`run()` then throws `CancellationError`.

### Readiness probes

``MCPReadiness`` moves through ``MCPReadiness/State/idle``,
``MCPReadiness/State/starting``, ``MCPReadiness/State/ready``,
``MCPReadiness/State/draining`` and then ``MCPReadiness/State/stopped`` or
``MCPReadiness/State/failed``. Answer a probe from
``MCPReadiness/isReady``, for example in Hummingbird:

```swift
router.get("readyz") { _, _ -> HTTPResponse.Status in
    mcp.readiness.isReady ? .ok : .serviceUnavailable
}
```

Code that must not run before the server serves can wait:

```swift
try await mcp.readiness.waitUntilReady()
```

`waitUntilReady()` throws ``MCPServiceLifecycleError/endedBeforeReady(_:)``
if the run ends first, for example because the transport could not connect.

### Making the transport late

``MCPServerService/init(server:logger:makeTransport:)`` makes the transport
only when the service runs. Use it where making the transport opens a
resource (a socket, a child process), so nothing opens before the group runs.

### One run per service

A service runs once; a second ``MCPServerService/run()`` throws
``MCPServiceLifecycleError/alreadyRun``. To serve again, make a new service
with a new transport.

### HTTP servers

The HTTP endpoint serves many servers, one per session, so it is not one
``MCPServerService``. Run it with `MCPEndpointService` from `MCPHummingbird`,
in the same group if the process also serves a local transport.
