# Serving both protocol eras

How the endpoint routes requests, keeps sessions and protects itself.

## Overview

MCP has two eras on HTTP. The 2026-07-28 revision is per-request: every
request names its protocol version in the `MCP-Protocol-Version` header and
carries everything the server needs, so any server instance can answer it.
Revisions up to 2025-11-25 open a session with an `initialize` handshake, and
the server keeps state per session.

### Routing

``MCPHTTPEndpoint/MCPHTTPEndpoint/handle(_:)`` looks at each request once:

| Request | Where it goes |
|---|---|
| `MCP-Protocol-Version` names a per-request revision | The shared stateless `Server` |
| `POST` with an `initialize` request and no session | A new session, with a new `Server` from `makeServer` |
| `Mcp-Session-Id` of an open session | That session's transport |
| `DELETE` with `Mcp-Session-Id` | Ends the session |
| Unknown `Mcp-Session-Id` | `404`, so the client starts over |
| No session and not `initialize` | `400` |
| Before ``MCPHTTPEndpoint/MCPHTTPEndpoint/start()`` or after ``MCPHTTPEndpoint/MCPHTTPEndpoint/stop()`` | `503` |

``MCPHTTPEndpoint/MCPHTTPEndpoint/ProtocolEras`` narrows this: ``MCPHTTPEndpoint/MCPHTTPEndpoint/ProtocolEras/statelessOnly``
answers handshake requests with `400`, and
``MCPHTTPEndpoint/MCPHTTPEndpoint/ProtocolEras/handshakeOnly`` hands per-request requests to the
session pipeline, which answers them as the SDK's stateful transport does.

### Servers

`makeServer` returns a configured `Server` that is not started yet. The
endpoint calls it once for the stateless era at
``MCPHTTPEndpoint/MCPHTTPEndpoint/start()`` and once for each handshake
session. Keep shared state (a database, a task manager) outside the closure
and capture it, so every server sees the same data.

### Limits

- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/maximumSessions`` (100): an `initialize`
  beyond it gets `503`. Handshakes that are still starting count, so a burst of
  `initialize` requests cannot overshoot the cap.
- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/sessionIdleTimeout`` (10 minutes): a session
  with no response or stream in flight and no request for this long is closed.
  ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/reapInterval`` (60 seconds) sets how often the
  endpoint looks.
- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/keepAliveInterval`` (15 seconds): server-sent
  event streams send a comment at this interval, so proxies keep them open and
  a client that went away is noticed at the next write.

``MCPHTTPEndpoint/MCPHTTPEndpoint/activity`` reports open sessions and
responses in flight, for metrics or a readiness check.

### Security

- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/originValidator`` is required. A server that
  a browser can reach must refuse foreign origins, or a web page can drive it
  through DNS rebinding. Use `OriginValidator.localhost(port:)` for a local
  server and list your origins for a public one.
- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/additionalValidators`` run after the SDK's
  own validators on both eras. Put a `BearerTokenValidator` here to require
  OAuth access tokens.
- ``MCPHTTPEndpoint/MCPHTTPEndpoint/Configuration/sessionPrincipal`` binds a handshake session
  to the principal that created it, so another user's token cannot use a
  leaked session id.
- The body size limit belongs to the framework adapter; `MCPHummingbird`
  refuses bodies over 4 MiB by default with `413`.

### Shutdown

``MCPHTTPEndpoint/MCPHTTPEndpoint/stop()`` stops the stateless server and every
session's server, which ends their open streams. Later requests get `503`.
