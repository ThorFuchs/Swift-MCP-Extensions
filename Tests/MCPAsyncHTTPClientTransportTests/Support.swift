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

/// A server with the tools `echo` and `wait` (sleeps three seconds).
func makeServer() async -> MCP.Server {
    let server = MCP.Server(name: "com.example/echo", version: "1.0.0")
    let echo = Tool(
        name: "echo", description: "Returns its input",
        inputSchema: ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]])
    await server.addTool(echo) { arguments, _ in
        .text(arguments["text"]?.stringValue ?? "")
    }
    let wait = Tool(name: "wait", description: "Waits three seconds", inputSchema: ["type": "object"])
    await server.addTool(wait) { _, _ in
        try await Task.sleep(for: .seconds(3))
        return .text("done")
    }
    return server
}

func texts(_ content: [ContentBlock]) -> [String] {
    content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }
}

/// Runs a Hummingbird application on 127.0.0.1 and an OS-chosen port.
final class RunningServer: Sendable {
    let port: Int
    private let group: ServiceGroup
    private let task: Task<Void, any Error>

    var url: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }

    private init(port: Int, group: ServiceGroup, task: Task<Void, any Error>) {
        self.port = port
        self.group = group
        self.task = task
    }

    static func start<Responder: HTTPResponder>(
        _ responder: Responder, server: HTTPServerBuilder = .http1(), services: [any Service] = []
    ) async throws -> RunningServer where Responder.Context: InitializableFromSource<ApplicationRequestContextSource> {
        let (ports, continuation) = AsyncStream<Int>.makeStream()
        var logger = Logger(label: "test")
        logger.logLevel = .critical
        let app = Application(
            responder: responder, server: server,
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            services: services,
            onServerRunning: { channel in
                continuation.yield(channel.localAddress?.port ?? 0)
                continuation.finish()
            },
            logger: logger)
        let group = ServiceGroup(services: [app], gracefulShutdownSignals: [], logger: logger)
        let task = Task { try await group.run() }
        var iterator = ports.makeAsyncIterator()
        guard let port = await iterator.next(), port > 0 else { throw CancellationError() }
        return RunningServer(port: port, group: group, task: task)
    }

    func shutdown() async throws {
        await group.triggerGracefulShutdown()
        try await task.value
    }
}

/// An official MCP server behind `MCPHTTPEndpoint` and Hummingbird.
struct EndpointServer {
    let endpoint: MCPHTTPEndpoint
    let running: RunningServer
    var url: URL { running.url }

    static func start(configure: (inout MCPHTTPEndpoint.Configuration) -> Void = { _ in }) async throws -> EndpointServer {
        var configuration = MCPHTTPEndpoint.Configuration(originValidator: .localhost())
        configure(&configuration)
        let endpoint = MCPHTTPEndpoint(configuration: configuration) { await makeServer() }
        let router = Router(context: MCPRequestContext.self)
        router.addMCPEndpoint(endpoint)
        let running = try await RunningServer.start(
            router.buildResponder(), server: .mcpHTTP1(), services: [MCPEndpointService(endpoint)])
        for _ in 0..<200 {
            if await endpoint.handle(MCP.HTTPRequest(method: "GET")).statusCode != 503 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return EndpointServer(endpoint: endpoint, running: running)
    }

    /// Waits until `condition` holds for the endpoint's activity, for at most five seconds.
    func waitFor(_ condition: (MCPHTTPEndpoint.Activity) -> Bool) async throws -> MCPHTTPEndpoint.Activity {
        var activity = await endpoint.activity
        for _ in 0..<250 where !condition(activity) {
            try await Task.sleep(for: .milliseconds(20))
            activity = await endpoint.activity
        }
        return activity
    }
}

/// One request a scripted server received.
struct Recorded: Sendable {
    var method: String
    var headers: [String: String]
    var body: String
}

/// The requests a scripted server received.
final class RequestLog: Sendable {
    private let entries = Mutex<[Recorded]>([])
    var all: [Recorded] { entries.withLock { $0 } }
    func append(_ recorded: Recorded) -> Int {
        entries.withLock { entries in
            entries.append(recorded)
            return entries.count - 1
        }
    }
}

/// A scripted server: each request is recorded and answered by `answer` with the
/// request and its index.
struct ScriptedServer {
    let running: RunningServer
    let log: RequestLog
    var url: URL { running.url }
    var requests: [Recorded] { log.all }

    static func start(answer: @escaping @Sendable (Recorded, Int) async throws -> Response) async throws -> ScriptedServer {
        let log = RequestLog()
        let router = Router()
        let handler: @Sendable (Request, BasicRequestContext) async throws -> Response = { request, _ in
            let body = try await request.body.collect(upTo: 1 << 20)
            var headers: [String: String] = [:]
            for field in request.headers { headers[field.name.canonicalName.lowercased()] = field.value }
            let recorded = Recorded(method: request.method.rawValue, headers: headers, body: String(buffer: body))
            return try await answer(recorded, log.append(recorded))
        }
        router.post("/mcp", use: handler)
        router.get("/mcp", use: handler)
        router.delete("/mcp", use: handler)
        return ScriptedServer(running: try await RunningServer.start(router.buildResponder()), log: log)
    }

    func shutdown() async throws { try await running.shutdown() }
}

func json(_ text: String, status: HTTPResponse.Status = .ok, headers: HTTPFields = [:]) -> Response {
    var fields = headers
    fields[.contentType] = "application/json"
    return Response(status: status, headers: fields, body: .init(byteBuffer: ByteBuffer(string: text)))
}

func eventStream(_ text: String, headers: HTTPFields = [:]) -> Response {
    var fields = headers
    fields[.contentType] = "text/event-stream"
    return Response(status: .ok, headers: fields, body: .init(byteBuffer: ByteBuffer(string: text)))
}

extension Data {
    var text: String { String(decoding: self, as: UTF8.self) }
}

/// Response bodies that stay open until the test ends them. A body made after
/// ``finishAll()`` (a request that reached the server late) ends at once, so the
/// server's graceful shutdown never waits for it.
final class OpenStreams: Sendable {
    private let state = Mutex<(finished: Bool, continuations: [AsyncStream<ByteBuffer>.Continuation])>((false, []))

    func make() -> AsyncStream<ByteBuffer> {
        let (stream, continuation) = AsyncStream<ByteBuffer>.makeStream()
        let finished = state.withLock { state in
            if !state.finished { state.continuations.append(continuation) }
            return state.finished
        }
        if finished { continuation.finish() }
        return stream
    }

    func finishAll() {
        let continuations = state.withLock { state in
            state.finished = true
            defer { state.continuations = [] }
            return state.continuations
        }
        for continuation in continuations { continuation.finish() }
    }
}
