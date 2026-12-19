// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import MCP
@testable import MCPHTTPEndpoint
import Testing

@Suite("MCPHummingbird over HTTP")
struct HummingbirdEndpointTests {
    @Test("A client of each era calls a tool", arguments: [Client.ProtocolMode.handshake, .automatic])
    func callTool(mode: Client.ProtocolMode) async throws {
        let app = try await RunningApp.start()
        let client = Client(name: "test", version: "1.0", configuration: Client.Configuration(protocolMode: mode))
        try await client.connect(transport: HTTPClientTransport(endpoint: app.url))
        #expect(await client.connectionInfo?.isStateless == (mode != .handshake))
        let tools = try await client.listTools().tools
        #expect(tools.map(\.name) == ["echo"])
        let result = try await client.callTool(name: "echo", arguments: ["text": "hello"])
        #expect(texts(result.content) == ["hello"])
        await client.disconnect()
        try await app.shutdown()
    }

    @Test("A handshake session's streams end when its client disconnects, and the idle session is reaped")
    func sessionLifecycle() async throws {
        let app = try await RunningApp.start {
            $0.sessionIdleTimeout = .milliseconds(50)
            
        }
        let client = Client(name: "test", version: "1.0", configuration: .handshake)
        try await client.connect(transport: HTTPClientTransport(endpoint: app.url))
        _ = try await client.listTools()
        #expect(await app.endpoint.activity.sessions == 1)
        await client.disconnect()
        var activity = await app.endpoint.activity
        for _ in 0..<250 where activity.inFlight != 0 {
            try await Task.sleep(for: .milliseconds(20))
            activity = await app.endpoint.activity
        }
        #expect(activity.inFlight == 0)
        try await Task.sleep(for: .milliseconds(100))
        await app.endpoint.reapIdleSessions()
        #expect(await app.endpoint.activity.sessions == 0)
        try await app.shutdown()
    }

    @Test("Bodies above the limit are refused with 413")
    func bodyLimit() async throws {
        let app = try await RunningApp.start()
        var request = URLRequest(url: app.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(repeating: 0x20, count: (4 << 20) + 1)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 413)
        try await app.shutdown()
    }

    @Test("A foreign Origin is refused")
    func foreignOrigin() async throws {
        let app = try await RunningApp.start()
        var request = URLRequest(url: app.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"x","version":"1"}}}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 403)
        #expect(await app.endpoint.activity.sessions == 0)
        try await app.shutdown()
    }

    private static func card(endpointPath: String = "/mcp") throws -> ServerCardResponder {
        try ServerCardResponder(
            card: ServerCard(
                name: "com.example/echo", version: "1.0.0", description: "Echoes text.",
                remotes: [.init(type: .streamableHTTP, url: "https://example.com/mcp")]),
            endpointPath: endpointPath)
    }

    private static func send(_ method: String, to url: URL, headers: [String: String] = [:]) async throws
        -> (Data, HTTPURLResponse)
    {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        // No cache: on Apple platforms a cached GET would turn a 304 into a 200
        // and answer HEAD with the cached body.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
    }

    @Test("The server card is served next to the endpoint, with caching and CORS")
    func serverCard() async throws {
        let app = try await RunningApp.start(serverCard: try Self.card())
        let cardURL = app.url.appendingPathComponent("server-card")

        let (body, response) = try await Self.send("GET", to: cardURL)
        #expect(response.statusCode == 200)
        #expect(response.value(forHTTPHeaderField: "Content-Type") == ServerCard.mediaType)
        #expect(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
        let decoded = try JSONDecoder().decode(ServerCard.self, from: body)
        #expect(decoded.name == "com.example/echo")
        let etag = try #require(response.value(forHTTPHeaderField: "ETag"))

        let (_, notModified) = try await Self.send("GET", to: cardURL, headers: ["If-None-Match": etag])
        #expect(notModified.statusCode == 304)

        let (headBody, head) = try await Self.send("HEAD", to: cardURL)
        #expect(head.statusCode == 200)
        #expect(headBody.isEmpty)

        let (_, preflight) = try await Self.send("OPTIONS", to: cardURL)
        #expect(preflight.statusCode == 204)
        try await app.shutdown()
    }

    @Test("A card for another endpoint path is not served")
    func serverCardForAnotherPath() async throws {
        let app = try await RunningApp.start(serverCard: try Self.card(endpointPath: "/other"))
        let (_, response) = try await Self.send("GET", to: app.url.appendingPathComponent("server-card"))
        #expect(response.statusCode == 404)
        try await app.shutdown()
    }

    @Test("Without a card, the card path is not routed")
    func noServerCard() async throws {
        let app = try await RunningApp.start()
        let (_, response) = try await Self.send("GET", to: app.url.appendingPathComponent("server-card"))
        #expect(response.statusCode == 404)
        try await app.shutdown()
    }
}

