// SPDX-License-Identifier: Apache-2.0
import Hummingbird
import NIOCore

/// A request context that knows its connection, so an MCP endpoint can end a
/// server-sent event stream as soon as the client goes away.
///
/// With any other context the endpoint notices a closed connection only when its
/// next write fails, at the latest after one SSE keep-alive interval
/// (``MCPHTTPEndpoint/Configuration/keepAliveInterval``).
public protocol MCPConnectionAwareRequestContext: RequestContext {
    /// The connection the request arrived on.
    var channel: any Channel { get }
}

/// The default request context for an MCP server: `BasicRequestContext` plus the
/// connection (``MCPConnectionAwareRequestContext``).
///
/// ```swift
/// let router = Router(context: MCPRequestContext.self)
/// router.addMCPEndpoint(endpoint)
/// ```
public struct MCPRequestContext: MCPConnectionAwareRequestContext {
    /// The core context.
    public var coreContext: CoreRequestContextStorage
    /// The connection the request arrived on.
    public let channel: any Channel

    /// Creates the context for a request.
    ///
    /// - Parameter source: The source Hummingbird creates for each request.
    public init(source: ApplicationRequestContextSource) {
        self.coreContext = .init(source: source)
        self.channel = source.channel
    }
}
