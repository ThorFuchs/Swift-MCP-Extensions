// SPDX-License-Identifier: Apache-2.0
import CoreMetrics
import Foundation
import InMemoryTracing
import Logging
import MCP
import MCPObservability
import MetricsTestKit
import Tracing

/// A transport whose incoming messages the test pushes and whose outgoing messages it reads.
actor ScriptedTransport: Transport {
    nonisolated let logger = Logger(label: "scripted")
    nonisolated let isSessionless: Bool
    private let incoming: AsyncThrowingStream<Data, any Error>
    private let input: AsyncThrowingStream<Data, any Error>.Continuation
    private(set) var sent: [Data] = []
    private(set) var connected = false
    private(set) var abandoned: [ID] = []
    var failSends: (any Error)?

    init(isSessionless: Bool = false) {
        self.isSessionless = isSessionless
        (incoming, input) = AsyncThrowingStream<Data, any Error>.makeStream()
    }

    func connect() async throws { connected = true }
    func disconnect() async { input.finish() }
    func send(_ data: Data, options: TransportSendOptions) async throws {
        if let failSends { throw failSends }
        sent.append(data)
    }
    func receive() async -> AsyncThrowingStream<Data, any Error> { incoming }
    func abandonRequest(_ id: ID) async -> Bool {
        abandoned.append(id)
        return true
    }
    func setFailure(_ error: (any Error)?) { failSends = error }

    nonisolated func push(_ json: String) { input.yield(Data(json.utf8)) }
    nonisolated func end(throwing error: (any Error)? = nil) { input.finish(throwing: error) }
}

struct Harness {
    let tracer = InMemoryTracer()
    let metrics = TestMetrics()
    let telemetry: MCPTelemetry

    init(configure: (inout MCPTelemetry.Configuration) -> Void = { _ in }) {
        var configuration = MCPTelemetry.Configuration(networkTransport: "pipe")
        configure(&configuration)
        configuration.tracer = tracer
        configuration.metricsFactory = metrics
        telemetry = MCPTelemetry(configuration: configuration)
    }

    func timers(_ label: String) -> [TestTimer] { metrics.timers.filter { $0.label == label } }

    func spans(named name: String) -> [FinishedInMemorySpan] {
        tracer.finishedSpans.filter { $0.operationName == name }
    }

    /// Waits until `condition` holds, for up to two seconds.
    func eventually(_ condition: () async -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

extension TestTimer {
    func dimension(_ name: String) -> String? { dimensions.first { $0.0 == name }?.1 }
}

extension FinishedInMemorySpan {
    func string(_ name: String) -> String? {
        guard case .string(let value) = attributes.get(name) else { return nil }
        return value
    }
}

/// Drains the wrapper's receive stream in the background, as `Server` or `Client` would.
func drain(_ transport: ObservedTransport) async -> Task<Void, Never> {
    let stream = await transport.receive()
    return Task { do { for try await _ in stream {} } catch {} }
}

/// A server with `echo` and `fail` tools.
func makeServer() async -> Server {
    let server = Server(name: "com.example/observed", version: "1.0.0")
    let schema: Value = ["type": "object", "properties": ["text": ["type": "string"]]]
    await server.addTool(Tool(name: "echo", description: "Echo", inputSchema: schema)) { arguments, _ in
        .text(arguments["text"]?.stringValue ?? "")
    }
    await server.addTool(Tool(name: "fail", description: "Fails", inputSchema: schema)) { _, _ in
        .error("no")
    }
    return server
}
