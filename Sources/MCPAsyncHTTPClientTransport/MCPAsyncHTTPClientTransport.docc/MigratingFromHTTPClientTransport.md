# Migrating from HTTPClientTransport

Replace the official transport with this one, setting by setting.

## Overview

Both transports implement the same `Transport` contract and handle the same
protocol revisions, so `Client` code does not change: only the line that creates
the transport.

```swift
// Before
let transport = HTTPClientTransport(endpoint: endpoint, authorizer: authorizer, logger: logger)
// After
let transport = AsyncHTTPClientTransport(
    endpoint: endpoint, configuration: .init(authorizer: authorizer), logger: logger)
```

## Settings

| `HTTPClientTransport` | `AsyncHTTPClientTransport` |
|---|---|
| `endpoint` | `endpoint` |
| `configuration: URLSessionConfiguration` | `httpClient: HTTPClient?`, or ``AsyncHTTPClientTransport/Configuration/connectTimeout`` and ``AsyncHTTPClientTransport/Configuration/readTimeout`` for a transport-created client |
| `maximumMessageLength` | ``AsyncHTTPClientTransport/Configuration/maximumMessageBytes`` |
| `opensStandaloneStream` | ``AsyncHTTPClientTransport/Configuration/opensStandaloneStream`` |
| `sessionIDWaitTimeout` | none: the GET stream opens once `notifications/initialized` is accepted |
| `protocolVersion` | none: `Client` calls ``AsyncHTTPClientTransport/didNegotiate(protocolVersion:)`` |
| `authorizer` | ``AsyncHTTPClientTransport/Configuration/authorizer`` (token requests use ``AsyncHTTPClientTransport/Configuration/authorizationSession``) |
| `requestModifier` | ``AsyncHTTPClientTransport/Configuration/headers`` for headers; no URL or timeout changes |
| `logger` | `logger` |
| — | ``AsyncHTTPClientTransport/Configuration/terminatesSessionOnDisconnect`` (the official transport sends no `DELETE`) |
| — | ``AsyncHTTPClientTransport/Configuration/resumptionAttempts`` |

## Differences in behavior

- **Redirects.** The official transport follows same-origin redirects and drops
  credentials on others. A transport-created client here follows none; a redirect
  reply fails the request with its `3xx` status.
- **Authorization time.** Both transports report the authorizer's time for each
  request, so `Client` timeouts behave the same during a sign-in.
- **Session end.** This transport sends `DELETE` at disconnect on handshake
  revisions.
- **Errors.** Status errors are the same `HTTPStatusError` values. Network failures
  are AsyncHTTPClient's errors (such as `HTTPClientError`) wrapped in
  `MCPError.transportError`, instead of `URLError`.
- **Without `Client`.** When you drive the transport yourself, call
  ``AsyncHTTPClientTransport/didNegotiate(protocolVersion:)`` after the handshake,
  as `Client` does.
