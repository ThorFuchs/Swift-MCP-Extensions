// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import HummingbirdCore
import NIOCore

/// Notices when a client stops sending: its input ends or the connection closes.
///
/// Hummingbird lets clients half-close a connection, so a client that goes away
/// in the middle of a server-sent event stream only ends the connection's input;
/// the channel itself stays open until the server's next write fails. The
/// builders ``HummingbirdCore/HTTPServerBuilder/mcpHTTP1(configuration:)`` and
/// ``HummingbirdCore/HTTPServerBuilder/mcpTLS(tlsConfiguration:configuration:)`` add this handler,
/// and ``Hummingbird/RouterMethods/addMCPEndpoint(_:at:maximumBodyBytes:serverCard:)`` ends
/// the stream as soon as it fires (with an ``MCPConnectionAwareRequestContext``).
public final class MCPConnectionWatcher: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    /// The watcher reads nothing; it passes every event on unchanged.
    public typealias InboundIn = NIOAny
    // Created in handlerAdded on the channel's event loop; completed there.
    private var promise: EventLoopPromise<Void>?

    /// Creates a watcher; add one per connection.
    public init() {}

    /// Completes when the connection's input ends or the connection closes.
    var ended: EventLoopFuture<Void>? { promise?.futureResult }

    /// Prepares the watcher's future on the connection's event loop.
    public func handlerAdded(context: ChannelHandlerContext) {
        promise = context.eventLoop.makePromise()
    }

    /// Completes the watcher's future: the connection is being torn down.
    public func handlerRemoved(context: ChannelHandlerContext) {
        promise?.succeed()
    }

    /// Completes the watcher's future when the client's input ends
    /// (`ChannelEvent.inputClosed`), then passes the event on.
    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed { promise?.succeed() }
        context.fireUserInboundEventTriggered(event)
    }

    /// Completes the watcher's future when the connection closes, then passes
    /// the event on.
    public func channelInactive(context: ChannelHandlerContext) {
        promise?.succeed()
        context.fireChannelInactive()
    }

    /// The future of the watcher on `channel`, or its close future when it has none.
    static func ended(on channel: any Channel) async -> EventLoopFuture<Void> {
        if let watcher = try? await channel.pipeline.handler(type: MCPConnectionWatcher.self).get(),
            let ended = watcher.ended
        {
            return ended
        }
        return channel.closeFuture
    }
}

extension HTTPServerBuilder {
    /// HTTP/1.1 for MCP endpoints: `.http1()` plus an ``MCPConnectionWatcher``, so
    /// server-sent event streams end as soon as their client goes away.
    ///
    /// - Parameter configuration: The HTTP/1.1 channel configuration; its additional
    ///   handlers come after the watcher.
    /// - Returns: A server builder for `Application(server:)`.
    public static func mcpHTTP1(configuration: HTTP1Channel.Configuration = .init()) -> HTTPServerBuilder {
        .http1(configuration: withWatcher(configuration))
    }

    static func withWatcher(_ configuration: HTTP1Channel.Configuration) -> HTTP1Channel.Configuration {
        var configuration = configuration
        let handlers = configuration.additionalChannelHandlers
        configuration.additionalChannelHandlers = { [MCPConnectionWatcher()] + handlers() }
        return configuration
    }
}
