// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP
import MCPAsyncHTTPClientTransport
import MCPHTTPEndpoint
import Testing

@Suite("AsyncHTTPClientTransport against the official server")
struct EndpointTests {
    @Test(
        "A client of each era calls a tool",
        arguments: [Client.ProtocolMode.handshake, .automatic, .stateless(version: Version.v2026_07_28)])
    func callTool(mode: Client.ProtocolMode) async throws {
        let server = try await EndpointServer.start()
        let client = Client(name: "test", version: "1.0", configuration: Client.Configuration(protocolMode: mode))
        try await client.connect(transport: AsyncHTTPClientTransport(endpoint: server.url))
        #expect(await client.connectionInfo?.isStateless == (mode != .handshake))
        #expect(try await client.listTools().tools.map(\.name).sorted() == ["echo", "wait"])
        let result = try await client.callTool(name: "echo", arguments: ["text": "hello"])
        #expect(texts(result.content) == ["hello"])
        await client.disconnect()
        try await server.running.shutdown()
    }

    @Test("A handshake session opens its GET stream and ends with DELETE at disconnect")
    func sessionLifecycle() async throws {
        let server = try await EndpointServer.start()
        let client = Client(name: "test", version: "1.0", configuration: .init(protocolMode: .handshake))
        try await client.connect(transport: AsyncHTTPClientTransport(endpoint: server.url))
        _ = try await client.listTools()
        #expect(await server.endpoint.activity.sessions == 1)
        // The GET stream stays open.
        #expect(try await server.waitFor { $0.inFlight == 1 }.inFlight == 1)
        await client.disconnect()
        // DELETE ends the session at once, without the reaper.
        let activity = try await server.waitFor { $0.sessions == 0 && $0.inFlight == 0 }
        #expect(activity.sessions == 0)
        #expect(activity.inFlight == 0)
        try await server.running.shutdown()
    }

    @Test("Cancelling a call at 2026-07-28 ends it at once", arguments: [true, false])
    func cancellation(ours: Bool) async throws {
        let server = try await EndpointServer.start()
        let client = Client(
            name: "test", version: "1.0",
            configuration: .init(protocolMode: .stateless(version: Version.v2026_07_28)))
        let transport: any Transport = ours
            ? AsyncHTTPClientTransport(endpoint: server.url) : HTTPClientTransport(endpoint: server.url)
        try await client.connect(transport: transport)
        let call = Task { try await client.callTool(name: "wait") }
        try await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock()
        let start = clock.now
        call.cancel()
        await #expect(throws: (any Error).self) { try await call.value }
        #expect(clock.now - start < .seconds(2))
        await client.disconnect()
        try await server.running.shutdown()
    }

    @Test("A client-owned HTTPClient stays usable after disconnect")
    func sharedClient() async throws {
        let server = try await EndpointServer.start()
        for _ in 0..<2 {
            let client = Client(name: "test", version: "1.0")
            try await client.connect(transport: AsyncHTTPClientTransport(endpoint: server.url, httpClient: .shared))
            let result = try await client.callTool(name: "echo", arguments: ["text": "again"])
            #expect(texts(result.content) == ["again"])
            await client.disconnect()
        }
        try await server.running.shutdown()
    }
}
