// SPDX-License-Identifier: Apache-2.0
import Foundation
import InMemoryTracing
import MCP
import MCPObservability
import Testing
import Tracing

/// The official `Client` and `Server` over `InMemoryTransport`, each side wrapped.
@Suite("Client and server end to end")
struct EndToEndTests {
    static let modes: [Client.ProtocolMode] = [.handshake, .automatic]

    private func connect(_ harness: Harness, mode: Client.ProtocolMode) async throws -> (Client, Server, ObservedTransport, ObservedTransport) {
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        let serverTransport = ObservedTransport(wrapping: serverSide, role: .server, telemetry: harness.telemetry)
        let clientTransport = ObservedTransport(wrapping: clientSide, role: .client, telemetry: harness.telemetry)
        let server = await makeServer()
        try await server.start(transport: serverTransport)
        var configuration = Client.Configuration()
        configuration.protocolMode = mode
        let client = Client(name: "observed-client", version: "1.0.0", configuration: configuration)
        _ = try await client.connect(transport: clientTransport)
        return (client, server, clientTransport, serverTransport)
    }

    @Test("A tool call gives a client span, a server span under it, and both durations", arguments: modes)
    func toolCall(mode: Client.ProtocolMode) async throws {
        let harness = Harness()
        let (client, server, _, _) = try await connect(harness, mode: mode)
        let result = try await client.callTool(name: "echo", arguments: ["text": "hi"])
        #expect(result.isError != true)

        #expect(try await harness.eventually { harness.spans(named: "tools/call echo").count == 2 })
        let spans = harness.spans(named: "tools/call echo")
        let clientSpan = try #require(spans.first { $0.kind == .client })
        let serverSpan = try #require(spans.first { $0.kind == .server })
        #expect(serverSpan.traceID == clientSpan.traceID)
        #expect(serverSpan.parentSpanID == clientSpan.spanID)
        for span in [clientSpan, serverSpan] {
            #expect(span.string("mcp.method.name") == "tools/call")
            #expect(span.string("gen_ai.tool.name") == "echo")
            #expect(span.string("gen_ai.operation.name") == "execute_tool")
            #expect(span.string("network.transport") == "pipe")
            #expect(span.string("jsonrpc.request.id") != nil)
            #expect(span.string("mcp.protocol.version") != nil)
            #expect(span.string("error.type") == nil)
            #expect(span.status == nil)
        }
        #expect(clientSpan.string("jsonrpc.request.id") == serverSpan.string("jsonrpc.request.id"))

        for label in [MCPMetricNames.serverOperationDuration, MCPMetricNames.clientOperationDuration] {
            let timer = try #require(harness.timers(label).first { $0.dimension("gen_ai.tool.name") == "echo" })
            #expect(timer.values.count == 1)
            #expect(timer.dimension("mcp.method.name") == "tools/call")
            #expect(timer.dimension("error.type") == nil)
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("A tool result with isError reports error.type _OTHER", arguments: modes)
    func toolError(mode: Client.ProtocolMode) async throws {
        let harness = Harness()
        let (client, server, _, _) = try await connect(harness, mode: mode)
        let result = try await client.callTool(name: "fail")
        #expect(result.isError == true)
        #expect(try await harness.eventually { harness.spans(named: "tools/call fail").count == 2 })
        for span in harness.spans(named: "tools/call fail") {
            #expect(span.string("error.type") == "_OTHER")
            #expect(span.status?.code == .error)
        }
        let timer = try #require(harness.timers(MCPMetricNames.serverOperationDuration).first { $0.dimension("gen_ai.tool.name") == "fail" })
        #expect(timer.dimension("error.type") == "_OTHER")
        await client.disconnect()
        await server.stop()
    }

    @Test("The client's session duration is recorded with the negotiated version", arguments: modes)
    func clientSession(mode: Client.ProtocolMode) async throws {
        let harness = Harness()
        let (client, server, _, _) = try await connect(harness, mode: mode)
        _ = try await client.listTools()
        await client.disconnect()
        #expect(try await harness.eventually { !harness.timers(MCPMetricNames.clientSessionDuration).isEmpty })
        let session = try #require(harness.timers(MCPMetricNames.clientSessionDuration).first)
        #expect(session.values.count == 1)
        #expect(session.dimension("mcp.protocol.version") != nil)
        #expect(!harness.spans(named: "tools/list").isEmpty)
        await server.stop()
    }

    @Test("The wrapped messages arrive unchanged apart from trace context in _meta")
    func messagesUnchanged() async throws {
        let harness = Harness { $0.propagatesTraceContext = false }
        let (client, server, _, _) = try await connect(harness, mode: .handshake)
        let result = try await client.callTool(name: "echo", arguments: ["text": "1.0 é \u{1F600}"])
        guard case .text(let text, _, _) = try #require(result.content.first) else {
            Issue.record("expected text")
            return
        }
        #expect(text == "1.0 é \u{1F600}")
        // No propagation: no injection, so no extraction either.
        #expect(harness.tracer.performedContextInjections.isEmpty)
        await client.disconnect()
        await server.stop()
    }
}
