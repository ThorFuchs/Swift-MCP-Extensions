# ``MCPObservability``

OpenTelemetry spans, metrics and logs for MCP clients and servers, as a transport wrapper.

## Overview

``ObservedTransport`` wraps any transport of the official MCP Swift SDK, on a
server or a client, and records what passes through it following the
[OpenTelemetry semantic conventions for MCP](https://opentelemetry.io/docs/specs/semconv/gen-ai/mcp/),
through [swift-distributed-tracing](https://github.com/apple/swift-distributed-tracing)
and [swift-metrics](https://github.com/apple/swift-metrics). Bootstrap those
systems as usual, for example with swift-otel, or pass a tracer and a metrics
factory in ``MCPTelemetry/Configuration``.

```swift
import MCP
import MCPObservability

// One per process: it holds the metric handlers and the series limit.
let telemetry = MCPTelemetry(configuration: .init(networkTransport: .pipe))

let transport = ObservedTransport(wrapping: StdioTransport(), role: .server, telemetry: telemetry)
try await server.start(transport: transport)
```

A client and a server that both use this module share one trace: trace
context travels in `params._meta` (SEP-414).

Payloads, arguments and results are never recorded.

## Topics

### Essentials

- <doc:SpansMetricsAndPropagation>
- ``ObservedTransport``
- ``MCPTelemetry``

### Names

- ``MCPMetricNames``
- ``MCPTelemetry/NetworkTransport``
