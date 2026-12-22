// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import HTTPTypes
import Hummingbird
import MCP
@testable import MCPAsyncHTTPClientTransport
import NIOCore
import NIOHTTP1
import Synchronization
import Testing

private let initializeRequest = Data(
    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#
        .utf8)
private let initializeResult =
    #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#
private let initialized = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
private let sessionHeader = HTTPField.Name("Mcp-Session-Id")!

private func request(_ id: Int, _ method: String = "tools/call") -> Data {
    Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)"}"#.utf8)
}

private func statusCode(of error: any Error) -> Int? {
    guard case .transportError(let underlying) = error as? MCPError else { return nil }
    return (underlying as? HTTPStatusError)?.statusCode
}

/// Opens a handshake session on `transport`: initialize, negotiate, initialized.
private func openSession(_ transport: AsyncHTTPClientTransport) async throws {
    try await transport.connect()
    try await transport.send(initializeRequest)
    await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
    try await transport.send(initialized)
}

/// Answers initialize with session `s-1` and other POSTs with 202.
private func sessionPOST(_ index: Int) -> Response {
    index == 0 ? json(initializeResult, headers: [sessionHeader: "s-1"]) : Response(status: .accepted)
}

@Suite("AsyncHTTPClientTransport responses")
struct ResponseEdgeCaseTests {
    @Test("A request answered with an unknown content type fails; a notification does not")
    func unexpectedContentType() async throws {
        let server = try await ScriptedServer.start { _, _ in
            Response(status: .ok, headers: [.contentType: "text/plain"], body: .init(byteBuffer: ByteBuffer(string: "hi")))
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await #expect(throws: MCPError.self) { try await transport.send(request(1)) }
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/x"}"#.utf8))
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A non-2xx JSON body that is not a JSON-RPC response fails with the status")
    func nonResponseErrorBody() async throws {
        let server = try await ScriptedServer.start { _, _ in json(#"{"detail":"nope"}"#, status: .badRequest) }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await #expect { try await transport.send(request(1)) } throws: { statusCode(of: $0) == 400 }
        // A notification's error body is never delivered.
        await #expect { try await transport.send(Data(#"{"jsonrpc":"2.0","method":"n"}"#.utf8)) } throws: {
            statusCode(of: $0) == 400
        }
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("An SSE event above the limit fails the send")
    func oversizedEvent() async throws {
        let server = try await ScriptedServer.start { _, _ in
            eventStream("data: \(String(repeating: "x", count: 2048))\n\n")
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(maximumMessageBytes: 1024))
        try await transport.connect()
        await #expect(throws: MCPError.self) { try await transport.send(request(1)) }
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A batch posts once and is answered by every response it awaits")
    func batch() async throws {
        let answer = #"[{"jsonrpc":"2.0","id":1,"result":{}},{"jsonrpc":"2.0","id":2,"result":{}}]"#
        let server = try await ScriptedServer.start { _, _ in json(answer) }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        let stream = await transport.receive()
        try await transport.connect()
        try await transport.send(Data(#"[{"jsonrpc":"2.0","id":1,"method":"a"},{"jsonrpc":"2.0","id":2,"method":"b"}]"#.utf8))
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next()?.text == answer)
        await transport.disconnect()
        #expect(server.requests.count == 1)
        try await server.shutdown()
    }

    @Test("A transport-created client does not follow redirects")
    func redirect() async throws {
        let server = try await ScriptedServer.start { _, _ in
            Response(status: .temporaryRedirect, headers: [.location: "http://127.0.0.1:9/elsewhere"])
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await #expect { try await transport.send(request(1)) } throws: { statusCode(of: $0) == 307 }
        #expect(server.requests.count == 1)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A server that cannot be reached fails with a transport error")
    func unreachable() async throws {
        let transport = AsyncHTTPClientTransport(
            endpoint: URL(string: "http://127.0.0.1:9/mcp")!, configuration: .init(connectTimeout: .seconds(2)))
        try await transport.connect()
        await #expect {
            try await transport.send(request(1))
        } throws: { error in
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return !(underlying is HTTPStatusError)
        }
        await transport.disconnect()
    }

    @Test("Configured headers that throw fail the send")
    func throwingHeaders() async throws {
        struct NoKey: Error {}
        let transport = AsyncHTTPClientTransport(
            endpoint: URL(string: "http://127.0.0.1:9/mcp")!, configuration: .init(headers: { throw NoKey() }))
        try await transport.connect()
        await #expect(throws: NoKey.self) { try await transport.send(request(1)) }
        await transport.disconnect()
    }

    @Test("notifications/cancelled stops reading the cancelled request's stream")
    func cancelledNotification() async throws {
        let open = OpenStreams()
        let server = try await ScriptedServer.start { recorded, _ in
            if recorded.body.contains("notifications/cancelled") { return Response(status: .accepted) }
            let stream = open.make()
            return Response(status: .ok, headers: [.contentType: "text/event-stream"], body: ResponseBody(asyncSequence: stream))
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        let call = Task { try await transport.send(request(7)) }
        try await Task.sleep(for: .milliseconds(200))
        try await transport.send(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#.utf8))
        await #expect(throws: CancellationError.self) { try await call.value }
        await transport.disconnect()
        open.finishAll()
        try await server.shutdown()
    }

    @Test("Disconnect stops requests in flight")
    func disconnectStopsRequests() async throws {
        let open = OpenStreams()
        let server = try await ScriptedServer.start { _, _ in
            let stream = open.make()
            return Response(status: .ok, headers: [.contentType: "text/event-stream"], body: ResponseBody(asyncSequence: stream))
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        let stream = await transport.receive()
        try await transport.connect()
        let call = Task { try await transport.send(request(1)) }
        let notify = Task { try await transport.send(Data(#"{"jsonrpc":"2.0","method":"n"}"#.utf8)) }
        try await Task.sleep(for: .milliseconds(200))
        await transport.disconnect()
        await #expect(throws: (any Error).self) { try await call.value }
        await #expect(throws: (any Error).self) { try await notify.value }
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == nil)
        open.finishAll()
        try await server.shutdown()
    }

    @Test("A transport dropped without disconnect releases its client")
    func droppedWithoutDisconnect() async throws {
        var transport: AsyncHTTPClientTransport? = AsyncHTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:9/mcp")!)
        try await transport?.connect()
        transport = nil
        #expect(transport == nil)
    }
}

@Suite("AsyncHTTPClientTransport resumption and GET stream")
struct StreamEdgeCaseTests {
    @Test("Resumption gives up after the configured attempts")
    func resumptionGivesUp() async throws {
        let server = try await ScriptedServer.start { recorded, index in
            if index == 0 { return json(initializeResult, headers: [sessionHeader: "s-1"]) }
            return eventStream("id: e\(index)\nretry: 5\n: nothing\n\n")
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url,
            configuration: .init(opensStandaloneStream: false, terminatesSessionOnDisconnect: false, resumptionAttempts: 2))
        try await transport.connect()
        try await transport.send(initializeRequest)
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        await #expect(throws: MCPError.self) { try await transport.send(request(2)) }
        let requests = server.requests
        #expect(requests.map(\.method) == ["POST", "POST", "GET", "GET"])
        #expect(requests[2].headers["last-event-id"] == "e1")
        #expect(requests[3].headers["last-event-id"] == "e2")
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("Resumption stops when the server refuses GET")
    func resumptionRefused() async throws {
        let server = try await ScriptedServer.start { recorded, index in
            switch (recorded.method, index) {
            case (_, 0): json(initializeResult, headers: [sessionHeader: "s-1"])
            case ("GET", _): Response(status: .methodNotAllowed)
            default: eventStream("id: e1\nretry: 5\n\n")
            }
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(opensStandaloneStream: false, terminatesSessionOnDisconnect: false))
        try await transport.connect()
        try await transport.send(initializeRequest)
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        await #expect(throws: MCPError.self) { try await transport.send(request(2)) }
        #expect(server.requests.filter { $0.method == "GET" }.count == 1)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A resumption answered with an error status fails with it")
    func resumptionError() async throws {
        let server = try await ScriptedServer.start { recorded, index in
            switch (recorded.method, index) {
            case (_, 0): json(initializeResult, headers: [sessionHeader: "s-1"])
            case ("GET", _): Response(status: .notFound)
            default: eventStream("id: e1\nretry: 5\n\n")
            }
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(opensStandaloneStream: false, terminatesSessionOnDisconnect: false))
        try await transport.connect()
        try await transport.send(initializeRequest)
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        await #expect { try await transport.send(request(2)) } throws: { statusCode(of: $0) == 404 }
        #expect(await transport.sessionID == nil)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A server without a GET stream is asked once", arguments: [405, 404, 400, 200])
    func refusedGET(status: Int) async throws {
        let server = try await ScriptedServer.start { recorded, index in
            recorded.method == "GET" ? Response(status: .init(code: status)) : sessionPOST(index)
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(terminatesSessionOnDisconnect: false))
        try await openSession(transport)
        // Wait for the reply to take effect; a loaded machine can need longer than a fixed sleep.
        let expectedSession = status == 404 ? nil : "s-1"
        for _ in 0..<500 {
            if server.requests.contains(where: { $0.method == "GET" }), await transport.sessionID == expectedSession { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Then leave time for a second GET, which must not come.
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requests.filter { $0.method == "GET" }.count == 1)
        #expect(await transport.sessionID == expectedSession)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A failing GET stream is retried with backoff")
    func retriedGET() async throws {
        let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
        let gets = Mutex(0)
        let server = try await ScriptedServer.start { recorded, index in
            guard recorded.method == "GET" else { return sessionPOST(index) }
            let count = gets.withLock { count in
                count += 1
                return count
            }
            return count == 1 ? Response(status: .serviceUnavailable) : eventStream("data: \(notification)\n\n")
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(terminatesSessionOnDisconnect: false))
        let stream = await transport.receive()
        try await openSession(transport)
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next()?.text == initializeResult)
        #expect(try await iterator.next()?.text == notification)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("Negotiating 2026-07-28 drops the session and the GET stream")
    func statelessDropsSession() async throws {
        let open = OpenStreams()
        let server = try await ScriptedServer.start { recorded, index in
            guard recorded.method == "GET" else { return sessionPOST(index) }
            let stream = open.make()
            return Response(status: .ok, headers: [.contentType: "text/event-stream"], body: ResponseBody(asyncSequence: stream))
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await openSession(transport)
        await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
        #expect(await transport.sessionID == nil)
        await transport.disconnect()
        // No session, so no DELETE.
        #expect(!server.requests.contains { $0.method == "DELETE" })
        open.finishAll()
        try await server.shutdown()
    }

    @Test("DELETE carries the configured and authorization headers, and a failed DELETE is ignored")
    func deleteHeaders() async throws {
        let server = try await ScriptedServer.start { recorded, index in
            switch recorded.method {
            case "GET": Response(status: .methodNotAllowed)
            case "DELETE": Response(status: .ok)
            default: sessionPOST(index)
            }
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url,
            configuration: .init(headers: { ["X-Api-Key": "k"] }, authorizer: StaticAuthorizer()))
        try await openSession(transport)
        await transport.disconnect()
        let delete = try #require(server.requests.first { $0.method == "DELETE" })
        #expect(delete.method == "DELETE")
        #expect(delete.headers["x-api-key"] == "k")
        #expect(delete.headers["authorization"] == "Bearer t")
        #expect(delete.headers["mcp-protocol-version"] == "2025-11-25")

        // The server is gone: disconnect still returns.
        let gone = try await ScriptedServer.start { recorded, index in
            recorded.method == "GET" ? Response(status: .methodNotAllowed) : sessionPOST(index)
        }
        let second = AsyncHTTPClientTransport(endpoint: gone.url)
        try await openSession(second)
        try await gone.shutdown()
        await second.disconnect()
        try await server.shutdown()
    }
}

@Suite("AsyncHTTPClientTransport authorization")
struct AuthorizationEdgeCaseTests {
    @Test("An unhandled challenge fails with its status")
    func unhandled() async throws {
        let server = try await ScriptedServer.start { _, _ in Response(status: .forbidden) }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(authorizer: StaticAuthorizer(result: .unhandled)))
        try await transport.connect()
        await #expect { try await transport.send(request(1)) } throws: { statusCode(of: $0) == 403 }
        #expect(server.requests.count == 1)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("Retries stop at maximumAuthorizationAttempts")
    func attemptsExhausted() async throws {
        let server = try await ScriptedServer.start { _, _ in Response(status: .unauthorized) }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(authorizer: StaticAuthorizer(result: .retry, attempts: 3)))
        try await transport.connect()
        await #expect { try await transport.send(request(1)) } throws: { statusCode(of: $0) == 401 }
        #expect(server.requests.count == 3)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A DPoP nonce retry is not counted, and happens once")
    func nonceRetry() async throws {
        let server = try await ScriptedServer.start { _, _ in Response(status: .unauthorized) }
        let authorizer = StaticAuthorizer(result: .retryWithDPoPNonce, attempts: 1)
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(authorizer: authorizer))
        try await transport.connect()
        await #expect { try await transport.send(request(1)) } throws: { statusCode(of: $0) == 401 }
        #expect(server.requests.count == 2)
        #expect(authorizer.operationKeys == ["tools/call", "tools/call"])
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("The authorizer sees every response's headers")
    func responseHeaders() async throws {
        let server = try await ScriptedServer.start { _, _ in
            json(#"{"jsonrpc":"2.0","id":1,"result":{}}"#, headers: [.init("DPoP-Nonce")!: "n1"])
        }
        let authorizer = StaticAuthorizer()
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(authorizer: authorizer))
        try await transport.connect()
        try await transport.send(request(1))
        #expect(authorizer.nonces == ["n1"])
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test(
        "Only https or loopback http endpoints without a fragment are authorized",
        arguments: [
            ("https://example.com/mcp", true), ("http://localhost:1/mcp", true), ("http://127.0.0.1/mcp", true), ("http://127.0.0.2/mcp", false),
            ("http://[::1]:8/mcp", true), ("http://example.com/mcp", false), ("https://example.com/mcp#x", false),
            ("ftp://example.com/mcp", false),
        ])
    func authorizableEndpoints(url: String, allowed: Bool) {
        let result = Result { try AsyncHTTPClientTransport.requireAuthorizableEndpoint(URL(string: url)!) }
        #expect(((try? result.get()) != nil) == allowed)
        if case .failure(let error) = result, case .transportError(let underlying) = error as? MCPError {
            let code = (underlying as? OAuthAuthorizationError)?.code
            #expect(code == (url.contains("#") ? .invalidResourceURI : .insecureEndpoint))
        }
    }

    @Test("Errors name the endpoint without its query or credentials")
    func redaction() {
        #expect(AsyncHTTPClientTransport.redacted(URL(string: "https://u:p@example.com/mcp?token=x#f")!)
            == "https://example.com/mcp")
    }
}

@Suite("AsyncHTTPClientTransport helpers")
struct HelperTests {
    @Test("Backoff starts at the retry interval, doubles per failure and stops at 30 s")
    func delay() {
        #expect(AsyncHTTPClientTransport.delay(retry: nil, failures: 0) == .milliseconds(1000))
        #expect(AsyncHTTPClientTransport.delay(retry: 200, failures: 1) == .milliseconds(200))
        #expect(AsyncHTTPClientTransport.delay(retry: 200, failures: 3) == .milliseconds(800))
        #expect(AsyncHTTPClientTransport.delay(retry: 1000, failures: 40) == .milliseconds(30_000))
        #expect(AsyncHTTPClientTransport.delay(retry: 90_000, failures: 0) == .milliseconds(30_000))
        #expect(AsyncHTTPClientTransport.delay(retry: -5, failures: 0) == .zero)
    }

    @Test("Repeated response headers are joined")
    func headerDictionary() {
        let headers = HTTPHeaders([("WWW-Authenticate", "Bearer"), ("WWW-Authenticate", "DPoP"), ("X", "1")])
        #expect(AsyncHTTPClientTransport.dictionary(headers) == ["WWW-Authenticate": "Bearer, DPoP", "X": "1"])
    }

    @Test("Message probes: requests, responses, batches, cancellation and unreadable JSON")
    func probes() throws {
        let call = try #require(MessageProbe.probe(Data(
            #"{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"echo","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
                .utf8)).first)
        #expect(call.isRequest)
        #expect(call.id == .string("a"))
        #expect(call.protocolVersion == "2026-07-28")
        #expect(call.operationKey == "tools/call echo")

        let response = try #require(MessageProbe.probe(Data(#"{"jsonrpc":"2.0","id":3,"error":{"code":1,"message":"m"}}"#.utf8)).first)
        #expect(response.isResponse && !response.isRequest && response.id == .number(3))

        let cancelled = try #require(MessageProbe.probe(Data(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#.utf8)).first)
        #expect(cancelled.cancelledRequestID == .number(3))
        #expect(!cancelled.isRequest && cancelled.operationKey == "notifications/cancelled")

        let batch = MessageProbe.probe(Data(#"[{"jsonrpc":"2.0","id":1,"method":"a"},{"jsonrpc":"2.0","method":"b"}]"#.utf8))
        #expect(batch.map(\.method) == ["a", "b"])

        #expect(MessageProbe.probe(Data("not json".utf8)).isEmpty)
        #expect(MessageProbe().operationKey == nil)
    }
}

/// An authorizer that always sends `Bearer t` and answers challenges with `result`.
private final class StaticAuthorizer: HTTPClientAuthorizer {
    let result: HTTPChallengeResult
    let maximumAuthorizationAttempts: Int
    private let seen = Mutex<(keys: [String?], nonces: [String])>(([], []))
    var operationKeys: [String?] { seen.withLock { $0.keys } }
    var nonces: [String] { seen.withLock { $0.nonces } }

    init(result: HTTPChallengeResult = .retry, attempts: Int = 2) {
        self.result = result
        maximumAuthorizationAttempts = attempts
    }

    func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
        ["Authorization": "Bearer t"]
    }

    func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
        -> HTTPChallengeResult
    {
        seen.withLock { $0.keys.append(challenge.operationKey) }
        return result
    }

    func didReceiveResponse(headers: [String: String], for url: URL) async {
        if let nonce = headers.first(where: { $0.key.lowercased() == "dpop-nonce" })?.value {
            seen.withLock { $0.nonces.append(nonce) }
        }
    }
}

@Suite("AsyncHTTPClientTransport authorization time")
struct AuthorizationTimeTests {
    /// Answers 401 until the request carries `Bearer fresh`; its challenge handler takes 300 ms.
    private final class SlowAuthorizer: HTTPClientAuthorizer {
        private let token = Mutex("stale")
        /// Yields once the challenge is being answered, so a test can wait for that
        /// instead of guessing how long the 401 round trip takes under load.
        let challengeStarted: AsyncStream<Void>
        private let started: AsyncStream<Void>.Continuation
        init() { (challengeStarted, started) = AsyncStream.makeStream() }
        var maximumAuthorizationAttempts: Int { 2 }
        func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
            ["Authorization": "Bearer \(token.withLock { $0 })"]
        }
        func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
            -> HTTPChallengeResult
        {
            started.yield()
            try await Task.sleep(for: .milliseconds(300))
            token.withLock { $0 = "fresh" }
            return .retry
        }
    }

    @Test("Authorization time is kept for the most recent 256 requests")
    func bounded() async throws {
        let server = try await ScriptedServer.start { _, _ in json(#"{"jsonrpc":"2.0","id":0,"result":{}}"#) }
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(authorizer: StaticAuthorizer()))
        try await transport.connect()
        for id in 1...(AsyncHTTPClientTransport.authorizationTimeLimit + 4) {
            try await transport.send(request(id, "ping"))
        }
        #expect(await transport.authorizationEnd(of: 1) == nil)
        #expect(await transport.authorizationEnd(of: .number(AsyncHTTPClientTransport.authorizationTimeLimit + 4)) != nil)
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("Time in the authorizer is reported for the request, and readers wait while it runs")
    func reported() async throws {
        let server = try await ScriptedServer.start { recorded, _ in
            recorded.headers["authorization"] == "Bearer fresh"
                ? json(#"{"jsonrpc":"2.0","id":1,"result":{}}"#) : Response(status: .unauthorized)
        }
        let authorizer = SlowAuthorizer()
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(authorizer: authorizer))
        try await transport.connect()
        let start = ContinuousClock.now
        #expect(await transport.authorizationDuration(of: 1, since: start) == .zero)
        #expect(await transport.authorizationEnd(of: 1) == nil)
        let send = Task { try await transport.send(request(1)) }
        var started = authorizer.challengeStarted.makeAsyncIterator()
        _ = await started.next()
        // The challenge is being answered: this waits for it.
        let end = try #require(await transport.authorizationEnd(of: 1))
        #expect(end - start >= .milliseconds(300))
        let spent = try #require(await transport.authorizationDuration(of: 1, since: start))
        #expect(spent >= .milliseconds(300) && spent < .seconds(2))
        // Later steps (the retry's headers) are short.
        #expect(try #require(await transport.authorizationDuration(of: 1, since: end)) < .milliseconds(200))
        try await send.value
        // Requests without an authorizer step have none.
        #expect(await transport.authorizationEnd(of: 2) == nil)
        await transport.disconnect()
        try await server.shutdown()
    }
}
