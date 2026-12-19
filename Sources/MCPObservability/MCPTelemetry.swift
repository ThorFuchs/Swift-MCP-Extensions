// SPDX-License-Identifier: Apache-2.0
import CoreMetrics
import Logging
import Synchronization
import Tracing

/// Where ``ObservedTransport`` reports, and what it records.
///
/// Share one telemetry object between all the transports of a process, such as the
/// sessions of an HTTP endpoint: it holds the metric handlers and the limit on the number
/// of metric series, which then applies to the process rather than to each session.
///
/// Spans and metrics follow the OpenTelemetry semantic conventions for MCP
/// (`mcp.client` and `mcp.server` spans, `mcp.{client,server}.operation.duration` and
/// `mcp.{client,server}.session.duration`). Payloads, tool arguments and results are
/// never recorded.
public final class MCPTelemetry: Sendable {
    /// What ``MCPTelemetry`` records, and where to.
    public struct Configuration: Sendable {
        /// The tracer for spans and for trace context in `params._meta`. `nil` uses
        /// `InstrumentationSystem.tracer` when each span starts.
        public var tracer: (any Tracer)?

        /// The factory for metric handlers. `nil` uses `MetricsSystem.factory` when
        /// ``MCPTelemetry`` is created.
        public var metricsFactory: (any MetricsFactory)?

        /// A logger for one `debug` line per finished operation. `nil` logs nothing.
        public var logger: Logger?

        /// The `network.transport` attribute: ``MCPTelemetry/NetworkTransport/pipe`` for stdio,
        /// ``MCPTelemetry/NetworkTransport/tcp`` or ``MCPTelemetry/NetworkTransport/quic`` for HTTP. `nil` leaves
        /// it out.
        public var networkTransport: NetworkTransport?

        /// The `network.protocol.name` attribute, such as `"http"`. `nil` leaves it out.
        public var networkProtocolName: String?

        /// Whether outgoing requests and notifications carry the trace context in
        /// `params._meta`, and incoming ones continue the trace found there. Defaults to `true`.
        public var propagatesTraceContext: Bool

        /// Whether spans carry `mcp.resource.uri`. URIs can name private data, so this is
        /// off by default; metrics never carry it.
        public var recordsResourceURIs: Bool

        /// Whether notifications get a span of their own. Defaults to `true`.
        public var tracesNotifications: Bool

        /// The most requests one transport tracks in each direction at a time; requests
        /// past it pass through untracked. Defaults to 4096.
        public var maximumTrackedRequests: Int

        /// The number of distinct metric series after which new tool, prompt and unknown
        /// method names, and error codes, are reported as `_OTHER`. Defaults to 1000.
        public var maximumMetricSeries: Int

        /// Creates a configuration.
        public init(
            tracer: (any Tracer)? = nil,
            metricsFactory: (any MetricsFactory)? = nil,
            logger: Logger? = nil,
            networkTransport: NetworkTransport? = nil,
            networkProtocolName: String? = nil,
            propagatesTraceContext: Bool = true,
            recordsResourceURIs: Bool = false,
            tracesNotifications: Bool = true,
            maximumTrackedRequests: Int = 4096,
            maximumMetricSeries: Int = 1000
        ) {
            self.tracer = tracer
            self.metricsFactory = metricsFactory
            self.logger = logger
            self.networkTransport = networkTransport
            self.networkProtocolName = networkProtocolName
            self.propagatesTraceContext = propagatesTraceContext
            self.recordsResourceURIs = recordsResourceURIs
            self.tracesNotifications = tracesNotifications
            self.maximumTrackedRequests = max(0, maximumTrackedRequests)
            self.maximumMetricSeries = max(0, maximumMetricSeries)
        }
    }

    /// The configuration this telemetry was created with.
    public let configuration: Configuration

    private let factory: any MetricsFactory
    private let state = Mutex(State())

    private struct SeriesKey: Hashable {
        var label: String
        var dimensions: [Dimension]
    }

    private struct Dimension: Hashable {
        var name: String
        var value: String
    }

    private struct State {
        var timers: [SeriesKey: any TimerHandler] = [:]
        var counters: [SeriesKey: any CounterHandler] = [:]
        var recorders: [SeriesKey: any RecorderHandler] = [:]
        var meters: [SeriesKey: any MeterHandler] = [:]
        var count: Int { timers.count + counters.count + recorders.count + meters.count }
    }

