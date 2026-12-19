// SPDX-License-Identifier: Apache-2.0
import Foundation
import Logging
import MCP
import MCPServiceLifecycle
import ServiceLifecycle
import Synchronization

let quietLogger: Logger = {
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    return logger
}()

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

/// A group with no signal handlers, for tests.
func makeGroup(_ services: [ServiceGroupConfiguration.ServiceConfiguration]) -> ServiceGroup {
    var configuration = ServiceGroupConfiguration(services: services, logger: quietLogger)
    configuration.gracefulShutdownSignals = []
    configuration.cancellationSignals = []
    return ServiceGroup(configuration: configuration)
}

/// An ordered record of what services did.
final class EventLog: Sendable {
    private let events = Mutex<[String]>([])
    func append(_ event: String) { events.withLock { $0.append(event) } }
    var all: [String] { events.withLock { $0 } }
}

/// A service that stands in for a resource MCP handlers use: it runs until
/// graceful shutdown and records, when it stops, what the MCP service's state was.
struct DependencyService: Service {
    let name: String
    let log: EventLog
    let observed: MCPReadiness?

    func run() async throws {
        log.append("\(name) started")
        try? await gracefulShutdown()
        log.append("\(name) stopping, mcp \(observed?.state.description ?? "-")")
    }
}

struct TransportFailure: Error, Hashable {}

/// A transport whose `connect()` throws.
actor FailingTransport: Transport {
    nonisolated let logger = quietLogger
    func connect() async throws { throw TransportFailure() }
    func disconnect() async {}
    func send(_ data: Data, options: TransportSendOptions) async throws {}
    func receive() async -> AsyncThrowingStream<Data, any Error> { AsyncThrowingStream { $0.finish() } }
}

/// A transport whose `connect()` waits until `disconnect()`, then throws, like a
/// listener that never binds.
actor StuckConnectTransport: Transport {
    nonisolated let logger = quietLogger
    private var waiter: CheckedContinuation<Void, any Error>?
    private var disconnected = false
    private(set) var connectCalls = 0
    private let connecting: AsyncStream<Void>.Continuation
    nonisolated let connectingStream: AsyncStream<Void>

    init() {
        (connectingStream, connecting) = AsyncStream<Void>.makeStream()
    }

    func connect() async throws {
        connectCalls += 1
        connecting.yield()
        if disconnected { throw MCPError.connectionClosed }
        try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func disconnect() async {
        disconnected = true
        waiter?.resume(throwing: MCPError.connectionClosed)
        waiter = nil
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {}
    func receive() async -> AsyncThrowingStream<Data, any Error> { AsyncThrowingStream { $0.finish() } }
}

/// Polls `condition` every 10 ms for up to 5 s.
func eventually(_ condition: @Sendable () async -> Bool) async throws -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
