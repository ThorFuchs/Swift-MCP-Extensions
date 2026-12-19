// SPDX-License-Identifier: Apache-2.0
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Hummingbird
import MCP
import MCPHTTPEndpoint
import MCPHummingbird
import MCPServiceLifecycle
import ServiceLifecycle
import Testing

@Suite("MCPServiceLifecycle with MCPHummingbird")
struct HummingbirdIntegrationTests {
    @Test("One group runs an HTTP endpoint and a server on its own transport, with a readiness route")
    func sharedGroup() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let local = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost())) {
            await makeEchoServer()
        }
        let router = Router(context: MCPRequestContext.self)
        router.addMCPEndpoint(endpoint)
        router.get("readyz") { _, _ -> HTTPResponse.Status in
            local.readiness.isReady ? .ok : .serviceUnavailable
        }
        let (ports, portContinuation) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: router, server: .mcpHTTP1(),
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            services: [MCPEndpointService(endpoint)],
            onServerRunning: { channel in
                portContinuation.yield(channel.localAddress?.port ?? 0)
                portContinuation.finish()
            },
            logger: quietLogger)
        // The local server is listed first, so it stops after the HTTP application.
        let group = makeGroup([.init(service: local), .init(service: app)])
        let run = Task { try await group.run() }
        var portIterator = ports.makeAsyncIterator()
        let port = try #require(await portIterator.next())
        try await local.readiness.waitUntilReady()

        let base = URL(string: "http://127.0.0.1:\(port)")!
        let (_, readyz) = try await URLSession.shared.data(from: base.appendingPathComponent("readyz"))
        #expect((readyz as? HTTPURLResponse)?.statusCode == 200)

        #expect(try await eventually { await endpoint.handle(MCP.HTTPRequest(method: "GET")).statusCode != 503 })
        let httpClient = Client(name: "test", version: "1.0")
        try await httpClient.connect(transport: HTTPClientTransport(endpoint: base.appendingPathComponent("mcp")))
        let viaHTTP = try await httpClient.callTool(name: "echo", arguments: ["text": "http"])
        #expect(texts(viaHTTP.content) == ["http"])
        await httpClient.disconnect()

        let localClient = Client(name: "test", version: "1.0", configuration: .handshake)
        try await localClient.connect(transport: pair.client)
        let viaLocal = try await localClient.callTool(name: "echo", arguments: ["text": "local"])
        #expect(texts(viaLocal.content) == ["local"])

        await group.triggerGracefulShutdown()
        try await run.value
        #expect(local.readiness.state == .stopped)
        #expect(await endpoint.handle(MCP.HTTPRequest(method: "GET")).statusCode == 503)
        await localClient.disconnect()
    }
}
