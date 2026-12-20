// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP

/// One MCP endpoint (such as `/mcp`) that serves both protocol eras, for any HTTP
/// framework.
///
/// The official SDK's HTTP server transports turn one `HTTPRequest` into one
/// `HTTPResponse` but leave routing to the application. This actor is that routing:
///
/// - A request whose `MCP-Protocol-Version` header names a stateless revision
///   (2026-07-28) goes to one shared `Server` on a `StatelessHTTPServerTransport`.
/// - Any other request belongs to a handshake session: a POST `initialize` creates a
///   `Server` and a `StatefulHTTPServerTransport`, and later requests are routed by
///   their `Mcp-Session-Id` header. `DELETE` ends a session.
/// - Sessions are capped (503 beyond ``Configuration/maximumSessions``) and closed
///   after ``Configuration/sessionIdleTimeout`` with nothing in flight.
///
/// A framework adapter (such as `MCPHummingbird`) converts its request to
/// `HTTPRequest`, calls ``handle(_:)``, and writes the `HTTPResponse` back, streaming
/// its server-sent events. Call ``start()`` before the first request and ``stop()``
/// when the server shuts down.
public actor MCPHTTPEndpoint {
    /// Which protocol eras the endpoint serves: the per-request 2026-07-28 revision,
    /// handshake sessions, or both.
    ///
    /// A struct rather than an enum so that a later protocol revision can add an era
    /// in a minor release.
    public struct ProtocolEras: Sendable, Hashable, CustomStringConvertible {
        enum Value: Hashable, Sendable { case all, statelessOnly, handshakeOnly }
        let value: Value
        private init(_ value: Value) { self.value = value }

        /// 2026-07-28 per-request requests and handshake sessions.
        public static let all = ProtocolEras(.all)
        /// Only the stateless revision; handshake requests get 400.
        public static let statelessOnly = ProtocolEras(.statelessOnly)
        /// Only handshake sessions; stateless requests go to the session pipeline,
        /// which answers them as the SDK's stateful transport does.
        public static let handshakeOnly = ProtocolEras(.handshakeOnly)

        /// The value's name, such as `statelessOnly`.
        public var description: String { "\(value)" }
    }

    /// How the endpoint behaves.
    public struct Configuration: Sendable {
        /// The eras served. Default ``ProtocolEras/all``.
        public var eras: ProtocolEras
        /// Checks the `Host` and `Origin` headers of every request. Required: an
        /// endpoint reachable from a browser must refuse other origins (DNS
        /// rebinding). Use `OriginValidator.localhost(port:)` for a local server.
        public var originValidator: OriginValidator
        /// Validators run after the SDK's own, on both eras, such as a
        /// `BearerTokenValidator`.
        public var additionalValidators: [any HTTPRequestValidator]
        /// The most handshake sessions open at once. Default 100.
        public var maximumSessions: Int
        /// How long a session with nothing in flight is kept. Default 10 minutes.
        public var sessionIdleTimeout: Duration
        /// How often idle sessions are looked for. Default 60 seconds.
        public var reapInterval: Duration
        /// Interval of SSE keep-alive comments; `nil` for none. Default 15 seconds.
        public var keepAliveInterval: Duration?
        /// Binds each handshake session to the principal of the request that
        /// created it; later requests of another principal are refused.
        public var sessionPrincipal: StatefulHTTPServerTransport.SessionPrincipal?

        /// Creates a configuration.
        ///
        /// - Parameters:
        ///   - originValidator: See ``originValidator``.
        ///   - eras: See ``eras``.
        ///   - additionalValidators: See ``additionalValidators``.
        ///   - maximumSessions: See ``maximumSessions``.
        ///   - sessionIdleTimeout: See ``sessionIdleTimeout``.
        ///   - reapInterval: See ``reapInterval``.
        ///   - keepAliveInterval: See ``keepAliveInterval``.
        ///   - sessionPrincipal: See ``sessionPrincipal``.
        public init(
            originValidator: OriginValidator,
            eras: ProtocolEras = .all,
            additionalValidators: [any HTTPRequestValidator] = [],
            maximumSessions: Int = 100,
            sessionIdleTimeout: Duration = .seconds(600),
            reapInterval: Duration = .seconds(60),
            keepAliveInterval: Duration? = .seconds(15),
            sessionPrincipal: StatefulHTTPServerTransport.SessionPrincipal? = nil
        ) {
            self.originValidator = originValidator
            self.eras = eras
            self.additionalValidators = additionalValidators
            self.maximumSessions = maximumSessions
            self.sessionIdleTimeout = sessionIdleTimeout
            self.reapInterval = reapInterval
            self.keepAliveInterval = keepAliveInterval
            self.sessionPrincipal = sessionPrincipal
        }
    }

    /// Counts of what the endpoint holds now.
    public struct Activity: Sendable, Hashable {
        /// Open handshake sessions.
        public var sessions: Int
        /// Responses and SSE streams of handshake sessions that have not ended.
        public var inFlight: Int
    }

    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed: ContinuousClock.Instant
        var inFlight: Int
    }

    private enum State { case idle, running, stopped }

    /// The configuration the endpoint was created with.
    public nonisolated let configuration: Configuration
    private let makeServer: @Sendable () async throws -> Server
    private let clock = ContinuousClock()
    private var state = State.idle
    private var stateless: (server: Server, transport: StatelessHTTPServerTransport)?
    private var sessions: [String: Session] = [:]
    /// `initialize` requests whose session is not stored yet; they count toward the
    /// limit, since the actor runs other requests at each await.
    private var pendingSessions = 0
    private var reaper: Task<Void, Never>?

    /// Creates an endpoint.
    ///
    /// - Parameters:
    ///   - configuration: Limits, validators and the eras served.
    ///   - makeServer: Makes a configured, not yet started `Server`: one for the
    ///     stateless era, shared by all its requests, and one per handshake session.
    public init(
        configuration: Configuration,
        makeServer: @escaping @Sendable () async throws -> Server
    ) {
        self.configuration = configuration
        self.makeServer = makeServer
    }

    /// Starts the shared stateless server and the idle-session reaper.
    ///
    /// - Throws: ``MCPHTTPEndpointError/alreadyStarted`` on a second call, or what
    ///   `makeServer` or `Server.start(transport:)` threw.
    public func start() async throws {
        guard state == .idle else { throw MCPHTTPEndpointError.alreadyStarted }
        state = .running
        if configuration.eras != .handshakeOnly {
            let transport = StatelessHTTPServerTransport(
                validators: [
                    configuration.originValidator,
                    AcceptHeaderValidator(mode: .requiresJSON),
                    ContentTypeValidator(),
                    ProtocolVersionValidator(),
                ] + configuration.additionalValidators,
                keepAliveInterval: configuration.keepAliveInterval)
            do {
                let server = try await makeServer()
                try await server.start(transport: transport)
                stateless = (server, transport)
            } catch {
                state = .stopped
                throw error
            }
        }
        if configuration.eras != .statelessOnly {
            let interval = configuration.reapInterval
            reaper = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    await self?.reapIdleSessions()
                }
            }
        }
    }

    /// Stops every server; later requests get 503.
    public func stop() async {
        guard state != .stopped else { return }
        state = .stopped
        reaper?.cancel()
        reaper = nil
        let open = sessions
        sessions.removeAll()
        for session in open.values { await session.server.stop() }
        if let stateless {
            self.stateless = nil
            await stateless.server.stop()
        }
    }

    /// What the endpoint holds now.
    public var activity: Activity {
        Activity(sessions: sessions.count, inFlight: sessions.values.reduce(0) { $0 + $1.inFlight })
    }

    /// Handles one request to the endpoint.
    ///
    /// - Parameter request: The request, with the field lines as received
    ///   (`HTTPRequest(method:headerFields:body:path:)`), so the SDK can refuse a
    ///   repeated MCP header.
    /// - Returns: The response to write; stream its `.stream` body as it arrives and
    ///   cancel the stream when the client goes away.
    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        guard state == .running else {
            return .error(statusCode: 503, .internalError("The server is not running"))
        }
        if request.statelessProtocolVersion != nil, configuration.eras != .handshakeOnly, let stateless {
            return await stateless.transport.handleRequest(request)
        }
        guard configuration.eras != .statelessOnly else {
            return .error(
                statusCode: 400,
                .invalidRequest("This endpoint serves only stateless requests; send MCP-Protocol-Version"))
        }
        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            return await handleInSession(id, request)
        }
        return await createSession(request)
    }

    // MARK: Sessions

    private func handleInSession(_ id: String, _ request: HTTPRequest) async -> HTTPResponse {
        guard let session = sessions[id] else {
            return .error(statusCode: 404, .invalidRequest("Session not found"))
        }
        sessions[id]?.lastUsed = clock.now
        sessions[id]?.inFlight += 1
        let response = await session.transport.handleRequest(request)
        if request.method == "DELETE", response.statusCode == 200 {
            await close(id)
            return response
        }
        return tracked(response) { [weak self] in await self?.finished(id) }
    }

    private func createSession(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard sessions.count + pendingSessions < configuration.maximumSessions else {
            return .error(statusCode: 503, .internalError("Too many sessions"))
        }
        pendingSessions += 1
        defer { pendingSessions -= 1 }
        let transport = StatefulHTTPServerTransport(
            validators: [
                configuration.originValidator,
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ] + configuration.additionalValidators,
            keepAliveInterval: configuration.keepAliveInterval,
            sessionPrincipal: configuration.sessionPrincipal)
        let server: Server
        do {
            server = try await makeServer()
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("Could not start a session"))
        }
        let response = await transport.handleRequest(request)
        // The endpoint may have stopped during the awaits.
        guard state == .running else {
            await server.stop()
            return .error(statusCode: 503, .internalError("The server is not running"))
        }
        // A refused `initialize` is a stream with the header too: the transport
        // refuses later requests with its ID, and the reaper closes the session once
        // its stream has ended.
        if let id = response.headers.first(where: { $0.key.caseInsensitiveCompare(HTTPHeaderName.sessionID) == .orderedSame })?.value,
            case .stream = response.body
        {
            sessions[id] = Session(server: server, transport: transport, lastUsed: clock.now, inFlight: 1)
            return tracked(response) { [weak self] in await self?.finished(id) }
        }
        await server.stop()
        return response
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return message["method"] as? String == "initialize"
    }

    /// Calls `onEnd` when the response, or its SSE stream, ends or is cancelled.
    private nonisolated func tracked(
        _ response: HTTPResponse, onEnd: @escaping @Sendable () async -> Void
    ) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(_ id: String) {
        sessions[id]?.inFlight -= 1
        sessions[id]?.lastUsed = clock.now
    }

    private func close(_ id: String) async {
        await sessions.removeValue(forKey: id)?.server.stop()
    }

    /// Closes sessions with nothing in flight and no request for the idle timeout.
    func reapIdleSessions() async {
        let now = clock.now
        for id in Array(sessions.keys) {
            // Read the live entry: a request may have arrived during an await.
            guard let session = sessions[id], session.inFlight == 0,
                now - session.lastUsed > configuration.sessionIdleTimeout
            else { continue }
            await close(id)
        }
    }
}

/// An error of ``MCPHTTPEndpoint``.
///
/// Match on ``code``; new codes can be added in a minor release, so a `switch` over
/// codes needs a `default` branch.
public struct MCPHTTPEndpointError: Error, Hashable, Sendable, CustomStringConvertible {
    /// What went wrong.
    public struct Code: Hashable, Sendable, CustomStringConvertible {
        private enum Value: Hashable, Sendable { case alreadyStarted }
        private let value: Value
        private init(_ value: Value) { self.value = value }

        /// ``MCPHTTPEndpoint/start()`` was called twice.
        public static let alreadyStarted = Code(.alreadyStarted)

        /// The code's name, such as `alreadyStarted`.
        public var description: String { "\(value)" }
    }

    /// What went wrong.
    public var code: Code
    /// A description for logs.
    public var message: String

    /// Creates an error.
    ///
    /// - Parameters:
    ///   - code: What went wrong.
    ///   - message: A description for logs.
    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    /// ``MCPHTTPEndpoint/start()`` was called twice.
    public static var alreadyStarted: Self { Self(.alreadyStarted, "The endpoint was already started") }

    /// `code: message`.
    public var description: String { "\(code): \(message)" }
}
