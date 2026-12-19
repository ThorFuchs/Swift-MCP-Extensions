// SPDX-License-Identifier: Apache-2.0
import MCP
import MCPServiceLifecycle
import ServiceLifecycle
import Testing

@Suite("MCPServerService")
struct MCPServerServiceTests {
    @Test("Serves a client once ready, and stops on graceful shutdown")
    func servesAndStops() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        #expect(service.readiness.state == .idle)
        let group = makeGroup([.init(service: service)])
        let run = Task { try await group.run() }

        try await service.readiness.waitUntilReady()
        #expect(service.readiness.state == .ready)
        let client = Client(name: "test", version: "1.0", configuration: .handshake)
        try await client.connect(transport: pair.client)
        let result = try await client.callTool(name: "echo", arguments: ["text": "hello"])
        #expect(texts(result.content) == ["hello"])

        await group.triggerGracefulShutdown()
        try await run.value
        #expect(service.readiness.state == .stopped)
        // The server is stopped: the client's next request fails.
        await #expect(throws: (any Error).self) { _ = try await client.listTools() }
        await client.disconnect()
    }

    @Test("Returns when the client closes the transport, which can end the group")
    func clientCloses() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let log = EventLog()
        let group = makeGroup([
            .init(service: DependencyService(name: "db", log: log, observed: service.readiness)),
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup),
        ])
        let run = Task { try await group.run() }
        try await service.readiness.waitUntilReady()
        let client = Client(name: "test", version: "1.0", configuration: .handshake)
        try await client.connect(transport: pair.client)
        _ = try await client.listTools()
        await client.disconnect()

        try await run.value
        #expect(service.readiness.state == .stopped)
        #expect(log.all == ["db started", "db stopping, mcp stopped"])
    }

    @Test("With ServiceGroup's default behaviour, a closed transport is an error")
    func clientClosesDefaultBehaviour() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let group = makeGroup([.init(service: service)])
        let run = Task { try await group.run() }
        try await service.readiness.waitUntilReady()
        await pair.client.disconnect()
        await #expect(throws: ServiceGroupError.self) { try await run.value }
        #expect(service.readiness.state == .stopped)
    }

    @Test("Graceful shutdown stops the MCP server before the services listed before it")
    func reverseShutdownOrder() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let log = EventLog()
        let group = makeGroup([
            .init(service: DependencyService(name: "db", log: log, observed: service.readiness)),
            .init(service: service),
        ])
        let run = Task { try await group.run() }
        try await service.readiness.waitUntilReady()
        await group.triggerGracefulShutdown()
        try await run.value
        #expect(log.all == ["db started", "db stopping, mcp stopped"])
    }

    @Test("A transport that fails to connect fails the run and the readiness waiters")
    func connectFailure() async throws {
        let service = MCPServerService(server: await makeEchoServer(), transport: FailingTransport())
        let waiter = Task { try await service.readiness.waitUntilReady() }
        await #expect(throws: TransportFailure.self) { try await service.run() }
        #expect(service.readiness.state == .failed)
        // The waiter fails as the run drains, or as it ends if it waited later.
        let waited = await waiter.result
        #expect(throws: MCPServiceLifecycleError.self) { try waited.get() }
        await #expect(throws: MCPServiceLifecycleError.endedBeforeReady(.failed)) {
            try await service.readiness.waitUntilReady()
        }
    }

    @Test("An error making the transport fails the run")
    func makeTransportFailure() async throws {
        let service = MCPServerService(server: await makeEchoServer()) { throw TransportFailure() }
        await #expect(throws: TransportFailure.self) { try await service.run() }
        #expect(service.readiness.state == .failed)
    }

    @Test("The transport is made only when the service runs")
    func lazyTransport() async throws {
        let made = EventLog()
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer()) {
            made.append("made")
            return pair.server
        }
        #expect(made.all.isEmpty)
        let group = makeGroup([.init(service: service)])
        let run = Task { try await group.run() }
        try await service.readiness.waitUntilReady()
        #expect(made.all == ["made"])
        await group.triggerGracefulShutdown()
        try await run.value
    }

    @Test("Graceful shutdown while the transport connects ends the run cleanly")
    func shutdownWhileConnecting() async throws {
        let transport = StuckConnectTransport()
        let service = MCPServerService(server: await makeEchoServer(), transport: transport)
        let group = makeGroup([.init(service: service)])
        let run = Task { try await group.run() }
        var connecting = transport.connectingStream.makeAsyncIterator()
        _ = await connecting.next()
        #expect(service.readiness.state == .starting)
        await group.triggerGracefulShutdown()
        try await run.value
        #expect(service.readiness.state == .stopped)
        #expect(await transport.connectCalls == 1)
    }

    @Test("Graceful shutdown before the service runs ends the run without serving")
    func shutdownBeforeRun() async throws {
        for _ in 0..<20 {
            let pair = InMemoryTransport.makePair(logger: quietLogger)
            let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
            let group = makeGroup([.init(service: service)])
            await group.triggerGracefulShutdown()
            try await group.run()
            #expect(service.readiness.state == .stopped)
        }
    }

    @Test("Cancellation stops the server and throws CancellationError")
    func cancellation() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let run = Task { try await service.run() }
        try await service.readiness.waitUntilReady()
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(service.readiness.state == .stopped)
        // The server can serve again on a new transport.
        let again = InMemoryTransport.makePair(logger: quietLogger)
        try await service.server.start(transport: again.server)
        await service.server.stop()
    }

    @Test("A service runs once")
    func runsOnce() async throws {
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: await makeEchoServer(), transport: pair.server)
        let group = makeGroup([.init(service: service)])
        let run = Task { try await group.run() }
        try await service.readiness.waitUntilReady()
        await #expect(throws: MCPServiceLifecycleError.alreadyRun) { try await service.run() }
        #expect(service.readiness.state == .ready)
        await group.triggerGracefulShutdown()
        try await run.value
        await #expect(throws: MCPServiceLifecycleError.alreadyRun) { try await service.run() }
    }

    @Test("A server already started elsewhere fails the run")
    func serverAlreadyStarted() async throws {
        let server = await makeEchoServer()
        let other = InMemoryTransport.makePair(logger: quietLogger)
        try await server.start(transport: other.server)
        let pair = InMemoryTransport.makePair(logger: quietLogger)
        let service = MCPServerService(server: server, transport: pair.server)
        await #expect(throws: MCPError.alreadyConnected) { try await service.run() }
        #expect(service.readiness.state == .failed)
        await server.stop()
    }

    @Test("A cancelled readiness waiter returns at once")
    func cancelledWaiter() async throws {
        let service = MCPServerService(server: await makeEchoServer(), transport: FailingTransport())
        let waiter = Task { try await service.readiness.waitUntilReady() }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(service.readiness.state == .idle)
    }

    @Test("Repeated lifetimes start and stop cleanly")
    func repeatedLifetimes() async throws {
        let server = await makeEchoServer()
        for index in 0..<25 {
            let pair = InMemoryTransport.makePair(logger: quietLogger)
            let service = MCPServerService(server: server, transport: pair.server)
            let group = makeGroup([.init(service: service)])
            let run = Task { try await group.run() }
            try await service.readiness.waitUntilReady()
            let client = Client(name: "test", version: "1.0", configuration: .handshake)
            try await client.connect(transport: pair.client)
            let result = try await client.callTool(name: "echo", arguments: ["text": "\(index)"])
            #expect(texts(result.content) == ["\(index)"])
            await group.triggerGracefulShutdown()
            try await run.value
            await client.disconnect()
            #expect(service.readiness.state == .stopped)
        }
    }
}