@Suite("MCPHTTPEndpoint routing")
struct EndpointRoutingTests {
    private func initialize() -> HTTPRequest {
        HTTPRequest(
            method: "POST",
            headerFields: [
                (name: "Content-Type", value: "application/json"),
                (name: "Accept", value: "application/json, text/event-stream"),
                (name: "Host", value: "localhost"),
            ],
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"x","version":"1"}}}"#.utf8),
            path: "/mcp")
    }

    @Test("Requests before start and after stop get 503")
    func notRunning() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost())) { await makeEchoServer() }
        #expect(await endpoint.handle(initialize()).statusCode == 503)
        try await endpoint.start()
        await endpoint.stop()
        #expect(await endpoint.handle(initialize()).statusCode == 503)
    }

    @Test("Sessions above the limit are refused with 503")
    func sessionLimit() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost(), maximumSessions: 2)) {
            await makeEchoServer()
        }
        try await endpoint.start()
        var statuses: [Int] = []
        for _ in 0..<3 {
            let response = await endpoint.handle(initialize())
            statuses.append(response.statusCode)
            if case .stream(let events) = response.body {
                // Read the initialize response, then let the stream end.
                for try await _ in events {}
            }
        }
        #expect(statuses == [200, 200, 503])
        #expect(await endpoint.activity.sessions == 2)
        await endpoint.stop()
    }

    @Test("Idle sessions are closed by the reaper")
    func idleReaping() async throws {
        let endpoint = MCPHTTPEndpoint(
            configuration: .init(originValidator: .localhost(), sessionIdleTimeout: .milliseconds(50), reapInterval: .seconds(3600))
        ) { await makeEchoServer() }
        try await endpoint.start()
        if case .stream(let events) = await endpoint.handle(initialize()).body {
            for try await _ in events {}
        }
        #expect(await endpoint.activity.sessions == 1)
        try await Task.sleep(for: .milliseconds(120))
        await endpoint.reapIdleSessions()
        #expect(await endpoint.activity.sessions == 0)
        await endpoint.stop()
    }

    @Test("A stateless-only endpoint refuses handshake requests")
    func statelessOnly() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost(), eras: .statelessOnly)) {
            await makeEchoServer()
        }
        try await endpoint.start()
        #expect(await endpoint.handle(initialize()).statusCode == 400)
        #expect(await endpoint.activity.sessions == 0)
        await endpoint.stop()
    }

    @Test("DELETE ends a session")
    func deleteEndsSession() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost())) { await makeEchoServer() }
        try await endpoint.start()
        let response = await endpoint.handle(initialize())
        let id = try #require(response.headers.first { $0.key.lowercased() == "mcp-session-id" }?.value)
        if case .stream(let events) = response.body {
            for try await _ in events {}
        }
        #expect(await endpoint.activity.sessions == 1)
        let delete = HTTPRequest(
            method: "DELETE",
            headerFields: [
                (name: "Mcp-Session-Id", value: id), (name: "Host", value: "localhost"),
                (name: "MCP-Protocol-Version", value: "2025-11-25"),
            ],
            path: "/mcp")
        #expect(await endpoint.handle(delete).statusCode == 200)
        #expect(await endpoint.activity.sessions == 0)
        await endpoint.stop()
    }

    @Test("Unknown session ids get 404")
    func unknownSession() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost())) { await makeEchoServer() }
        try await endpoint.start()
        let request = HTTPRequest(
            method: "POST", headerFields: [(name: "Mcp-Session-Id", value: "nope"), (name: "Host", value: "localhost")],
            body: Data("{}".utf8), path: "/mcp")
        #expect(await endpoint.handle(request).statusCode == 404)
        await endpoint.stop()
    }
}
