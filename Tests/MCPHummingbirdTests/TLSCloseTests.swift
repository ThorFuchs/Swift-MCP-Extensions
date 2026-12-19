// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import MCPHummingbird
import NIOSSL
import Testing

private func resource(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Resources"))
}

private func tlsConfiguration() throws -> TLSConfiguration {
    TLSConfiguration.makeServerConfiguration(
        certificateChain: try NIOSSLCertificate.fromPEMFile(try resource("test-cert.pem").path).map { .certificate($0) },
        privateKey: .privateKey(try NIOSSLPrivateKey(file: try resource("test-key.pem").path, format: .pem)))
}

private let python = ProcessInfo.processInfo.environment["MCP_TEST_PYTHON"] ?? "/usr/bin/python3"

/// Runs Resources/controlled_peer.py against `app`: it opens a 2026-07-28
/// `subscriptions/listen` stream over TLS, waits for the acknowledgement, and
/// keeps TCP open after the server's close_notify (`cooperate` also answers it).
/// Returns once the stream is acknowledged; `finished` completes when the peer exits.
private func startPeer(app: RunningApp, mode: String, directory: URL) async throws -> (Process, URL) {
    let input = directory.appendingPathComponent("input.json")
    try Data(
        #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
            .utf8
    ).write(to: input)
    let trace = directory.appendingPathComponent("peer.log")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: python)
    process.arguments = [
        "-B", try resource("controlled_peer.py").path, "--port", String(app.port),
        "--ca", try resource("test-cert.pem").path, "--input", input.path,
        "--output", directory.appendingPathComponent("output.txt").path, "--trace", trace.path,
        "--mode", mode, "--id", UUID().uuidString,
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    for _ in 0..<400 {
        if let log = try? String(contentsOf: trace, encoding: .ascii), log.contains("subscription.acknowledged") {
            return (process, trace)
        }
        if !process.isRunning { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    process.terminate()
    let log = (try? String(contentsOf: trace, encoding: .ascii)) ?? "no trace"
    Issue.record("The peer did not get the acknowledgement: \(log)")
    throw CancellationError()
}

@Suite("MCPHummingbird over TLS", .serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: python)))
struct TLSCloseTests {
    @Test("Graceful shutdown with an open TLS stream completes without NIOSSL's 5 s timeout")
    func closeCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let app = try await RunningApp.start(server: try .mcpTLS(tlsConfiguration: try tlsConfiguration()), tls: true)
        let (peer, trace) = try await startPeer(app: app, mode: "cooperate", directory: directory)
        let elapsed = try await app.shutdown()
        peer.waitUntilExit()
        let log = (try? String(contentsOf: trace, encoding: .ascii)) ?? ""
        #expect(elapsed < .seconds(3), "shutdown took \(elapsed); peer: \(log)")
        #expect(log.contains("server.close_notify.received"))
        #expect(log.contains("peer.exit.zero"))
    }

    /// Pins the upstream behaviour the builder works around. When this fails,
    /// NIOSSL or Hummingbird completes the close itself, and the workaround in
    /// `HTTPServerBuilder.mcpTLS` can go.
    @Test("Without the workaround, the same shutdown waits for NIOSSL's timeout")
    func upstreamStillWaits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let app = try await RunningApp.start(
            server: try .tls(.mcpHTTP1(), tlsConfiguration: try tlsConfiguration()), tls: true)
        let (peer, _) = try await startPeer(app: app, mode: "cooperate", directory: directory)
        let elapsed = try await app.shutdown()
        peer.waitUntilExit()
        #expect(elapsed >= .seconds(4.5), "shutdown took \(elapsed)")
    }
}
