// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Hummingbird
import NIOCore
import MCP
@testable import MCPAsyncHTTPClientTransport
import Synchronization
import Testing

private let initializeRequest =
    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#
private let initializeResult =
    #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"s","version":"1"}}}"#

private func request(_ id: Int, _ method: String, version: String? = nil) -> Data {
    let meta = version.map { #","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"\#($0)"}}"# } ?? ""
    return Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)"\#(meta)}"#.utf8)
}

/// Collects the messages the transport delivers.
private final class Inbox: Sendable {
    private let task: Task<[String], any Error>
    init(_ transport: AsyncHTTPClientTransport) async {
        let stream = await transport.receive()
        task = Task {
            var messages: [String] = []
            for try await message in stream { messages.append(message.text) }
            return messages
        }
    }
    var messages: [String] { get async throws { try await task.value } }
}

@Suite("AsyncHTTPClientTransport wire behaviour")
struct ScriptedServerTests {
    @Test("Headers: protocol version from _meta, send options, configured headers")
    func headers() async throws {
        let server = try await ScriptedServer.start { _, _ in json(#"{"jsonrpc":"2.0","id":1,"result":{}}"#) }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(headers: { ["X-Api-Key": "k1"] }))
        let inbox = await Inbox(transport)
        try await transport.connect()
        try await transport.send(
            request(1, "tools/list", version: "2026-07-28"), options: .init(headers: ["Mcp-Method": "tools/list"]))
        await transport.disconnect()
        #expect(try await inbox.messages == [#"{"jsonrpc":"2.0","id":1,"result":{}}"#])
        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.headers["mcp-protocol-version"] == "2026-07-28")
        #expect(sent.headers["mcp-method"] == "tools/list")
        #expect(sent.headers["x-api-key"] == "k1")
        #expect(sent.headers["accept"] == "application/json, text/event-stream")
        #expect(sent.headers["mcp-session-id"] == nil)
        try await server.shutdown()
    }

    @Test("A JSON-RPC error in a 4xx body is delivered as the response")
    func errorBody() async throws {
        let error = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Method not found"}}"#
        let server = try await ScriptedServer.start { _, _ in json(error, status: .notFound) }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        let inbox = await Inbox(transport)
        try await transport.connect()
        await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
        try await transport.send(request(2, "nope", version: "2026-07-28"))
        await transport.disconnect()
        #expect(try await inbox.messages == [error])
        try await server.shutdown()
    }

    @Test("A 4xx without a JSON-RPC body fails the send with its status")
    func statusError() async throws {
        let server = try await ScriptedServer.start { _, _ in Response(status: .badRequest) }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await #expect {
            try await transport.send(request(3, "x"))
        } throws: { error in
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return (underlying as? HTTPStatusError)?.statusCode == 400
        }
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("The initialize reply's session is sent, a 404 expires it, and DELETE is not sent without one")
    func sessionExpiry() async throws {
        let server = try await ScriptedServer.start { recorded, index in
            switch index {
            case 0: json(initializeResult, headers: [.init("Mcp-Session-Id")!: "s-1"])
            case 1: Response(status: .accepted)
            default: Response(status: .notFound)
            }
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(opensStandaloneStream: false))
        try await transport.connect()
        try await transport.send(Data(initializeRequest.utf8))
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        #expect(await transport.sessionID == "s-1")
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        await #expect {
            try await transport.send(request(2, "tools/list"))
        } throws: { error in
            guard case .transportError(let underlying) = error as? MCPError else { return false }
            return (underlying as? HTTPStatusError)?.isSessionExpired == true
        }
        #expect(await transport.sessionID == nil)
        await transport.disconnect()
        let requests = server.requests
        #expect(requests.map(\.method) == ["POST", "POST", "POST"])
        #expect(requests[1].headers["mcp-session-id"] == "s-1")
        #expect(requests[1].headers["mcp-protocol-version"] == "2025-11-25")
        #expect(requests[2].headers["mcp-session-id"] == "s-1")
        try await server.shutdown()
    }

