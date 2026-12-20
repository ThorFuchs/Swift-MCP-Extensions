// SPDX-License-Identifier: Apache-2.0
import MCP
import MCPHTTPEndpoint
import Testing

@Suite("MCPHTTPEndpoint values")
struct EndpointValueTests {
    @Test("A second start throws alreadyStarted")
    func secondStart() async throws {
        let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost())) {
            Server(name: "values", version: "1")
        }
        try await endpoint.start()
        let error = await #expect(throws: MCPHTTPEndpointError.self) { try await endpoint.start() }
        #expect(error?.code == .alreadyStarted)
        #expect(error == .alreadyStarted)
        #expect(error?.description == "alreadyStarted: The endpoint was already started")
        await endpoint.stop()
    }

    @Test("Protocol eras compare and describe themselves")
    func protocolEras() {
        let eras: [MCPHTTPEndpoint.ProtocolEras] = [.all, .statelessOnly, .handshakeOnly]
        #expect(Set(eras).count == 3)
        #expect(eras.map(\.description) == ["all", "statelessOnly", "handshakeOnly"])
        #expect(MCPHTTPEndpoint.Configuration(originValidator: .localhost()).eras == .all)
    }
}
