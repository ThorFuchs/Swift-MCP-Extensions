// SPDX-License-Identifier: Apache-2.0
import MCPObservability
import Testing

@Suite("NetworkTransport")
struct NetworkTransportTests {
    @Test("The presets carry the OpenTelemetry values")
    func presets() {
        let values: [MCPTelemetry.NetworkTransport] = [.tcp, .udp, .pipe, .unix, .quic]
        #expect(values.map(\.rawValue) == ["tcp", "udp", "pipe", "unix", "quic"])
        #expect(values.map(\.description) == values.map(\.rawValue))
        #expect(MCPTelemetry.NetworkTransport(rawValue: "pipe") == .pipe)
        #expect(MCPTelemetry.Configuration(networkTransport: .quic).networkTransport == .quic)
        #expect(MCPTelemetry.Configuration().networkTransport == nil)
    }
}
