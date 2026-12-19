// SPDX-License-Identifier: Apache-2.0
import AsyncHTTPClient
import Foundation
import Logging
import MCP
import NIOCore
import NIOHTTP1

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A Streamable HTTP client transport for the official MCP SDK, built on AsyncHTTPClient
/// (SwiftNIO) instead of `URLSession`.
///
/// Use it where ``MCP/HTTPClientTransport`` is a poor fit: on Linux servers and in
/// services that already run on SwiftNIO and share its event loops and connection pool.
/// It serves both eras of the protocol:
///
/// - **2026-07-28** (stateless): one POST per message, `MCP-Protocol-Version` taken from
///   the message's `_meta`. Closing a request's POST is its cancellation, so
///   ``abandonRequest(_:)`` returns `true`.
/// - **2025-11-25 and earlier** (handshake): the `Mcp-Session-Id` of the `initialize`
///   reply is sent on every later request; once `notifications/initialized` is accepted,
///   a standalone GET stream receives server-initiated messages, reopened with backoff and
///   `Last-Event-ID`. A response stream that ends before its response is resumed with a
///   GET carrying its `Last-Event-ID`. ``disconnect()`` ends the session with a `DELETE`.
///
/// Responses are delivered as they arrive: a JSON body, or each event of an SSE body. A
/// JSON-RPC error in the body of a non-2xx reply is delivered as the request's response;
/// any other non-2xx reply fails the send with ``MCP/MCPError/transportError(_:)`` carrying
/// an ``MCP/HTTPStatusError``. A `404` for a request that carried `Mcp-Session-Id` drops
/// the session (``MCP/HTTPStatusError/isSessionExpired``).
///
/// Authorization reuses the official SDK: pass any ``MCP/HTTPClientAuthorizer``, such as
/// ``MCP/OAuthAuthorizer``. Its token and discovery calls keep using the `URLSession` in
/// ``Configuration/authorizationSession``; only MCP traffic goes through AsyncHTTPClient.
///
/// ## The HTTP client
///
/// Without an `httpClient` the transport creates its own, which does not follow
/// redirects (credentials never leave the endpoint's origin), allows 64 connections to
/// the host (each request in flight holds one) and is shut down by ``disconnect()``. A
/// client you pass in stays yours: the transport never shuts it down, and its redirect
/// configuration applies, so use `.disallow` with credentials.
///
/// ## Not covered
///
/// JSON-RPC batches are posted as is but not tracked per request; a `requestModifier`
/// that rewrites the URL has no equivalent (use ``Configuration/headers`` for headers).
public actor AsyncHTTPClientTransport: Transport {
    /// Settings of an ``AsyncHTTPClientTransport``.
    public struct Configuration: Sendable {
        /// The most bytes of a JSON response body, or of one SSE line or event.
        public var maximumMessageBytes: Int

        /// Whether to open the standalone GET stream at a handshake revision.
        public var opensStandaloneStream: Bool

        /// Whether ``AsyncHTTPClientTransport/disconnect()`` ends the session with `DELETE`.
        public var terminatesSessionOnDisconnect: Bool

        /// How many times a response stream that ended before its response is resumed
        /// with `Last-Event-ID` (handshake revisions only).
        public var resumptionAttempts: Int

        /// The idle read timeout of the client the transport creates: the longest time
        /// without a byte from the server. `nil` waits forever. Ignored for a client you pass.
        public var readTimeout: TimeAmount?

        /// The connect timeout of the client the transport creates. Ignored for a client you pass.
        public var connectTimeout: TimeAmount

        /// Headers added to every request, such as an API key. They are read for each
        /// request and replace headers of the same name that the transport set before,
        /// except `Mcp-Session-Id` and the authorizer's headers, which come after them.
        public var headers: @Sendable () async throws -> [String: String]

        /// Authorizes requests and answers `401` and `403` challenges, as for
        /// ``MCP/HTTPClientTransport``.
        public var authorizer: (any HTTPClientAuthorizer)?

        /// The session the authorizer uses for its discovery and token requests.
        public var authorizationSession: URLSession

        /// Creates a configuration.
        ///
        /// - Parameters:
        ///   - maximumMessageBytes: The most bytes of one message. The default is 16 MiB.
        ///   - opensStandaloneStream: Whether to open the GET stream at handshake revisions.
        ///   - terminatesSessionOnDisconnect: Whether to send `DELETE` at disconnect.
        ///   - resumptionAttempts: How often to resume a response stream.
        ///   - readTimeout: The idle read timeout of a transport-created client.
        ///   - connectTimeout: The connect timeout of a transport-created client.
        ///   - headers: Headers for every request.
        ///   - authorizer: Authorizes requests.
        ///   - authorizationSession: The authorizer's `URLSession`.
        public init(
            maximumMessageBytes: Int = 16 << 20,
            opensStandaloneStream: Bool = true,
            terminatesSessionOnDisconnect: Bool = true,
            resumptionAttempts: Int = 3,
            readTimeout: TimeAmount? = .minutes(10),
            connectTimeout: TimeAmount = .seconds(10),
            headers: @escaping @Sendable () async throws -> [String: String] = { [:] },
            authorizer: (any HTTPClientAuthorizer)? = nil,
            authorizationSession: URLSession = .shared
        ) {
            self.maximumMessageBytes = maximumMessageBytes
            self.opensStandaloneStream = opensStandaloneStream
            self.terminatesSessionOnDisconnect = terminatesSessionOnDisconnect
            self.resumptionAttempts = resumptionAttempts
            self.readTimeout = readTimeout
            self.connectTimeout = connectTimeout
            self.headers = headers
            self.authorizer = authorizer
            self.authorizationSession = authorizationSession
        }
    }

    /// The MCP endpoint.
    public nonisolated let endpoint: URL

    /// The logger of the transport.
    public nonisolated let logger: Logger

    /// The transport's settings.
    public nonisolated let configuration: Configuration

    private let client: HTTPClient
    private let ownsClient: Bool

    private enum State { case idle, connected, closed }
    private var state = State.idle

    /// The negotiated revision, `nil` until ``didNegotiate(protocolVersion:)``.
    private var protocolVersion: String?
    private var isStateless = false
    /// The session of a handshake connection.
    private(set) var sessionID: String?

    private var requestPosts: [ID: Task<Void, any Error>] = [:]
    private var otherPosts: [UUID: Task<Void, any Error>] = [:]
    private var cancelledBeforeSend: [ID] = []
    private var standaloneStream: Task<Void, Never>?

    private let messages: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    /// Creates a transport.
    ///
    /// - Parameters:
    ///   - endpoint: The MCP endpoint, such as `https://example.com/mcp`.
    ///   - configuration: The transport's settings.
    ///   - httpClient: The client to send requests with. `nil` creates one that
    ///     ``disconnect()`` shuts down.
    ///   - logger: The logger of the transport.
    public init(
        endpoint: URL,
        configuration: Configuration = Configuration(),
        httpClient: HTTPClient? = nil,
        logger: Logger = Logger(label: "mcp.transport.async-http-client")
    ) {
        self.endpoint = endpoint
        self.configuration = configuration
        self.logger = logger
        if let httpClient {
            client = httpClient
            ownsClient = false
        } else {
            var clientConfiguration = HTTPClient.Configuration(
                redirectConfiguration: .disallow,
                timeout: .init(connect: configuration.connectTimeout, read: configuration.readTimeout),
                connectionPool: .init(idleTimeout: .seconds(60), concurrentHTTP1ConnectionsPerHostSoftLimit: 64))
            clientConfiguration.httpVersion = .automatic
            client = HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: clientConfiguration)
            ownsClient = true
        }
        (messages, continuation) = AsyncThrowingStream.makeStream()
    }

    deinit {
        standaloneStream?.cancel()
        continuation.finish()
        if ownsClient, state != .closed {
            client.shutdown { _ in }
        }
    }

    // MARK: Transport

    /// Opens the transport. No request is sent until the first message.
    public func connect() async throws {
        switch state {
        case .idle: state = .connected
        case .connected: throw MCPError.alreadyConnected
        case .closed: throw MCPError.connectionClosed
        }
    }

    /// Ends the session with `DELETE` (handshake revisions, when configured), stops every
    /// request in flight and the GET stream, and finishes the stream ``receive()`` returns.
    public func disconnect() async {
        guard state != .closed else { return }
        let wasConnected = state == .connected
        state = .closed
        standaloneStream?.cancel()
        standaloneStream = nil
        for task in requestPosts.values { task.cancel() }
        for task in otherPosts.values { task.cancel() }
        requestPosts.removeAll()
        otherPosts.removeAll()
        if wasConnected, configuration.terminatesSessionOnDisconnect, !isStateless, let sessionID {
            await terminate(sessionID)
        }
        sessionID = nil
        continuation.finish()
        if ownsClient {
            do { try await client.shutdown() } catch { logger.debug("HTTP client shutdown failed: \(error)") }
        }
    }

    /// The messages from the server.
    public func receive() async -> AsyncThrowingStream<Data, any Error> { messages }

    /// Sends `version` from now on. A revision without sessions drops the session and
    /// the GET stream.
    public func didNegotiate(protocolVersion version: String) async {
        protocolVersion = version
        if Version.profile(for: version).usesSessions {
            isStateless = false
        } else {
            isStateless = true
            sessionID = nil
            standaloneStream?.cancel()
            standaloneStream = nil
        }
    }

    /// Closes the POST of request `id`. When it has not started, the next send of `id`
    /// throws `CancellationError` instead.
    ///
    /// - Returns: `true` at a revision without sessions, where closing the POST is how
    ///   the server learns of the cancellation.
    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool {
        if let task = requestPosts[id] {
            task.cancel()
        } else if !cancelledBeforeSend.contains(id) {
            cancelledBeforeSend.append(id)
            if cancelledBeforeSend.count > 64 { cancelledBeforeSend.removeFirst() }
        }
        return isStateless
    }

    /// Posts one message and delivers what the server answers.
    ///
    /// For a request it returns once the response was delivered (or the POST failed);
    /// for a notification or a response, once the server accepted it.
    /// `options.headers` (`Mcp-Method`, `Mcp-Name`, `Mcp-Param-*`) are sent on the POST.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        switch state {
        case .idle: throw MCPError.notConnected
        case .closed: throw MCPError.connectionClosed
        case .connected: break
        }
        let probes = MessageProbe.probe(data)
        for probe in probes {
            if let cancelled = probe.cancelledRequestID { requestPosts[cancelled]?.cancel() }
        }
        let awaited = Set(probes.filter(\.isRequest).compactMap(\.id))
        let headers = options.headers
        if probes.count == 1, let id = awaited.first {
            if let index = cancelledBeforeSend.firstIndex(of: id) {
                cancelledBeforeSend.remove(at: index)
                throw CancellationError()
            }
            let task = Task { try await self.post(data, probes: probes, awaiting: awaited, headers: headers) }
            requestPosts[id] = task
            defer { requestPosts[id] = nil }
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } else {
            let key = UUID()
            let task = Task { try await self.post(data, probes: probes, awaiting: awaited, headers: headers) }
            otherPosts[key] = task
            defer { otherPosts[key] = nil }
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
    }

    // MARK: POST

    private func post(_ data: Data, probes: [MessageProbe], awaiting awaited: Set<ID>, headers: [String: String])
        async throws
    {
        let messageVersion = probes.lazy.compactMap(\.protocolVersion).first
        let version = messageVersion ?? protocolVersion ?? Version.latestHandshake
        let usesSessions = messageVersion.map { Version.profile(for: $0).usesSessions } ?? !isStateless
        let probe = probes.first
        let body = ByteBuffer(bytes: data)
        let (response, sentSessionID) = try await perform(method: .POST, operationKey: probe?.operationKey) {
            request in
            request.headers.add(name: "Accept", value: "application/json, text/event-stream")
            request.headers.add(name: "Content-Type", value: "application/json")
            request.headers.replaceOrAdd(name: HTTPHeaderName.protocolVersion, value: version)
            for (name, value) in headers { request.headers.replaceOrAdd(name: name, value: value) }
            request.body = .bytes(body)
        }
        let status = Int(response.status.code)
        let contentType = response.headers.first(name: "Content-Type")?.lowercased() ?? ""

        guard (200..<300).contains(status) else {
            try await fail(response, status: status, contentType: contentType, sentSessionID: sentSessionID,
                           deliversErrorBody: !awaited.isEmpty)
            return
        }
        if probe?.method == "initialize", probes.count == 1, usesSessions {
            sessionID = response.headers.first(name: HTTPHeaderName.sessionID)
        }
        if probe?.method == "notifications/initialized", usesSessions {
            startStandaloneStreamIfNeeded()
        }

        if contentType.hasPrefix("text/event-stream") {
            var parser = ServerSentEventParser(maximumBytes: configuration.maximumMessageBytes)
            var pending = awaited
            try await read(response.body, with: &parser, pending: &pending)
            guard !pending.isEmpty, !Task.isCancelled else { return }
            if usesSessions, let lastEventID = parser.lastEventID, sessionID != nil {
                try await resume(after: lastEventID, retry: parser.retry, pending: pending)
            } else {
                throw MCPError.internalError("The server ended the response stream before the response")
            }
        } else if contentType.hasPrefix("application/json") {
            let buffer = try await collect(response.body)
            continuation.yield(Data(buffer.readableBytesView))
        } else if !awaited.isEmpty {
            throw MCPError.internalError("Unexpected content type '\(contentType)' for a request (HTTP \(status))")
        }
    }

    /// Resumes a response stream with GET and `Last-Event-ID` until `pending` is answered.
    private func resume(after lastEventID: String, retry: Int?, pending: Set<ID>) async throws {
        var pending = pending
        var lastEventID = lastEventID
        var retry = retry
        for attempt in 0..<max(configuration.resumptionAttempts, 0) {
            try await Task.sleep(for: Self.delay(retry: retry, failures: attempt))
            guard state == .connected, sessionID != nil else { break }
            let eventID = lastEventID
            let (response, sentSessionID) = try await perform(method: .GET, operationKey: nil) { request in
                request.headers.add(name: "Accept", value: "text/event-stream")
                request.headers.replaceOrAdd(name: HTTPHeaderName.lastEventID, value: eventID)
            }
            let status = Int(response.status.code)
            let contentType = response.headers.first(name: "Content-Type")?.lowercased() ?? ""
            guard (200..<300).contains(status), contentType.hasPrefix("text/event-stream") else {
                if status == 405 { break }
                try await fail(response, status: status, contentType: contentType, sentSessionID: sentSessionID,
                               deliversErrorBody: false)
                break
            }
            var parser = ServerSentEventParser(maximumBytes: configuration.maximumMessageBytes)
            try await read(response.body, with: &parser, pending: &pending)
            if pending.isEmpty || Task.isCancelled { return }
            lastEventID = parser.lastEventID ?? lastEventID
            retry = parser.retry ?? retry
        }
        throw MCPError.internalError("The server ended the response stream before the response")
    }

    /// Delivers the messages of an SSE body until every ID in `pending` has its response
    /// (when `pending` is not empty) or the body ends.
    private func read(_ body: HTTPClientResponse.Body, with parser: inout ServerSentEventParser, pending: inout Set<ID>)
        async throws
    {
        let waitsForResponses = !pending.isEmpty
        do {
            for try await chunk in body {
                for event in try parser.feed(chunk.readableBytesView) {
                    guard event.type == "message", !event.data.isEmpty else { continue }
                    continuation.yield(event.data)
                    if waitsForResponses {
                        for probe in MessageProbe.probe(event.data) where probe.isResponse {
                            if let id = probe.id { pending.remove(id) }
                        }
                        if pending.isEmpty { return }
                    }
                }
            }
            parser.finish()
        } catch let error as ServerSentEventError {
            throw MCPError.internalError("\(error)")
        }
    }

    // MARK: GET stream

    private func startStandaloneStreamIfNeeded() {
        guard configuration.opensStandaloneStream, state == .connected, !isStateless, sessionID != nil,
            standaloneStream == nil
        else { return }
        standaloneStream = Task { await self.runStandaloneStream() }
    }

    private func runStandaloneStream() async {
        var lastEventID: String?
        var retry: Int?
        var failures = 0
        while !Task.isCancelled, state == .connected, !isStateless, sessionID != nil {
            do {
                let eventID = lastEventID
                let (response, sentSessionID) = try await perform(method: .GET, operationKey: nil) { request in
                    request.headers.add(name: "Accept", value: "text/event-stream")
                    if let eventID { request.headers.replaceOrAdd(name: HTTPHeaderName.lastEventID, value: eventID) }
                }
                let status = Int(response.status.code)
                let contentType = response.headers.first(name: "Content-Type")?.lowercased() ?? ""
                if status == 405 {
                    logger.debug("The server offers no GET stream")
                    break
                }
                guard (200..<300).contains(status), contentType.hasPrefix("text/event-stream") else {
                    try await fail(response, status: status, contentType: contentType, sentSessionID: sentSessionID,
                                   deliversErrorBody: false)
                    break
                }
                failures = 0
                var parser = ServerSentEventParser(maximumBytes: configuration.maximumMessageBytes)
                var none = Set<ID>()
                defer {
                    lastEventID = parser.lastEventID ?? lastEventID
                    retry = parser.retry ?? retry
                }
                try await read(response.body, with: &parser, pending: &none)
            } catch let error as MCPError {
                if case .transportError(let underlying) = error, let status = underlying as? HTTPStatusError,
                    status.isSessionExpired || (400..<500).contains(status.statusCode)
                {
                    logger.debug("GET stream refused: \(status.statusCode)")
                    break
                }
                failures += 1
                logger.debug("GET stream failed: \(error)")
            } catch {
                if Task.isCancelled { break }
                failures += 1
                logger.debug("GET stream failed: \(error)")
            }
            do {
                try await Task.sleep(for: Self.delay(retry: retry, failures: failures))
            } catch {
                break
            }
        }
        standaloneStream = nil
    }

    // MARK: Requests

    /// Sends one request with the common headers, authorization and challenge retries.
    ///
    /// - Returns: The response and the session ID the request carried.
    private func perform(
        method: HTTPMethod, operationKey: String?, build: (inout HTTPClientRequest) -> Void
    ) async throws -> (HTTPClientResponse, String?) {
        let authorizer = configuration.authorizer
        if let authorizer {
            try Self.requireAuthorizableEndpoint(endpoint)
            try await authorizer.prepare(for: endpoint, session: configuration.authorizationSession)
        }
        var attempts = 1
        var retriedNonce = false
        while true {
            try Task.checkCancellation()
            guard state == .connected else { throw MCPError.connectionClosed }
            var request = HTTPClientRequest(url: endpoint.absoluteString)
            request.method = method
            if let protocolVersion {
                request.headers.replaceOrAdd(name: HTTPHeaderName.protocolVersion, value: protocolVersion)
            }
            build(&request)
            for (name, value) in try await configuration.headers() {
                request.headers.replaceOrAdd(name: name, value: value)
            }
            var sentAuthorization: String?
            if let authorizer {
                for (name, value) in try await authorizer.authorizationHeaders(for: endpoint, method: method.rawValue) {
                    request.headers.replaceOrAdd(name: name, value: value)
                }
                sentAuthorization = request.headers.first(name: HTTPHeaderName.authorization)
            }
            // Read after every await: a reply may have replaced or dropped the session.
            guard state == .connected else { throw MCPError.connectionClosed }
            let sentSessionID = isStateless ? nil : sessionID
            if let sentSessionID {
                request.headers.replaceOrAdd(name: HTTPHeaderName.sessionID, value: sentSessionID)
            } else {
                request.headers.remove(name: HTTPHeaderName.sessionID)
            }

            let response: HTTPClientResponse
            do {
                response = try await client.execute(request, deadline: .distantFuture, logger: nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw MCPError.transportError(error)
            }
            let status = Int(response.status.code)
            guard let authorizer else { return (response, sentSessionID) }
            let responseHeaders = Self.dictionary(response.headers)
            await authorizer.didReceiveResponse(headers: responseHeaders, for: endpoint)
            guard status == 401 || status == 403 else { return (response, sentSessionID) }

            _ = try? await response.body.collect(upTo: 64 << 10)
            let challenge = HTTPAuthorizationChallenge(
                statusCode: status, headers: responseHeaders, endpoint: endpoint,
                operationKey: operationKey, sentAuthorization: sentAuthorization)
            let result = try await authorizer.handleChallenge(challenge, session: configuration.authorizationSession)
            guard result.shouldRetry else {
                throw MCPError.transportError(HTTPStatusError(statusCode: status, headers: responseHeaders))
            }
            if result.isDPoPNonceRetry {
                guard !retriedNonce else {
                    throw MCPError.transportError(HTTPStatusError(statusCode: status, headers: responseHeaders))
                }
                retriedNonce = true
            } else {
                attempts += 1
                guard attempts <= authorizer.maximumAuthorizationAttempts else {
                    throw MCPError.transportError(HTTPStatusError(statusCode: status, headers: responseHeaders))
                }
            }
        }
    }

    /// Handles a non-2xx reply: delivers a JSON-RPC error body when allowed, otherwise throws.
    private func fail(
        _ response: HTTPClientResponse, status: Int, contentType: String, sentSessionID: String?,
        deliversErrorBody: Bool
    ) async throws {
        let headers = Self.dictionary(response.headers)
        if status == 404, let sentSessionID {
            if sessionID == sentSessionID {
                sessionID = nil
                standaloneStream?.cancel()
                standaloneStream = nil
            }
            throw MCPError.transportError(HTTPStatusError(statusCode: status, headers: headers, isSessionExpired: true))
        }
        if deliversErrorBody, contentType.hasPrefix("application/json"),
            let buffer = try? await response.body.collect(upTo: min(configuration.maximumMessageBytes, 1 << 20))
        {
            let data = Data(buffer.readableBytesView)
            let probes = MessageProbe.probe(data)
            if !probes.isEmpty, probes.allSatisfy(\.isResponse) {
                continuation.yield(data)
                return
            }
        }
        throw MCPError.transportError(HTTPStatusError(statusCode: status, headers: headers))
    }

    private func collect(_ body: HTTPClientResponse.Body) async throws -> ByteBuffer {
        do {
            return try await body.collect(upTo: configuration.maximumMessageBytes)
        } catch is NIOTooManyBytesError {
            throw MCPError.internalError("Response larger than \(configuration.maximumMessageBytes) bytes")
        }
    }

    /// Ends the session with `DELETE`, waiting at most two seconds.
    private func terminate(_ sessionID: String) async {
        var request = HTTPClientRequest(url: endpoint.absoluteString)
        request.method = .DELETE
        if let protocolVersion {
            request.headers.add(name: HTTPHeaderName.protocolVersion, value: protocolVersion)
        }
        do {
            for (name, value) in try await configuration.headers() {
                request.headers.replaceOrAdd(name: name, value: value)
            }
            if let authorizer = configuration.authorizer {
                for (name, value) in try await authorizer.authorizationHeaders(for: endpoint, method: "DELETE") {
                    request.headers.replaceOrAdd(name: name, value: value)
                }
            }
            request.headers.replaceOrAdd(name: HTTPHeaderName.sessionID, value: sessionID)
            let response = try await client.execute(request, timeout: .seconds(2))
            _ = try? await response.body.collect(upTo: 64 << 10)
            logger.debug("Session ended", metadata: ["status": "\(response.status.code)"])
        } catch {
            logger.debug("Session DELETE failed: \(error)")
        }
    }

    // MARK: Helpers

    static func delay(retry: Int?, failures: Int) -> Duration {
        let base = min(max(retry ?? 1000, 0), 30_000)
        let factor = 1 << min(max(failures - 1, 0), 5)
        return .milliseconds(min(base * factor, 30_000))
    }

    static func dictionary(_ headers: HTTPHeaders) -> [String: String] {
        var result: [String: String] = [:]
        for (name, value) in headers {
            if let existing = result[name] { result[name] = existing + ", " + value } else { result[name] = value }
        }
        return result
    }

    /// Authorization only goes to `https`, or to `http` on a loopback host, and never to
    /// a URL with a fragment.
    static func requireAuthorizableEndpoint(_ url: URL) throws {
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isLoopback = host == "localhost" || host == "::1" || (host?.hasPrefix("127.") ?? false)
        guard url.fragment == nil, scheme == "https" || (scheme == "http" && isLoopback) else {
            throw MCPError.transportError(
                MCPError.internalError("Refusing to authorize a request to \(url.scheme ?? "?")://\(url.host ?? "?")"))
        }
    }
}