    @Test("A response stream that ends early is resumed with Last-Event-ID")
    func resumption() async throws {
        let progress = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":1,"progress":1}}"#
        let response = #"{"jsonrpc":"2.0","id":2,"result":{}}"#
        let server = try await ScriptedServer.start { recorded, index in
            switch index {
            case 0: json(initializeResult, headers: [.init("Mcp-Session-Id")!: "s-1"])
            case 1: eventStream("id: e1\nretry: 10\ndata: \(progress)\n\n")
            default: eventStream("id: e2\ndata: \(response)\n\n")
            }
        }
        let transport = AsyncHTTPClientTransport(
            endpoint: server.url, configuration: .init(opensStandaloneStream: false, terminatesSessionOnDisconnect: false))
        let inbox = await Inbox(transport)
        try await transport.connect()
        try await transport.send(Data(initializeRequest.utf8))
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        try await transport.send(request(2, "tools/call"))
        await transport.disconnect()
        #expect(try await inbox.messages == [initializeResult, progress, response])
        let resumed = try #require(server.requests.last)
        #expect(resumed.method == "GET")
        #expect(resumed.headers["last-event-id"] == "e1")
        #expect(resumed.headers["mcp-session-id"] == "s-1")
        try await server.shutdown()
    }

    @Test("At 2026-07-28 a stream that ends before its response fails the send")
    func statelessStreamEnd() async throws {
        let server = try await ScriptedServer.start { _, _ in eventStream("id: e1\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"n\"}\n\n") }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
        await #expect(throws: MCPError.self) {
            try await transport.send(request(2, "tools/call", version: "2026-07-28"))
        }
        await transport.disconnect()
        #expect(server.requests.count == 1)
        try await server.shutdown()
    }

    @Test("After notifications/initialized the GET stream delivers server messages")
    func standaloneStream() async throws {
        let notification = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
        let server = try await ScriptedServer.start { recorded, index in
            switch recorded.method {
            case "GET": eventStream(": hi\n\nid: g1\ndata: \(notification)\n\n")
            case "DELETE": Response(status: .ok)
            default:
                index == 0 ? json(initializeResult, headers: [.init("Mcp-Session-Id")!: "s-9"]) : Response(status: .accepted)
            }
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        let stream = await transport.receive()
        try await transport.connect()
        try await transport.send(Data(initializeRequest.utf8))
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        try await transport.send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next()?.text == initializeResult)
        #expect(try await iterator.next()?.text == notification)
        // The stream reconnects with the last event ID.
        #expect(try await iterator.next()?.text == notification)
        await transport.disconnect()
        let requests = server.requests
        let gets = requests.filter { $0.method == "GET" }
        #expect(gets.first?.headers["mcp-session-id"] == "s-9")
        #expect(gets.first?.headers["last-event-id"] == nil)
        #expect(gets.dropFirst().first?.headers["last-event-id"] == "g1")
        #expect(requests.last?.method == "DELETE")
        #expect(requests.last?.headers["mcp-session-id"] == "s-9")
        try await server.shutdown()
    }

    @Test("A JSON body above the limit fails the send")
    func messageLimit() async throws {
        let server = try await ScriptedServer.start { _, _ in
            json(#"{"jsonrpc":"2.0","id":1,"result":{"pad":"\#(String(repeating: "x", count: 4096))"}}"#)
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(maximumMessageBytes: 1024))
        try await transport.connect()
        await #expect(throws: MCPError.self) { try await transport.send(request(1, "x")) }
        await transport.disconnect()
        try await server.shutdown()
    }

    @Test("A 401 challenge is answered by the authorizer and the request retried")
    func authorization() async throws {
        let server = try await ScriptedServer.start { recorded, _ in
            recorded.headers["authorization"] == "Bearer fresh"
                ? json(#"{"jsonrpc":"2.0","id":1,"result":{}}"#)
                : Response(status: .unauthorized, headers: [.wwwAuthenticate: #"Bearer error="invalid_token""#])
        }
        let authorizer = TestAuthorizer()
        let transport = AsyncHTTPClientTransport(endpoint: server.url, configuration: .init(authorizer: authorizer))
        let inbox = await Inbox(transport)
        try await transport.connect()
        try await transport.send(request(1, "tools/list"))
        await transport.disconnect()
        #expect(try await inbox.messages == [#"{"jsonrpc":"2.0","id":1,"result":{}}"#])
        #expect(server.requests.map { $0.headers["authorization"] } == ["Bearer stale", "Bearer fresh"])
        #expect(authorizer.challenges == [401])
        try await server.shutdown()
    }

    @Test("Credentials are refused for plain http to a remote host")
    func refusesInsecureEndpoint() async throws {
        let transport = AsyncHTTPClientTransport(
            endpoint: URL(string: "http://example.com/mcp")!, configuration: .init(authorizer: TestAuthorizer()))
        try await transport.connect()
        await #expect(throws: MCPError.self) { try await transport.send(request(1, "x")) }
        await transport.disconnect()
    }

    @Test("Lifecycle errors follow the Transport contract")
    func lifecycle() async throws {
        let transport = AsyncHTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:9/mcp")!)
        await #expect(throws: MCPError.notConnected) { try await transport.send(request(1, "x")) }
        try await transport.connect()
        await #expect(throws: MCPError.alreadyConnected) { try await transport.connect() }
        await transport.disconnect()
        await transport.disconnect()
        await #expect(throws: MCPError.connectionClosed) { try await transport.connect() }
        await #expect(throws: MCPError.connectionClosed) { try await transport.send(request(1, "x")) }
    }
}

private final class TestAuthorizer: HTTPClientAuthorizer {
    private let state = Mutex<(token: String, challenges: [Int])>(("stale", []))
    var challenges: [Int] { state.withLock { $0.challenges } }
    var maximumAuthorizationAttempts: Int { 2 }

    func authorizationHeaders(for url: URL, method: String) async throws -> [String: String] {
        ["Authorization": "Bearer \(state.withLock { $0.token })"]
    }

    func handleChallenge(_ challenge: HTTPAuthorizationChallenge, session: URLSession) async throws
        -> HTTPChallengeResult
    {
        state.withLock {
            $0.challenges.append(challenge.statusCode)
            $0.token = "fresh"
        }
        return .retry
    }
}

@Suite("AsyncHTTPClientTransport cancellation")
struct CancellationTests {
    @Test("abandonRequest closes the POST of a stateless request and reports it")
    func abandon() async throws {
        let open = Mutex<[AsyncStream<ByteBuffer>.Continuation]>([])
        let server = try await ScriptedServer.start { _, _ in
            // An event stream that ends only when the test ends it.
            let (stream, continuation) = AsyncStream<ByteBuffer>.makeStream()
            open.withLock { $0.append(continuation) }
            return Response(
                status: .ok, headers: [.contentType: "text/event-stream"],
                body: ResponseBody(asyncSequence: stream))
        }
        let transport = AsyncHTTPClientTransport(endpoint: server.url)
        try await transport.connect()
        await transport.didNegotiate(protocolVersion: Version.v2026_07_28)
        let send = Task { try await transport.send(request(5, "tools/call", version: "2026-07-28")) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await transport.abandonRequest(5))
        await #expect(throws: CancellationError.self) { try await send.value }
        // Before its POST, a request abandoned earlier is not sent at all.
        #expect(await transport.abandonRequest(6))
        await #expect(throws: CancellationError.self) {
            try await transport.send(request(6, "tools/call", version: "2026-07-28"))
        }
        #expect(server.requests.count == 1)
        await transport.disconnect()
        for continuation in open.withLock({ $0 }) { continuation.finish() }
        try await server.shutdown()
    }

    @Test("At a handshake revision abandonRequest leaves cancellation to the client's notification")
    func handshakeAbandon() async throws {
        let transport = AsyncHTTPClientTransport(endpoint: URL(string: "http://127.0.0.1:9/mcp")!)
        try await transport.connect()
        await transport.didNegotiate(protocolVersion: Version.v2025_11_25)
        #expect(await transport.abandonRequest(1) == false)
        await transport.disconnect()
    }
}
