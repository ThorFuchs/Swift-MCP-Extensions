// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import MCP
import MCPHTTPEndpoint
import HTTPTypes
import NIOCore
import ServiceLifecycle

extension RouterMethods {
    /// Serves an MCP endpoint at `path`: `POST`, `GET` and `DELETE` go to
    /// `endpoint`, with server-sent events streamed as they arrive.
    ///
    /// ```swift
    /// let endpoint = MCPHTTPEndpoint(
    ///     configuration: .init(originValidator: .localhost(port: 8080)),
    ///     makeServer: { await makeServer() })
    /// let router = Router(context: MCPRequestContext.self)
    /// router.addMCPEndpoint(endpoint)
    /// let app = Application(
    ///     router: router, server: .mcpHTTP1(),
    ///     configuration: .init(address: .hostname("127.0.0.1", port: 8080)),
    ///     services: [MCPEndpointService(endpoint)])
    /// try await app.runService()
    /// ```
    ///
    /// Add ``MCPEndpointService`` to the application's services so the endpoint
    /// starts with it and its sessions stop on graceful shutdown. Use
    /// ``MCPRequestContext`` (or another ``MCPConnectionAwareRequestContext``) and
    /// ``HummingbirdCore/HTTPServerBuilder/mcpHTTP1(configuration:)`` or
    /// ``HummingbirdCore/HTTPServerBuilder/mcpTLS(tlsConfiguration:configuration:)``, so a stream
    /// ends as soon as its client goes away.
    ///
    /// - Parameters:
    ///   - endpoint: The endpoint that routes the requests.
    ///   - path: The path, default `/mcp`.
    ///   - maximumBodyBytes: The largest request body; larger requests get 413.
    ///     Default 4 MiB.
    ///   - serverCard: Answers `<path>/server-card` (SEP-2127) when given.
    /// - Returns: The router, for chaining.
    @discardableResult
    public func addMCPEndpoint(
        _ endpoint: MCPHTTPEndpoint,
        at path: RouterPath = "/mcp",
        maximumBodyBytes: Int = 4 << 20,
        serverCard: ServerCardResponder? = nil
    ) -> Self {
        let handler: @Sendable (Request, Context) async throws -> Response = { request, context in
            guard let converted = try await MCPHummingbirdBridge.request(request, maximumBodyBytes: maximumBodyBytes)
            else {
                return MCPHummingbirdBridge.response(
                    .error(statusCode: 413, .invalidRequest("Request body too large")))
            }
            var closeFuture: EventLoopFuture<Void>?
            if let channel = (context as? any MCPConnectionAwareRequestContext)?.channel {
                closeFuture = await MCPConnectionWatcher.ended(on: channel)
            }
            return MCPHummingbirdBridge.response(await endpoint.handle(converted), endingWhen: closeFuture)
        }
        for method in [HTTPRequest.Method.post, .get, .delete] {
            on(path, method: method, use: handler)
        }
        if let serverCard {
            let cardHandler: @Sendable (Request, Context) async throws -> Response = { request, _ in
                let converted = MCPHummingbirdBridge.request(request, body: nil)
                let response =
                    serverCard.response(to: converted)
                    ?? .error(statusCode: 404, .invalidRequest("Not Found"))
                return MCPHummingbirdBridge.response(response)
            }
            let cardPath = RouterPath("\(path)/server-card")
            for method in [HTTPRequest.Method.get, .head, .options] {
                on(cardPath, method: method, use: cardHandler)
            }
        }
        return self
    }
}

/// Converts between Hummingbird's and the MCP SDK's request and response types.
enum MCPHummingbirdBridge {
    /// The MCP request for a Hummingbird request, its body collected up to
    /// `maximumBodyBytes`.
    ///
    /// - Parameters:
    ///   - request: The Hummingbird request.
    ///   - maximumBodyBytes: The largest body accepted.
    /// - Returns: The request, or `nil` when the body is larger than allowed.
    /// - Throws: An error reading the body.
    static func request(_ request: Request, maximumBodyBytes: Int) async throws -> MCP.HTTPRequest? {
        let body: ByteBuffer
        do {
            body = try await request.body.collect(upTo: maximumBodyBytes)
        } catch is NIOTooManyBytesError {
            return nil
        }
        return self.request(request, body: body.readableBytes > 0 ? Data(buffer: body) : nil)
    }

    /// The MCP request for a Hummingbird request with an already collected body.
    ///
    /// The header field lines are passed as received, so the SDK can refuse a
    /// repeated MCP header.
    ///
    /// - Parameters:
    ///   - request: The Hummingbird request.
    ///   - body: The request body.
    /// - Returns: The MCP request.
    static func request(_ request: Request, body: Data?) -> MCP.HTTPRequest {
        var fields = request.headers.map { (name: $0.name.rawName, value: $0.value) }
        // Swift HTTP Types carry `Host` as the request's authority, not as a header field.
        // Without it, the SDK's `OriginValidator` would skip the host check.
        if let authority = request.head.authority, request.headers[.init("Host")!] == nil {
            fields.append((name: "Host", value: authority))
        }
        return MCP.HTTPRequest(
            method: request.method.rawValue, headerFields: fields, body: body, path: request.uri.path)
    }

    /// The Hummingbird response for an MCP response; a stream body is written as
    /// its events arrive and cancelled when the client goes away.
    ///
    /// - Parameters:
    ///   - response: The MCP response.
    ///   - closeFuture: Completes when the client goes away; a stream body then
    ///     ends at once instead of at its next write.
    /// - Returns: The Hummingbird response.
    static func response(_ response: MCP.HTTPResponse, endingWhen closeFuture: EventLoopFuture<Void>? = nil)
        -> Response
    {
        var headers = HTTPFields()
        for (name, value) in response.headers {
            guard let fieldName = HTTPField.Name(name) else { continue }
            headers.append(HTTPField(name: fieldName, value: value))
        }
        let status = HTTPResponse.Status(code: response.statusCode)
        switch response.body {
        case .empty:
            return Response(status: status, headers: headers)
        case .data(let data):
            return Response(status: status, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(bytes: data)))
        case .stream(let original):
            let (events, stop) = stoppable(original, endingWhen: closeFuture)
            // Each chunk is written and flushed before the next is read, so a slow
            // client slows the stream instead of filling buffers. The stream ends
            // when the client goes away (a failed write, or `closeFuture`), and when
            // the server shuts down gracefully, so the server need not wait for it.
            let body = ResponseBody { writer in
                try await withGracefulShutdownHandler {
                    for try await chunk in events {
                        try await writer.write(ByteBuffer(bytes: chunk))
                    }
                } onGracefulShutdown: {
                    stop()
                }
                try await writer.finish(nil)
            }
            return Response(status: status, headers: headers, body: body)
        }
    }

    /// Forwards `events` until they end, `closeFuture` completes or `stop` is
    /// called; then cancels the iteration of `events`, which ends the SDK's stream.
    static func stoppable(
        _ events: AsyncThrowingStream<Data, any Error>, endingWhen closeFuture: EventLoopFuture<Void>?
    ) -> (AsyncThrowingStream<Data, any Error>, stop: @Sendable () -> Void) {
        let (forwarded, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        let stop: @Sendable () -> Void = {
            forwarding.cancel()
            continuation.finish()
        }
        closeFuture?.whenComplete { _ in stop() }
        return (forwarded, stop)
    }
}
