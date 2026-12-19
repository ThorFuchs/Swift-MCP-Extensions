# Hosting over TLS

Serve MCP over HTTPS without slow shutdowns.

## Overview

Use ``HummingbirdCore/HTTPServerBuilder/mcpTLS(tlsConfiguration:configuration:)``
instead of `.tls(.http1(), tlsConfiguration:)`:

```swift
let tls = TLSConfiguration.makeServerConfiguration(
    certificateChain: try NIOSSLCertificate.fromPEMFile("cert.pem").map { .certificate($0) },
    privateKey: .privateKey(try NIOSSLPrivateKey(file: "key.pem", format: .pem)))
let app = Application(
    router: router,
    server: try .mcpTLS(tlsConfiguration: tls),
    configuration: .init(address: .hostname("0.0.0.0", port: 8443)),
    services: [MCPEndpointService(endpoint)])
```

### Why

Hummingbird lets peers half-close their side of a connection. With that
option, NIOSSL (2.38 to 2.39 at least) does not finish a server-initiated TLS
close when the peer answers the server's close_notify: the socket stays open
until NIOSSL's 5-second shutdown timeout. MCP servers keep server-sent event
streams open for a long time, so a graceful shutdown with open streams took
5 seconds or more per connection.

The builder closes the socket once the server has asked to close and the
peer's input has ended. With an open TLS stream, shutdown takes about 0.1 s
instead of 5 s; the package's `TLSCloseTests` pin both numbers against a real
TLS peer. Peers that never answer close_notify still fall back to NIOSSL's
timeout.

Like ``HummingbirdCore/HTTPServerBuilder/mcpHTTP1(configuration:)``, the TLS
builder adds an ``MCPConnectionWatcher`` to each connection.
