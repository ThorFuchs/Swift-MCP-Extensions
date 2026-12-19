// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import Logging
import NIOCore
import NIOSSL

extension HTTPServerBuilder {
    /// HTTP/1.1 over TLS that closes a connection as soon as both sides have sent
    /// their TLS close_notify.
    ///
    /// Use it instead of `.tls(.http1(), tlsConfiguration:)` for MCP servers with
    /// long-lived SSE streams. Hummingbird lets peers half-close their side of a
    /// connection. With that option, NIOSSL (2.38 to 2.39 at least) does not finish
    /// a server-initiated close when the peer answers its close_notify: the socket
    /// stays open until NIOSSL's 5-second shutdown timeout. A graceful shutdown with
    /// open streams then takes 5 seconds or more. This builder closes the socket
    /// once the server has asked to close and the peer's input has ended. Peers
    /// that never answer still fall back to NIOSSL's timeout. Like
    /// ``mcpHTTP1(configuration:)``, it adds an ``MCPConnectionWatcher``.
    ///
    /// - Parameters:
    ///   - tlsConfiguration: The server's TLS configuration.
    ///   - configuration: The HTTP/1.1 channel configuration.
    /// - Returns: A server builder for `Application(server:)`.
    /// - Throws: An error when `tlsConfiguration` cannot make an SSL context.
    public static func mcpTLS(
        tlsConfiguration: TLSConfiguration,
        configuration: HTTP1Channel.Configuration = .init()
    ) throws -> HTTPServerBuilder {
        // Validate the configuration once, up front, as `.tls` does.
        _ = try NIOSSLContext(configuration: tlsConfiguration)
        return HTTPServerBuilder { responder in
            try TLSChannel(
                TLSCloseCompletingChannel(HTTP1Channel(responder: responder, configuration: withWatcher(configuration))),
                tlsConfiguration: tlsConfiguration)
        }
    }
}

/// Wraps the channel inside `TLSChannel` (whose setup has installed NIOSSL by the
/// time this setup runs) with handlers on both sides of NIOSSL.
struct TLSCloseCompletingChannel<Base: ServerChildChannel>: ServerChildChannel {
    typealias Value = Base.Value
    let base: Base

    init(_ base: Base) { self.base = base }

    func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
        let socket = TLSCloseSocketSide()
        do {
            try channel.pipeline.syncOperations.addHandler(socket, position: .first)
            try channel.pipeline.syncOperations.addHandler(TLSCloseCompletion(socket: socket), position: .last)
        } catch {
            channel.close(promise: nil)
            return channel.eventLoop.makeFailedFuture(error)
        }
        return base.setup(channel: channel, logger: logger)
    }

    func handle(value: Value, logger: Logger) async {
        await base.handle(value: value, logger: logger)
    }
}

/// Sits below NIOSSL (next to the socket) and closes the socket there.
final class TLSCloseSocketSide: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = NIOAny
    // Event-loop confined: set in handlerAdded/handlerRemoved, used only on the loop.
    private var context: ChannelHandlerContext?

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func closeSocket() {
        guard let context else { return }
        context.eventLoop.preconditionInEventLoop()
        context.close(mode: .all, promise: nil)
    }
}

/// Sits above NIOSSL: sees the server's close request and the peer's end of input.
final class TLSCloseCompletion: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    // Event-loop confined state of one channel's pipeline.
    private let socket: TLSCloseSocketSide
    private var closeRequested = false
    private var inputEnded = false
    private var completed = false

    init(socket: TLSCloseSocketSide) { self.socket = socket }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        if mode == .all { closeRequested = true }
        context.close(mode: mode, promise: promise)
        completeIfReady()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed { inputEnded = true }
        context.fireUserInboundEventTriggered(event)
        completeIfReady()
    }

    private func completeIfReady() {
        guard closeRequested, inputEnded, !completed else { return }
        completed = true
        socket.closeSocket()
    }
}
