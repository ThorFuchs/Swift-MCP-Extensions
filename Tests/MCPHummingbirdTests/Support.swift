// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import MCP
import MCPHTTPEndpoint
import MCPHummingbird
import NIOCore
import ServiceLifecycle
import Synchronization

/// A server with one tool, `echo`.
func makeEchoServer() async -> MCP.Server {
    let server = MCP.Server(name: "com.example/echo", version: "1.0.0")
    let echo = Tool(
        name: "echo", description: "Returns its input",
        inputSchema: ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]])
    await server.addTool(echo) { arguments, _ in
        .text(arguments["text"]?.stringValue ?? "")
    }
    return server
}

func texts(_ content: [ContentBlock]) -> [String] {
    content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }
}

/// A Hummingbird application serving an endpoint on 127.0.0.1 and an OS-chosen port.
final class RunningApp: Sendable {
    let endpoint: MCPHTTPEndpoint
    let port: Int
    let tls: Bool
    private let group: ServiceGroup
    private let task: Task<Void, any Error>

    var url: URL { URL(string: "\(tls ? "https" : "http")://127.0.0.1:\(port)/mcp")! }

    private init(endpoint: MCPHTTPEndpoint, port: Int, tls: Bool, group: ServiceGroup, task: Task<Void, any Error>) {
        self.endpoint = endpoint
        self.port = port
        self.tls = tls
        self.group = group
        self.task = task
    }

    static func start(
        server: HTTPServerBuilder = .mcpHTTP1(), tls: Bool = false,
        serverCard: ServerCardResponder? = nil,
        configure: (inout MCPHTTPEndpoint.Configuration) -> Void = { _ in }
    ) async throws -> RunningApp {
        var configuration = MCPHTTPEndpoint.Configuration(originValidator: .localhost())
        configure(&configuration)
        let endpoint = MCPHTTPEndpoint(configuration: configuration) { await makeEchoServer() }
        let router = Router(context: MCPRequestContext.self)
        router.addMCPEndpoint(endpoint, serverCard: serverCard)
        let (ports, continuation) = AsyncStream<Int>.makeStream()
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let app = Application(
            router: router, server: server,
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            services: [MCPEndpointService(endpoint)],
            onServerRunning: { channel in
                continuation.yield(channel.localAddress?.port ?? 0)
                continuation.finish()
            },
            logger: logger)
        let group = ServiceGroup(services: [app], gracefulShutdownSignals: [], logger: logger)
        let task = Task { try await group.run() }
        var iterator = ports.makeAsyncIterator()
        guard let port = await iterator.next(), port > 0 else { throw CancellationError() }
        // The endpoint starts in its own service; wait until it answers.
        for _ in 0..<200 {
            if await endpoint.handle(MCP.HTTPRequest(method: "GET")).statusCode != 503 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return RunningApp(endpoint: endpoint, port: port, tls: tls, group: group, task: task)
    }

    /// Triggers graceful shutdown and returns how long the application took to exit.
    @discardableResult
    func shutdown() async throws -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        await group.triggerGracefulShutdown()
        try await task.value
        return clock.now - start
    }
}