    /// Creates telemetry that reports as `configuration` says.
    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
        factory = configuration.metricsFactory ?? MetricsSystem.factory
    }

    var tracer: any Tracer { configuration.tracer ?? InstrumentationSystem.tracer }

    // MARK: Instruments

    func recordDuration(_ label: String, _ dimensions: [(String, String)], _ duration: Duration) {
        let handler = series(label, dimensions, in: \.timers) { label, dimensions in
            let timer = factory.makeTimer(label: label, dimensions: dimensions)
            timer.preferDisplayUnit(.seconds)
            return timer
        }
        handler.recordNanoseconds(Self.nanoseconds(duration))
    }

    func increment(_ label: String, _ dimensions: [(String, String)]) {
        series(label, dimensions, in: \.counters) { factory.makeCounter(label: $0, dimensions: $1) }.increment(by: 1)
    }

    func record(_ label: String, _ dimensions: [(String, String)], _ value: Int) {
        series(label, dimensions, in: \.recorders) { factory.makeRecorder(label: $0, dimensions: $1, aggregate: true) }
            .record(Int64(value))
    }

    func adjust(_ label: String, _ dimensions: [(String, String)], by delta: Int) {
        let meter = series(label, dimensions, in: \.meters) { factory.makeMeter(label: $0, dimensions: $1) }
        if delta >= 0 { meter.increment(by: Double(delta)) } else { meter.decrement(by: Double(-delta)) }
    }

    /// The number of metric series created so far.
    public var metricSeriesCount: Int { state.withLock { $0.count } }

    private func series<Handler: Sendable>(
        _ label: String, _ dimensions: [(String, String)],
        in path: WritableKeyPath<State, [SeriesKey: Handler]>,
        make: (String, [(String, String)]) -> Handler
    ) -> Handler {
        let limit = configuration.maximumMetricSeries
        return state.withLock { state in
            var key = SeriesKey(label: label, dimensions: dimensions.map { Dimension(name: $0.0, value: $0.1) })
            if let handler = state[keyPath: path][key] { return handler }
            if state.count >= limit {
                key.dimensions = key.dimensions.map(Self.coarsened)
                if let handler = state[keyPath: path][key] { return handler }
            }
            let handler = make(key.label, key.dimensions.map { ($0.name, $0.value) })
            state[keyPath: path][key] = handler
            return handler
        }
    }

    /// Past the series limit, every value a peer chooses collapses to `_OTHER`.
    private static func coarsened(_ dimension: Dimension) -> Dimension {
        switch dimension.name {
        case Attribute.toolName, Attribute.promptName, Attribute.errorType, Attribute.statusCode:
            return Dimension(name: dimension.name, value: "_OTHER")
        case Attribute.methodName where !MCPMethods.wellKnown.contains(dimension.value):
            return Dimension(name: dimension.name, value: "_OTHER")
        default:
            return dimension
        }
    }

    private static func nanoseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        let seconds = components.seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let total = seconds.partialValue.addingReportingOverflow(components.attoseconds / 1_000_000_000)
        return seconds.overflow || total.overflow ? .max : max(0, total.partialValue)
    }
}

/// Attribute and metric names from the OpenTelemetry semantic conventions for MCP.
enum Attribute {
    static let methodName = "mcp.method.name"
    static let protocolVersion = "mcp.protocol.version"
    static let sessionID = "mcp.session.id"
    static let resourceURI = "mcp.resource.uri"
    static let requestID = "jsonrpc.request.id"
    static let toolName = "gen_ai.tool.name"
    static let promptName = "gen_ai.prompt.name"
    static let operationName = "gen_ai.operation.name"
    static let errorType = "error.type"
    static let statusCode = "rpc.status_code"
    static let networkTransport = "network.transport"
    static let networkProtocolName = "network.protocol.name"
}

extension MCPTelemetry {
    /// The value of the OpenTelemetry `network.transport` attribute.
    ///
    /// The convention fixes these values; use ``init(rawValue:)`` only for one it adds
    /// later.
    public struct NetworkTransport: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
        /// The attribute's value, such as `"tcp"`.
        public var rawValue: String

        /// A transport with the given attribute value.
        ///
        /// - Parameter rawValue: The value, as the OpenTelemetry convention spells it.
        public init(rawValue: String) { self.rawValue = rawValue }

        /// TCP, for HTTP/1.1 and HTTP/2.
        public static let tcp = NetworkTransport(rawValue: "tcp")
        /// UDP.
        public static let udp = NetworkTransport(rawValue: "udp")
        /// A pipe, for stdio servers.
        public static let pipe = NetworkTransport(rawValue: "pipe")
        /// A Unix domain socket.
        public static let unix = NetworkTransport(rawValue: "unix")
        /// QUIC, for HTTP/3.
        public static let quic = NetworkTransport(rawValue: "quic")

        /// The attribute's value.
        public var description: String { rawValue }
    }
}

/// Metric names. The `mcp.transport.*` ones are this package's own.
public enum MCPMetricNames {
    /// Inbound request duration, from receipt to the response being sent.
    public static let serverOperationDuration = "mcp.server.operation.duration"
    /// Outbound request duration, from sending to the response arriving.
    public static let clientOperationDuration = "mcp.client.operation.duration"
    /// Session duration on a server transport, from connect to disconnect.
    public static let serverSessionDuration = "mcp.server.session.duration"
    /// Session duration on a client transport, from connect to disconnect.
    public static let clientSessionDuration = "mcp.client.session.duration"
    /// Messages, by `direction` (`sent`, `received`) and `mcp.message.type`
    /// (`request`, `notification`, `response`, `error`, `invalid`).
    public static let messages = "mcp.transport.messages"
    /// Bytes of each message or batch, by `direction`.
    public static let messageSize = "mcp.transport.message.size"
    /// Requests in flight, by `direction` (`received`: the peer's requests being served,
    /// `sent`: requests waiting for the peer's response).
    public static let activeRequests = "mcp.transport.requests.active"
}

enum MCPMethods {
    /// Method names from the semantic conventions and the 2025-11-25 and 2026-07-28
    /// revisions. Past the series limit, other names are reported as `_OTHER`.
    static let wellKnown: Set<String> = [
        "completion/complete", "elicitation/create", "initialize", "logging/setLevel", "ping",
        "prompts/get", "prompts/list", "resources/list", "resources/read", "resources/subscribe",
        "resources/templates/list", "resources/unsubscribe", "roots/list", "sampling/createMessage",
        "tools/call", "tools/list", "server/discover", "tasks/get", "tasks/result", "tasks/list",
        "tasks/cancel",
        "notifications/cancelled", "notifications/initialized", "notifications/message",
        "notifications/progress", "notifications/prompts/list_changed",
        "notifications/resources/list_changed", "notifications/resources/updated",
        "notifications/roots/list_changed", "notifications/tools/list_changed",
        "notifications/tasks/status", "notifications/elicitation/complete",
    ]
}
