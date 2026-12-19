# Authorization

Authorize requests with the official SDK's OAuth support, or with your own headers.

## OAuth

Pass any `HTTPClientAuthorizer` from the official SDK, such as `OAuthAuthorizer`:

```swift
let configuration = OAuthConfiguration.clientCredentials(
    authentication: .clientSecretBasic(clientID: "reporting-service", clientSecret: secret))
let transport = AsyncHTTPClientTransport(
    endpoint: URL(string: "https://example.com/mcp")!,
    configuration: .init(authorizer: OAuthAuthorizer(configuration: configuration)))
```

Every `OAuthConfiguration` the official SDK offers works here (authorization code
with PKCE, client credentials, `private_key_jwt`, DPoP, enterprise-managed), since
the transport only calls the `HTTPClientAuthorizer` protocol.

For each request the transport:

1. checks the endpoint: `https`, or `http` on `localhost`, `127.0.0.1` or `::1`, and
   no fragment. Otherwise the request fails with `MCPError.transportError` wrapping an
   `OAuthAuthorizationError` (`insecureEndpoint` or `invalidResourceURI`), before the
   authorizer runs;
2. calls `prepare(for:session:)`, where the authorizer renews a token that is about
   to expire;
3. adds the headers of `authorizationHeaders(for:method:)`, after
   ``AsyncHTTPClientTransport/Configuration/headers``;
4. passes every response's headers to `didReceiveResponse(headers:for:)`, which
   records DPoP nonces;
5. on `401` or `403`, calls `handleChallenge(_:session:)` and sends the request again
   when it says so. Retries stop at the authorizer's `maximumAuthorizationAttempts`;
   a DPoP nonce retry is not counted and happens once. A challenge that is not
   retried fails the request with `MCPError.transportError` wrapping an
   `HTTPStatusError` with the status and headers.

The `DELETE` that ends a session carries the authorizer's headers too.

### Time spent authorizing

The transport records how long the authorizer works for each request and reports
it through ``AsyncHTTPClientTransport/authorizationEnd(of:)`` and
``AsyncHTTPClientTransport/authorizationDuration(of:since:)``, as the official
transport does. `Client` leaves that time out of `connectTimeout`, `requestTimeout`
and `RequestHandle.value(timeout:)`, so an interactive sign-in inside
`handleChallenge(_:session:)` does not time the request out.

### The authorizer's own requests

Discovery, registration and token requests are the authorizer's, not MCP traffic.
`OAuthAuthorizer` sends them with the `URLSession` you pass as
``AsyncHTTPClientTransport/Configuration/authorizationSession`` (`.shared` by
default). Only requests to the MCP endpoint go through AsyncHTTPClient.

## Static credentials

For an API key or a token you manage yourself, return it from
``AsyncHTTPClientTransport/Configuration/headers``. The closure runs before every
request and may be `async` and throw; its error fails the request.

```swift
let transport = AsyncHTTPClientTransport(
    endpoint: endpoint,
    configuration: .init(headers: { ["Authorization": "Bearer \(try await tokens.current())"] }))
```

Unlike the authorizer's headers, these go to any endpoint you configure, `http`
included. Keep the endpoint on `https` when they carry a secret.
