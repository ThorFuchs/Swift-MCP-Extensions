// SPDX-License-Identifier: Apache-2.0
import Foundation
import InMemoryTracing
import MCP
import MCPObservability
import Testing
import Tracing

/// Raw JSON-RPC through a client-role wrapper.
@Suite("Client side")
struct ClientSideTests {
    private func start(_ harness: Harness) async throws -> (ScriptedTransport, ObservedTransport, Task<Void, Never>) {
        let inner = ScriptedTransport()
        let transport = ObservedTransport(wrapping: inner, role: .client, telemetry: harness.telemetry)
        try await transport.connect()
        return (inner, transport, await drain(transport))
    }

    @Test("An outgoing request carries its span's context in params._meta, and nothing else changes")
    func injection() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        let parent = harness.tracer.startSpan("caller")
        try await ServiceContext.withValue(parent.context) {
            try await transport.send(Data(#"{"id":1,"jsonrpc":"2.0","method":"tools/call","params":{"arguments":{"x":1.0},"name":"t"}}"#.utf8))
        }
        parent.end()
        let sent = try #require(await inner.sent.first)
        let text = String(decoding: sent, as: UTF8.self)
        let span = try #require(harness.tracer.activeSpans.first { $0.operationName == "tools/call t" })
        #expect(span.parentSpanID == parent.context.inMemorySpanContext?.spanID)
        #expect(
            text == #"{"id":1,"jsonrpc":"2.0","method":"tools/call","params":{"_meta":{"in-memory-span-id":"\#(span.spanID)","in-memory-trace-id":"\#(span.traceID)"},"arguments":{"x":1.0},"name":"t"}}"#)

        inner.push(#"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#)
        #expect(try await harness.eventually { !harness.spans(named: "tools/call t").isEmpty })
        let finished = try #require(harness.spans(named: "tools/call t").first)
        #expect(finished.kind == .client)
        #expect(harness.timers(MCPMetricNames.clientOperationDuration).count == 1)
        reader.cancel()
    }

    @Test("abandonRequest ends the request as cancelled and still reaches the wrapped transport")
    func abandon() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"r","method":"tools/list"}"#.utf8))
        #expect(await transport.abandonRequest("r"))
        #expect(await inner.abandoned == ["r"])
        let span = try #require(harness.spans(named: "tools/list").first)
        #expect(span.string("error.type") == "cancelled")
        reader.cancel()
    }

    @Test("A server error response fails the client operation")
    func errorResponse() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"p"}}"#.utf8))
        inner.push(#"{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"denied"}}"#)
        #expect(try await harness.eventually { !harness.spans(named: "prompts/get p").isEmpty })
        let span = try #require(harness.spans(named: "prompts/get p").first)
        #expect(span.string("gen_ai.prompt.name") == "p")
        #expect(span.string("error.type") == "-32000")
        #expect(span.status?.code == .error)
        reader.cancel()
    }

    @Test("Disconnect ends open requests and records the session once")
    func disconnect() async throws {
        let harness = Harness()
        let (_, transport, reader) = try await start(harness)
        await transport.didNegotiate(protocolVersion: "2026-07-28")
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#.utf8))
        await transport.disconnect()
        await reader.value
        let span = try #require(harness.spans(named: "ping").first)
        #expect(span.string("error.type") == "connection_closed")
        #expect(span.string("mcp.protocol.version") == "2026-07-28")
        let sessions = harness.timers(MCPMetricNames.clientSessionDuration)
        #expect(sessions.count == 1)
        #expect(sessions.first?.values.count == 1)
        #expect(sessions.first?.dimension("mcp.protocol.version") == "2026-07-28")
    }

    @Test("Outgoing notifications get a client span and carry context")
    func notification() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        let span = try #require(harness.spans(named: "notifications/initialized").first)
        #expect(span.kind == .client)
        let sent = String(decoding: try #require(await inner.sent.first), as: UTF8.self)
        #expect(sent.contains(#""params":{"_meta":{"in-memory-span-id":"\#(span.spanID)""#))
        reader.cancel()
    }
}
