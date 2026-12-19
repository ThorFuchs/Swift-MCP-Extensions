# Protocol behavior

What the transport sends and how it reads replies, at each protocol revision.

## Every revision

- Each message is one `POST` to the endpoint with `Content-Type: application/json`
  and `Accept: application/json, text/event-stream`.
- `MCP-Protocol-Version` is the version in the message's
  `_meta["io.modelcontextprotocol/protocolVersion"]`, else the negotiated version,
  else 2025-11-25 (before negotiation).
- Headers in `TransportSendOptions.headers` (`Mcp-Method`, `Mcp-Name`, `Mcp-Param-*`
  from `Client`) are sent on the message's `POST`.
- Header order, later ones replacing earlier ones of the same name: the transport's
  own, the send options', ``AsyncHTTPClientTransport/Configuration/headers``, the
  authorizer's, then `Mcp-Session-Id`.

### Replies

| Reply | Result |
|---|---|
| `2xx` with `application/json` | The body is delivered as one message. |
| `2xx` with `text/event-stream` | Each `message` event with data is delivered as it arrives, until every request in the message has its response. Comments and events without data (keep-alives, priming events) are skipped. |
| `202` or another `2xx` for a notification or response | Accepted; nothing is delivered. |
| `2xx` with another content type, for a request | The send fails with `MCPError.internalError`. |
| non-`2xx` with a JSON-RPC response in a JSON body, for a request | The body is delivered as the request's response (a 2026-07-28 server reports `-32601` and others this way). |
| other non-`2xx` | The send fails with `MCPError.transportError` wrapping `HTTPStatusError` (status and headers). |

A JSON body, an SSE line or an SSE event larger than
``AsyncHTTPClientTransport/Configuration/maximumMessageBytes`` fails the send
with `MCPError.internalError`.

A send for a request returns once its response was delivered or the request failed;
`Client` sends from a task of its own, so requests run concurrently.

## 2026-07-28

There is no session and no GET stream. Closing a request's `POST` is how the server
learns of a cancellation, so ``AsyncHTTPClientTransport/abandonRequest(_:)`` closes
it and returns `true`, and `Client` sends no `notifications/cancelled`. A request
abandoned before its `POST` started is not sent at all: its send throws
`CancellationError`.

A response stream that ends before the response fails the send with
`MCPError.internalError`; this revision has no resumption.

## Handshake revisions (2025-11-25 and earlier)

- **Session.** The `Mcp-Session-Id` of the `initialize` reply is sent on every later
  request. A `404` for a request that carried the current session ends it: the
  send fails with an `HTTPStatusError` whose `isSessionExpired` is `true`, and a new
  transport and client must connect again.
- **GET stream.** Once the server accepted `notifications/initialized`, a `GET` with
  `Accept: text/event-stream` receives server-initiated requests and notifications.
  When it ends or fails, it reopens with `Last-Event-ID` after the server's `retry`
  interval (1 s by default), doubling per consecutive failure up to 30 s. A `405`,
  another `4xx`, or a `2xx` that is not an event stream stops it for the connection.
  Turn it off with ``AsyncHTTPClientTransport/Configuration/opensStandaloneStream``.
- **Resumption.** A request's response stream that ends before the response, after
  the server gave its events IDs, is resumed with a `GET` carrying `Last-Event-ID`, up
  to ``AsyncHTTPClientTransport/Configuration/resumptionAttempts`` times.
- **Cancellation.** ``AsyncHTTPClientTransport/abandonRequest(_:)`` returns `false`:
  `Client` sends `notifications/cancelled`, and the transport then stops reading
  that request's stream.
- **End.** ``AsyncHTTPClientTransport/disconnect()`` sends `DELETE` with the session
  (waiting at most two seconds; a failure is logged and ignored) unless
  ``AsyncHTTPClientTransport/Configuration/terminatesSessionOnDisconnect`` is off.

Negotiating 2026-07-28 after a handshake drops the session and the GET stream.

## Disconnect

``AsyncHTTPClientTransport/disconnect()`` cancels every request in flight and the GET
stream, finishes the stream ``AsyncHTTPClientTransport/receive()`` returns, and
shuts down a transport-created HTTP client. Later calls to
``AsyncHTTPClientTransport/connect()`` and
``AsyncHTTPClientTransport/send(_:options:)`` throw `MCPError.connectionClosed`.

## Not covered

- A JSON-RPC batch (`Client.withBatch`) is posted as one message and its replies are
  delivered, but ``AsyncHTTPClientTransport/abandonRequest(_:)`` cannot close a single
  request of a batch: the batch's `POST` runs until every request is answered.
- There is no `requestModifier`: headers come from
  ``AsyncHTTPClientTransport/Configuration/headers``, and the request always goes to
  the endpoint.
