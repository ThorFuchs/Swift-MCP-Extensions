// SPDX-License-Identifier: Apache-2.0
import Foundation
import InMemoryTracing
import MCP
import MCPObservability
import Testing
import Tracing

/// Raw JSON-RPC through a server-role wrapper.
@Suite("Server side")
struct ServerSideTests {
    private func start(_ harness: Harness, sessionless: Bool = false) async throws -> (ScriptedTransport, ObservedTransport, Task<Void, Never>) {
        let inner = ScriptedTransport(isSessionless: sessionless)
        let transport = ObservedTransport(wrapping: inner, role: .server, telemetry: harness.telemetry, sessionID: "s-1")
        try await transport.connect()
        return (inner, transport, await drain(transport))
    }

    @Test("A JSON-RPC error fails the operation unless the caller sent a bad request")
    func errorCodes() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"boom"}}"#)
        inner.push(#"{"jsonrpc":"2.0","id":2,"method":"nope/missing"}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 2 })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"internal"}}"#.utf8))
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"not found"}}"#.utf8))

        let failed = try #require(harness.spans(named: "tools/call boom").first)
        #expect(failed.kind == .server)
        #expect(failed.string("error.type") == "-32603")
        #expect(failed.string("rpc.status_code") == "-32603")
        #expect(failed.status == SpanStatus(code: .error, message: "internal"))
        #expect(failed.string("mcp.session.id") == "s-1")

        let unknown = try #require(harness.spans(named: "nope/missing").first)
        #expect(unknown.string("error.type") == nil)
        #expect(unknown.string("rpc.status_code") == "-32601")
        #expect(unknown.status == nil)

        let timers = harness.timers(MCPMetricNames.serverOperationDuration)
        #expect(timers.contains { $0.dimension("error.type") == "-32603" && $0.dimension("gen_ai.tool.name") == "boom" })
        #expect(timers.contains { $0.dimension("rpc.status_code") == "-32601" && $0.dimension("error.type") == nil })
        reader.cancel()
    }

    @Test("Trace context in params._meta becomes the server span's parent")
    func extraction() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":"a","method":"ping","params":{"_meta":{"in-memory-trace-id":"trace-x","in-memory-span-id":"span-y"}}}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":"a","result":{}}"#.utf8))
        let span = try #require(harness.spans(named: "ping").first)
        #expect(span.traceID == "trace-x")
        #expect(span.parentSpanID == "span-y")
        #expect(span.string("jsonrpc.request.id") == "a")
        reader.cancel()
    }

    @Test("notifications/cancelled ends the request; a late response is not counted again")
    func cancellation() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"slow"}}"#)
        inner.push(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#)
        #expect(try await harness.eventually { !harness.spans(named: "tools/call slow").isEmpty })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":7,"result":{"content":[]}}"#.utf8))
        let spans = harness.spans(named: "tools/call slow")
        #expect(spans.count == 1)
        #expect(spans.first?.string("error.type") == "cancelled")
        #expect(harness.spans(named: "notifications/cancelled").count == 1)
        let timers = harness.timers(MCPMetricNames.serverOperationDuration)
        #expect(timers.flatMap(\.values).count == 1)
        reader.cancel()
    }

    @Test("Requests open when the stream ends close with connection_closed, and the session is recorded")
    func connectionEnd() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#.utf8))
        inner.push(#"{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"file:///secret"}}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        inner.end()
        await reader.value
        let read = try #require(harness.spans(named: "resources/read").first)
        #expect(read.string("error.type") == "connection_closed")
        #expect(read.string("mcp.resource.uri") == nil)  // off by default
        #expect(read.string("mcp.protocol.version") == "2025-11-25")
        let session = try #require(harness.timers(MCPMetricNames.serverSessionDuration).first)
        #expect(session.values.count == 1)
        #expect(session.dimension("mcp.protocol.version") == "2025-11-25")
        #expect(session.dimension("error.type") == nil)
        let active = try #require(harness.metrics.meters.first { $0.label == MCPMetricNames.activeRequests })
        #expect(active.lastValue == 0)
    }

    @Test("A sessionless transport records no session duration")
    func sessionless() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness, sessionless: true)
        _ = transport
        inner.end()
        await reader.value
        #expect(harness.timers(MCPMetricNames.serverSessionDuration).isEmpty)
    }

    @Test("Resource URIs are recorded on spans when enabled, never on metrics")
    func resourceURIs() async throws {
        let harness = Harness { $0.recordsResourceURIs = true }
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"file:///a"}}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"result":{"contents":[]}}"#.utf8))
        #expect(harness.spans(named: "resources/read").first?.string("mcp.resource.uri") == "file:///a")
        #expect(harness.metrics.timers.allSatisfy { $0.dimension("mcp.resource.uri") == nil })
        reader.cancel()
    }

    @Test("Batches, invalid messages and sizes are counted")
    func messageCounts() async throws {
        let harness = Harness { $0.tracesNotifications = false }
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"}]"#)
        inner.push("not json")
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        func count(_ direction: String, _ type: String) -> Int64 {
            harness.metrics.counters.filter {
                $0.label == MCPMetricNames.messages && $0.dimensions.contains { $0 == ("direction", direction) }
                    && $0.dimensions.contains { $0 == ("mcp.message.type", type) }
            }.reduce(0) { $0 + $1.totalValue }
        }
        #expect(count("received", "request") == 1)
        #expect(count("received", "notification") == 1)
        #expect(count("received", "invalid") == 1)
        #expect(count("sent", "response") == 1)
        #expect(harness.spans(named: "notifications/initialized").isEmpty)
        let sizes = harness.metrics.recorders.filter { $0.label == MCPMetricNames.messageSize }
        #expect(sizes.flatMap(\.values).count == 3)
        reader.cancel()
    }

    @Test("A failed send ends the request with the error's type")
    func failedSend() async throws {
        let harness = Harness()
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
        await inner.setFailure(MCPError.connectionClosed)
        await #expect(throws: MCPError.self) {
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        }
        let span = try #require(harness.spans(named: "ping").first)
        #expect(span.string("error.type")?.hasSuffix("MCPError") == true)
        #expect(span.errors.count == 1)
        reader.cancel()
    }

    @Test("Past the series limit, peer-chosen names collapse to _OTHER")
    func seriesLimit() async throws {
        let harness = Harness { $0.maximumMetricSeries = 10 }
        let (inner, transport, reader) = try await start(harness)
        for index in 0..<40 {
            inner.push(#"{"jsonrpc":"2.0","id":\#(index),"method":"tools/call","params":{"name":"tool-\#(index)"}}"#)
            #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":\#(index),"result":{"content":[]}}"#.utf8))
            inner.push(#"{"jsonrpc":"2.0","id":"m\#(index)","method":"custom/m\#(index)"}"#)
            #expect(try await harness.eventually { harness.tracer.activeSpans.count == 1 })
            try await transport.send(Data(#"{"jsonrpc":"2.0","id":"m\#(index)","result":{}}"#.utf8))
        }
        #expect(harness.telemetry.metricSeriesCount < 20)
        let timers = harness.timers(MCPMetricNames.serverOperationDuration)
        #expect(timers.contains { $0.dimension("gen_ai.tool.name") == "_OTHER" && $0.dimension("mcp.method.name") == "tools/call" })
        #expect(timers.contains { $0.dimension("mcp.method.name") == "_OTHER" })
        #expect(timers.flatMap(\.values).count == 80)
        reader.cancel()
    }

    @Test("Requests past the tracking limit pass through untracked")
    func trackingLimit() async throws {
        let harness = Harness { $0.maximumTrackedRequests = 1 }
        let (inner, transport, reader) = try await start(harness)
        inner.push(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        inner.push(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        #expect(try await harness.eventually { harness.metrics.counters.reduce(0) { $0 + $1.totalValue } == 2 })
        #expect(harness.tracer.activeSpans.count == 1)
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8))
        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        #expect(harness.spans(named: "ping").count == 1)
        #expect(await inner.sent.count == 2)
        reader.cancel()
    }
}
