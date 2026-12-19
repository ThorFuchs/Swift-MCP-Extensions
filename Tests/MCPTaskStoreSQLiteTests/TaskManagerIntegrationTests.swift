// SPDX-License-Identifier: Apache-2.0
// Built only with the `SQLite` package trait.
#if SQLite
import Foundation
import MCP
import Testing

@testable import MCPTaskStoreSQLite

private let bothEras: [Client.ProtocolMode] = [.handshake, .automatic]

/// A server whose `report` tool runs as a task; `hold` keeps the task working
/// until the server goes away.
private func makeServer(mode: Client.ProtocolMode, tasks: TaskManager) async -> Server {
    let server = Server(
        name: "reports", version: "1.0.0", capabilities: [.tools],
        configuration: mode == .handshake ? .handshake : .default)
    await server.serveTasks(with: tasks)
    await server.setHandler(for: ListTools.self) { _, _ in
        [
            Tool(name: "report", description: "Builds a report", inputSchema: ["type": "object"], execution: .taskOptional),
            Tool(name: "hold", description: "Never finishes", inputSchema: ["type": "object"], execution: .taskOptional),
        ]
    }
    await server.setHandler(for: CallTool.self) { params, context in
        try await context.runAsTask { task in
            await task.setStatusMessage("Collecting data")
            if params.name == "hold" {
                try await Task.sleep(for: .seconds(3600))
            }
            return .text("Report")
        }
    }
    return server
}

private func connect(_ server: Server, mode: Client.ProtocolMode) async throws -> Client {
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(
        name: "test", version: "1.0",
        configuration: [
            mode == .handshake ? .handshake : .automatic,
            .tasks(minimumPollInterval: .milliseconds(10), defaultPollInterval: .milliseconds(10), augmentation: .whenSupported),
        ])
    try await client.connect(transport: clientTransport)
    _ = try await client.listTools()
    return client
}

private func texts(_ content: [ContentBlock]) -> [String] {
    content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }
}

@Suite("SQLiteTaskStore with TaskManager")
struct TaskManagerIntegrationTests {
    @Test("A tool call runs as a task kept in SQLite", arguments: bothEras)
    func taskRoundTrip(mode: Client.ProtocolMode) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await SQLiteTaskStore.open(path: directory.appendingPathComponent("tasks.sqlite").path)
        let server = await makeServer(
            mode: mode, tasks: TaskManager(store: store, configuration: [.pollInterval(.milliseconds(10))]))
        let client = try await connect(server, mode: mode)

        switch try await client.submitToolCall(name: "report") {
        case .completed:
            Issue.record("Expected the call to run as a task")
        case .task(let task):
            let result = try await task.result()
            #expect(texts(result.content) == ["Report"])
            let stored = try #require(try await store.record(id: task.id))
            #expect(stored.status == .completed)
            #expect(stored.result != nil)
        }
        await client.disconnect()
        await server.stop()
        await store.close()
    }

    @Test("A task that was working when the server stopped is failed after a restart", arguments: bothEras)
    func taskFailsAfterRestart(mode: Client.ProtocolMode) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("tasks.sqlite").path

        let firstStore = try await SQLiteTaskStore.open(path: path)
        let firstServer = await makeServer(mode: mode, tasks: TaskManager(store: firstStore))
        let firstClient = try await connect(firstServer, mode: mode)
        let taskID: String
        switch try await firstClient.submitToolCall(name: "hold") {
        case .completed:
            Issue.record("Expected the call to run as a task")
            return
        case .task(let task):
            taskID = task.id
            #expect(try await task.snapshot().status == .working)
        }
        await firstClient.disconnect()
        await firstServer.stop()
        await firstStore.close()

        let secondStore = try await SQLiteTaskStore.open(path: path)
        let secondServer = await makeServer(mode: mode, tasks: TaskManager(store: secondStore))
        let secondClient = try await connect(secondServer, mode: mode)
        let snapshot = try await secondClient.taskHandle(id: taskID).snapshot()
        #expect(snapshot.status == .failed)
        await secondClient.disconnect()
        await secondServer.stop()
        await secondStore.close()
    }
}
#endif
