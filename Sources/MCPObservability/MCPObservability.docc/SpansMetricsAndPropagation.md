# Spans, metrics and trace propagation

What the wrapper records, and how to keep its cost bounded.

## Overview

### Spans

| Span | Kind | When |
|---|---|---|
| `mcp.server` | server | Each request or notification the peer sends, from receipt to the response |
| `mcp.client` | client | Each request or notification sent to the peer, from sending to the response |

Spans are named after the method and, where there is one, the target:
`tools/call echo`, `prompts/get greeting`, `initialize`.

Attributes: `mcp.method.name`, `jsonrpc.request.id`, `gen_ai.tool.name`,
`gen_ai.prompt.name`, `mcp.protocol.version` (from the negotiated version),
`mcp.session.id`, `error.type`, `rpc.status_code`, `network.transport` and
`network.protocol.name`. `mcp.resource.uri` is recorded only with
``MCPTelemetry/Configuration/recordsResourceURIs``, since URIs can carry
private data. Notifications get spans without duration unless
``MCPTelemetry/Configuration/tracesNotifications`` is off.

### Errors

- A JSON-RPC error sets `error.type` to its code, except -32700, -32600,
  -32601, -32602 and -32002: those mean the caller sent something the receiver
  could not serve, and only set `rpc.status_code`.
- A `tools/call` result with `isError: true` is `error.type` `_OTHER`.
- A request cancelled with `notifications/cancelled` or
  `Transport.abandonRequest(_:)` ends as `cancelled`; requests still open when
  the connection ends end as `connection_closed`.

### Metrics

Names are in ``MCPMetricNames``.

| Metric | Type | Unit |
|---|---|---|
| `mcp.server.operation.duration`, `mcp.client.operation.duration` | histogram | seconds |
| `mcp.server.session.duration`, `mcp.client.session.duration` | histogram | seconds |
| `mcp.transport.messages` | counter | messages |
| `mcp.transport.message.size` | histogram | bytes |
| `mcp.transport.requests.active` | gauge | requests |

### Trace propagation

On every request and notification it sends, the wrapper injects the current
trace context into `params._meta` with the tracer's propagator (`traceparent`,
`tracestate`, `baggage` for W3C). It splices the keys into the encoded bytes,
so nothing else in the message changes, and context the caller already put in
`_meta` wins. On receipt, context found there becomes the server span's
parent. Turn this off with ``MCPTelemetry/Configuration/propagatesTraceContext``.

Batches are counted and traced, but context is injected into single messages
only.

### Bounded cost

Tool names, prompt names and unknown method names come from the peer. To keep
a hostile or buggy peer from creating unbounded metric series, after
``MCPTelemetry/Configuration/maximumMetricSeries`` (1000) distinct series new
names are reported as `_OTHER`. At most
``MCPTelemetry/Configuration/maximumTrackedRequests`` (4096) requests per
direction are tracked at once; beyond that, requests pass through untraced.
Share one ``MCPTelemetry`` between all transports of a process so these
limits hold process-wide.

### Limits

The server's handlers run in the SDK's own tasks, not inside the wrapper, so
the server span is not the handler's current span: spans a handler starts are
not children of it. The request middleware planned for the official SDK 1.2
(SEP-3371) would allow that.
