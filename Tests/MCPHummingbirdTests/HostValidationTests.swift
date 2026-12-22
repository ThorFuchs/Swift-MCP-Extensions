import Foundation
import MCP
import MCPHTTPEndpoint
import NIOCore
import NIOPosix
import Testing

@testable import MCPHummingbird

/// Collects everything the peer sends until it closes the connection.
private final class Collector: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let promise: EventLoopPromise<String>
    var received = ""
    init(promise: EventLoopPromise<String>) { self.promise = promise }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        received += String(buffer: unwrapInboundIn(data))
    }
    func channelInactive(context: ChannelHandlerContext) { promise.succeed(received) }
}

@Suite("Host validation through Hummingbird")
struct HostValidationTests {
    /// Sends one raw HTTP/1.1 request, so the `Host` header is exactly the one given.
    private func statusLine(host: String, port: Int) async throws -> String {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"x","version":"1"}}}"#
        let group = MultiThreadedEventLoopGroup.singleton
        let promise = group.next().makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Collector(promise: promise))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()
        let request = [
            "POST /mcp HTTP/1.1", "Host: \(host)", "Content-Type: application/json",
            "Accept: application/json, text/event-stream", "Content-Length: \(body.utf8.count)",
            "Connection: close", "", body,
        ].joined(separator: "\r\n")
        try await channel.writeAndFlush(ByteBuffer(string: request))
        let response = try await promise.futureResult.get()
        return response.components(separatedBy: "\r\n").first ?? ""
    }

    @Test("The endpoint sees the Host header and refuses a foreign one")
    func foreignHost() async throws {
        let app = try await RunningApp.start()
        let allowed = try await statusLine(host: "localhost:\(app.port)", port: app.port)
        let foreign = try await statusLine(host: "evil.example", port: app.port)
        #expect(allowed.contains(" 200 "))
        #expect(foreign.contains(" 421 "))
        try await app.shutdown()
    }
}
