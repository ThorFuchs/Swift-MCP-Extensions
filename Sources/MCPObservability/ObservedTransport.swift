// SPDX-License-Identifier: Apache-2.0
import Foundation
import Logging
import MCP
import Tracing

/// A transport that records spans, metrics and logs for the messages of the transport it
/// wraps, following the OpenTelemetry semantic conventions for MCP.
///
/// Wrap the transport you hand to `Server.start(transport:)` or `Client.connect(transport:)`:
///
/// ```swift
/// let telemetry = MCPTelemetry(configuration: .init(networkTransport: .pipe))
/// let transport = ObservedTransport(wrapping: StdioTransport(), role: .server, telemetry: telemetry)
/// try await server.start(transport: transport)
/// ```
///
/// - Every request the peer sends gets an `mcp.server` span (kind `server`) and a sample in
///   `mcp.server.operation.duration`, from receipt to the response being sent.
/// - Every request sent to the peer gets an `mcp.client` span (kind `client`) and a sample
///   in `mcp.client.operation.duration`, from sending to the response arriving. The span's
///   parent is the task's current `ServiceContext`, as the SDK sends from the caller's task.
/// - Notifications get a span without duration (see ``MCPTelemetry/Configuration/tracesNotifications``).
/// - Trace context goes out in `params._meta` (`traceparent`, `tracestate`, `baggage`, or
///   whatever keys the tracer's propagator writes), spliced into the encoded bytes so that
///   nothing else in the message changes, and incoming context there becomes the parent of
///   the server span.
/// - A JSON-RPC error marks the operation failed with `error.type` set to the code, except
///   for the codes that mean the caller sent a request the receiver could not serve
///   (-32700, -32600, -32601, -32602, -32002), which only set `rpc.status_code`. A
///   `tools/call` result with `isError` is reported as `error.type` `_OTHER`.
/// - A request cancelled with `notifications/cancelled` or `Transport/abandonRequest(_:)`
///   ends with `error.type` `cancelled`; requests open when the connection ends end with
///   `connection_closed`.
///
/// The server's handlers run in the SDK's tasks, not inside the wrapper, so the server span
/// is not the handler's current span. Request middleware planned for SDK 1.2 (SEP-3371)
/// would allow that.
public actor ObservedTransport: TransportWrapper {
    /// Which side of the connection the wrapped transport serves. It names the session
    /// duration metric; operations are named by the direction of each request.
    public enum Role: String, Sendable {
        /// The wrapped transport belongs to an MCP client (`mcp.client.session.duration`).
        case client
        /// The wrapped transport belongs to an MCP server (`mcp.server.session.duration`).
        case server
    }

    /// The transport this one forwards to.
    public nonisolated let wrapped: any Transport

    /// The side of the connection this transport serves.
    public nonisolated let role: Role

    /// Where this transport reports.
    public nonisolated let telemetry: MCPTelemetry

    private let sessionID: String?

    private struct Operation {
        var span: any Span
        var start: ContinuousClock.Instant
        var method: String
        var requestID: String
        var toolName: String?
        var promptName: String?
        var protocolVersion: String?
    }

    private enum Direction: String {
        /// Requests the peer sent, served here.
        case received
        /// Requests sent to the peer.
        case sent
    }

    private var served: [ID: Operation] = [:]
    private var awaited: [ID: Operation] = [:]
    private var stream: AsyncThrowingStream<Data, Swift.Error>?
    private var tap: Task<Void, Never>?
    private var sessionStart: ContinuousClock.Instant?
    private var negotiatedVersion: String?
    private var ended = false
    private var warnedAboutCapacity = false

    /// Creates a transport that forwards to `transport` and reports to `telemetry`.
    ///
    /// - Parameters:
    ///   - transport: The transport to wrap.
    ///   - role: Whether `transport` belongs to a server or a client.
    ///   - telemetry: Where to report. Share one between transports.
    ///   - sessionID: The `mcp.session.id` span attribute, such as the HTTP session's id.
    public init(wrapping transport: any Transport, role: Role, telemetry: MCPTelemetry, sessionID: String? = nil) {
        wrapped = transport
        self.role = role
        self.telemetry = telemetry
        self.sessionID = sessionID
    }

    // MARK: Transport

    public func connect() async throws {
        try await wrapped.connect()
        sessionStart = .now
    }

    public func disconnect() async {
        await wrapped.disconnect()
        connectionEnded(error: nil)
    }

    public func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        if let stream { return stream }
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        self.stream = stream
        let upstream = await wrapped.receive()
        let tap = Task {
            do {
                for try await data in upstream {
                    self.observeReceived(data)
                    continuation.yield(data)
                }
                self.connectionEnded(error: nil)
                continuation.finish()
            } catch {
                self.connectionEnded(error: error)
                continuation.finish(throwing: error)
            }
        }
        self.tap = tap
        continuation.onTermination = { termination in
            if case .cancelled = termination { tap.cancel() }
        }
        return stream
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        let messages = InspectedMessage.inspect(data)
        countMessages(messages, bytes: data.count, direction: .sent)
        var data = data
        var started: [ID] = []
        var answering: [(InspectedMessage, Operation)] = []
        for message in messages {
            switch message.kind {
            case .request(let id):
                guard let method = message.method, let span = startAwaited(id, method: method, message: message) else { continue }
                started.append(id)
                if messages.count == 1, let injected = inject(span.context, into: data) { data = injected }
            case .notification:
                guard let method = message.method else { continue }
                if method == "notifications/cancelled", let id = message.cancelledRequestID {
                    finish(.sent, id, errorType: "cancelled")
                }
                let span = notificationSpan(method, kind: .client, context: ServiceContext.current ?? .topLevel, message: message)
                if messages.count == 1, let span, let injected = inject(span.context, into: data) { data = injected }
                span?.end()
            case .response(let id):
                if let operation = served.removeValue(forKey: id) {
                    adjustActive(.received, by: -1)
                    if operation.method == "initialize", let version = message.resultProtocolVersion {
                        negotiatedVersion = version
                    }
                    answering.append((message, operation))
                }
            case .invalid:
                continue
            }
        }
        do {
            try await wrapped.send(data, options: options)
        } catch {
            for id in started { finish(.sent, id, errorType: Self.typeName(error), error: error) }
            for (_, operation) in answering {
                complete(operation, .received, errorType: Self.typeName(error), statusCode: nil, error: error)
            }
            throw error
        }
        for (message, operation) in answering { complete(operation, .received, response: message) }
    }

    public func didNegotiate(protocolVersion version: String) async {
        negotiatedVersion = version
        await wrapped.didNegotiate(protocolVersion: version)
    }

    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool {
        finish(.sent, id, errorType: "cancelled")
        return await wrapped.abandonRequest(id)
    }

    // MARK: Observation

    private func observeReceived(_ data: Data) {
        let messages = InspectedMessage.inspect(data)
        countMessages(messages, bytes: data.count, direction: .received)
        for message in messages {
            switch message.kind {
            case .request(let id):
                guard let method = message.method else { continue }
                startServed(id, method: method, message: message)
            case .notification:
                guard let method = message.method else { continue }
                if method == "notifications/cancelled", let id = message.cancelledRequestID {
                    finish(.received, id, errorType: "cancelled")
                }
                notificationSpan(method, kind: .server, context: extractedContext(message), message: message)?.end()
            case .response(let id):
                if let operation = awaited.removeValue(forKey: id) {
                    adjustActive(.sent, by: -1)
                    complete(operation, .sent, response: message)
                }
            case .invalid:
                continue
            }
        }
    }

    private func connectionEnded(error: (any Swift.Error)?) {
        guard !ended else { return }
        ended = true
        for id in Array(served.keys) { finish(.received, id, errorType: "connection_closed") }
        for id in Array(awaited.keys) { finish(.sent, id, errorType: "connection_closed") }
        guard let start = sessionStart, !wrapped.isSessionless else { return }
        var dimensions = commonDimensions(protocolVersion: negotiatedVersion)
        if let error { dimensions.append((Attribute.errorType, Self.typeName(error))) }
        let label = role == .server ? MCPMetricNames.serverSessionDuration : MCPMetricNames.clientSessionDuration
        telemetry.recordDuration(label, dimensions, start.duration(to: .now))
    }

    // MARK: Operations

    private func startServed(_ id: ID, method: String, message: InspectedMessage) {
        guard served[id] == nil, hasCapacity(served.count) else { return }
        let span = startSpan(method, kind: .server, context: extractedContext(message), id: id, message: message)
        served[id] = operation(span, method: method, id: id, message: message)
        adjustActive(.received, by: 1)
    }

    private func startAwaited(_ id: ID, method: String, message: InspectedMessage) -> (any Span)? {
        guard awaited[id] == nil, hasCapacity(awaited.count) else { return nil }
        let span = startSpan(method, kind: .client, context: ServiceContext.current ?? .topLevel, id: id, message: message)
        awaited[id] = operation(span, method: method, id: id, message: message)
        adjustActive(.sent, by: 1)
        return span
    }

    private func operation(_ span: any Span, method: String, id: ID, message: InspectedMessage) -> Operation {
        Operation(
            span: span, start: .now, method: method, requestID: Self.string(id),
            toolName: message.toolName, promptName: message.promptName,
            protocolVersion: protocolVersion(of: message))
    }

    /// Ends a tracked request without a response.
    private func finish(_ direction: Direction, _ id: ID, errorType: String, error: (any Swift.Error)? = nil) {
        let removed = direction == .received ? served.removeValue(forKey: id) : awaited.removeValue(forKey: id)
        guard let operation = removed else { return }
        adjustActive(direction, by: -1)
        complete(operation, direction, errorType: errorType, statusCode: nil, error: error)
    }

    private func complete(_ operation: Operation, _ direction: Direction, response: InspectedMessage) {
        if let code = response.errorCode {
            let failed = !Self.callerErrorCodes.contains(code)
            complete(
                operation, direction, errorType: failed ? String(code) : nil, statusCode: String(code),
                message: failed ? response.errorMessage : nil)
        } else if response.isToolError {
            complete(operation, direction, errorType: "_OTHER", statusCode: nil)
        } else {
            complete(operation, direction, errorType: nil, statusCode: nil)
        }
    }

    private func complete(
        _ operation: Operation, _ direction: Direction, errorType: String?, statusCode: String?,
        message: String? = nil, error: (any Swift.Error)? = nil
    ) {
        let duration = operation.start.duration(to: .now)
        let span = operation.span
        if let statusCode { span.attributes[Attribute.statusCode] = statusCode }
        if let errorType {
            span.attributes[Attribute.errorType] = errorType
            if let error { span.recordError(error) }
            span.setStatus(SpanStatus(code: .error, message: message))
        }
        span.end()

        var dimensions: [(String, String)] = [(Attribute.methodName, operation.method)]
        if let errorType { dimensions.append((Attribute.errorType, errorType)) }
        if let statusCode { dimensions.append((Attribute.statusCode, statusCode)) }
        if let tool = operation.toolName {
            dimensions.append((Attribute.toolName, tool))
            dimensions.append((Attribute.operationName, "execute_tool"))
        }
        if let prompt = operation.promptName { dimensions.append((Attribute.promptName, prompt)) }
        dimensions += commonDimensions(protocolVersion: operation.protocolVersion ?? negotiatedVersion)
        let label = direction == .received ? MCPMetricNames.serverOperationDuration : MCPMetricNames.clientOperationDuration
        telemetry.recordDuration(label, dimensions, duration)

        if let logger = telemetry.configuration.logger {
            var metadata: Logger.Metadata = [
                Attribute.methodName: .string(operation.method),
                Attribute.requestID: .string(operation.requestID),
                "direction": .string(direction.rawValue),
                "duration_ms": .stringConvertible(Double(duration.components.seconds) * 1000
                    + Double(duration.components.attoseconds) / 1e15),
            ]
            if let errorType { metadata[Attribute.errorType] = .string(errorType) }
            if let statusCode { metadata[Attribute.statusCode] = .string(statusCode) }
            logger.debug("MCP operation finished", metadata: metadata)
        }
    }

    // MARK: Spans

    private func startSpan(_ method: String, kind: SpanKind, context: ServiceContext, id: ID?, message: InspectedMessage) -> any Span {
        let name =
            if let tool = message.toolName { "\(method) \(tool)" }
            else if let prompt = message.promptName { "\(method) \(prompt)" }
            else { method }
        let span = telemetry.tracer.startSpan(name, context: context, ofKind: kind)
        guard span.isRecording else { return span }
        let configuration = telemetry.configuration
        span.updateAttributes { attributes in
            attributes[Attribute.methodName] = method
            if let id { attributes[Attribute.requestID] = Self.string(id) }
            if let tool = message.toolName {
                attributes[Attribute.toolName] = tool
                attributes[Attribute.operationName] = "execute_tool"
            }
            if let prompt = message.promptName { attributes[Attribute.promptName] = prompt }
            if configuration.recordsResourceURIs, let uri = message.resourceURI { attributes[Attribute.resourceURI] = uri }
            if let version = protocolVersion(of: message) ?? negotiatedVersion { attributes[Attribute.protocolVersion] = version }
            if let sessionID { attributes[Attribute.sessionID] = sessionID }
            if let transport = configuration.networkTransport { attributes[Attribute.networkTransport] = transport.rawValue }
            if let name = configuration.networkProtocolName { attributes[Attribute.networkProtocolName] = name }
        }
        return span
    }

    private func notificationSpan(_ method: String, kind: SpanKind, context: ServiceContext, message: InspectedMessage) -> (any Span)? {
        guard telemetry.configuration.tracesNotifications else { return nil }
        return startSpan(method, kind: kind, context: context, id: nil, message: message)
    }

    private func extractedContext(_ message: InspectedMessage) -> ServiceContext {
        var context = ServiceContext.topLevel
        guard telemetry.configuration.propagatesTraceContext, !message.meta.isEmpty else { return context }
        telemetry.tracer.extract(message.meta, into: &context, using: MetaExtractor())
        return context
    }

    private func inject(_ context: ServiceContext, into data: Data) -> Data? {
        guard telemetry.configuration.propagatesTraceContext else { return nil }
        var carrier: [String: String] = [:]
        telemetry.tracer.inject(context, into: &carrier, using: MetaInjector())
        return MetaInjection.inject(carrier.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }, into: data)
    }

    // MARK: Helpers

    private func hasCapacity(_ count: Int) -> Bool {
        if count < telemetry.configuration.maximumTrackedRequests { return true }
        if !warnedAboutCapacity {
            warnedAboutCapacity = true
            telemetry.configuration.logger?.warning(
                "MCP telemetry is tracking its maximum number of requests; further requests pass untracked",
                metadata: ["maximumTrackedRequests": .stringConvertible(telemetry.configuration.maximumTrackedRequests)])
        }
        return false
    }

    private func commonDimensions(protocolVersion: String?) -> [(String, String)] {
        var dimensions: [(String, String)] = []
        if let protocolVersion { dimensions.append((Attribute.protocolVersion, protocolVersion)) }
        if let transport = telemetry.configuration.networkTransport { dimensions.append((Attribute.networkTransport, transport.rawValue)) }
        if let name = telemetry.configuration.networkProtocolName { dimensions.append((Attribute.networkProtocolName, name)) }
        return dimensions
    }

    private func countMessages(_ messages: [InspectedMessage], bytes: Int, direction: Direction) {
        telemetry.record(MCPMetricNames.messageSize, [("direction", direction.rawValue)], bytes)
        for message in messages {
            let type =
                switch message.kind {
                case .request: "request"
                case .notification: "notification"
                case .response: message.errorCode == nil ? "response" : "error"
                case .invalid: "invalid"
                }
            telemetry.increment(MCPMetricNames.messages, [("direction", direction.rawValue), ("mcp.message.type", type)])
        }
    }

    private func adjustActive(_ direction: Direction, by delta: Int) {
        telemetry.adjust(MCPMetricNames.activeRequests, [("direction", direction.rawValue)], by: delta)
    }

    /// The version a request names in `_meta` at 2026-07-28, when it looks like one.
    private func protocolVersion(of message: InspectedMessage) -> String? {
        guard let version = message.meta["io.modelcontextprotocol/protocolVersion"] else { return nil }
        let bytes = Array(version.utf8)
        let isDate = bytes.count == 10 && bytes.enumerated().allSatisfy { index, byte in
            index == 4 || index == 7 ? byte == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
        return isDate ? version : nil
    }

    /// Error codes that mean the caller sent a request the receiver could not serve; the
    /// conventions don't count them as errors.
    private static let callerErrorCodes: Set<Int> = [-32700, -32600, -32601, -32602, -32002]

    private static func string(_ id: ID) -> String {
        switch id {
        case .string(let value): value
        case .number(let value): String(value)
        }
    }

    private static func typeName(_ error: any Swift.Error) -> String {
        String(reflecting: type(of: error))
    }
}

private struct MetaExtractor: Extractor {
    func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
}

private struct MetaInjector: Injector {
    func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) { carrier[key] = value }
}
