// SPDX-License-Identifier: Apache-2.0
import Logging
import MCP
import ServiceLifecycle
import Synchronization

/// Runs an MCP `Server` on one transport as a swift-service-lifecycle `Service`.
///
/// The service starts the server when its service group runs it and stops it on
/// graceful shutdown or cancellation, so a `ServiceGroup` owns the server's
/// lifetime like any other service:
///
/// ```swift
/// let server = Server(name: "com.example/files", version: "1.0.0")
/// // ... register tools, resources and prompts ...
/// let mcp = MCPServerService(server: server, transport: StdioTransport())
/// let group = ServiceGroup(
///     configuration: .init(
///         services: [.init(service: mcp, successTerminationBehavior: .gracefullyShutdownGroup)],
///         gracefulShutdownSignals: [.sigterm, .sigint],
///         logger: logger))
/// try await group.run()
/// ```
///
/// - `run()` returns when the transport closes (for stdio, when the client
///   closes standard input), and after graceful shutdown once the server has
///   stopped. Give it `successTerminationBehavior: .gracefullyShutdownGroup` so
///   that a client going away ends the process; ServiceGroup's default treats a
///   service that returns on its own as an error.
/// - On graceful shutdown the server stops as `Server.stop()` does: open
///   `subscriptions/listen` streams end with their result, then the transport
///   disconnects. ServiceGroup shuts services down in reverse order, so list the
///   services the MCP handlers use (a database, an HTTP client) before this one.
/// - ``readiness`` reports where the run is, for readiness probes and for code
///   that must wait until the server serves.
///
/// A service runs once. The HTTP transports serve many servers; run those with
/// `MCPEndpointService` from `MCPHummingbird` instead.
public struct MCPServerService: Service, CustomStringConvertible {
    /// The server the service runs.
    public let server: Server
    /// Where the run is.
    public let readiness: MCPReadiness
    private let makeTransport: @Sendable () async throws -> any Transport
    private let logger: Logger?

    /// Creates a service that serves `server` on `transport`.
    ///
    /// - Parameters:
    ///   - server: A configured server that is not started.
    ///   - transport: A transport that is not connected; the server connects it.
    ///   - logger: Where start, stop and failures are logged, or `nil`.
    public init(server: Server, transport: any Transport, logger: Logger? = nil) {
        self.init(server: server, logger: logger) { transport }
    }

    /// Creates a service that makes its transport when it runs.
    ///
    /// Use this where making the transport opens a resource, so that it opens
    /// only once the service group runs.
    ///
    /// - Parameters:
    ///   - server: A configured server that is not started.
    ///   - logger: Where start, stop and failures are logged, or `nil`.
    ///   - makeTransport: Makes a transport that is not connected. An error
    ///     fails the run.
    public init(
        server: Server,
        logger: Logger? = nil,
        makeTransport: @escaping @Sendable () async throws -> any Transport
    ) {
        self.server = server
        self.readiness = MCPReadiness()
        self.makeTransport = makeTransport
        self.logger = logger
    }

    /// The service's name in ServiceGroup logs: `MCPServerService`.
    public var description: String { "MCPServerService" }

    private enum Event: Sendable {
        case serverEnded((any Error)?)
        case shutdownRequested
        case cancelled
    }

    /// Starts the server and serves until the transport closes, graceful shutdown
    /// or cancellation.
    ///
    /// - Throws: ``MCPServiceLifecycleError/alreadyRun`` on a second call; the
    ///   error making or connecting the transport threw; the error the server's
    ///   receive loop ended with; or `CancellationError` when the task running
    ///   the service is cancelled, after the server has stopped.
    public func run() async throws {
        guard readiness.begin() else { throw MCPServiceLifecycleError.alreadyRun }
        let transport: any Transport
        do {
            transport = try await makeTransport()
        } catch {
            logger?.error("MCP server transport could not be made", metadata: ["error": "\(error)"])
            readiness.finish(failed: true)
            throw error
        }

        // Set before the service first calls stop(). A start() that reaches the
        // server's actor after that stop() begins a new run, which this flag ends.
        let stopRequested = Flag()
        let server = self.server
        let readiness = self.readiness
        let logger = self.logger

        let outcome: Result<Void, any Error> = await withTaskGroup(of: Event.self) { group in
            group.addTask {
                if stopRequested.isSet { return .serverEnded(nil) }
                do {
                    try await server.start(transport: transport)
                    if stopRequested.isSet {
                        await server.stop()
                    } else {
                        readiness.markReady()
                        logger?.info("MCP server started")
                    }
                    try await server.waitUntilFinished()
                    return .serverEnded(nil)
                } catch {
                    return .serverEnded(error)
                }
            }
            group.addTask {
                do {
                    try await gracefulShutdown()
                    return .shutdownRequested
                } catch {
                    return .cancelled
                }
            }

            func stop() async {
                stopRequested.set()
                readiness.beginDrain()
                await server.stop()
            }

            switch await group.next() {
            case .serverEnded(let error)?:
                // The transport closed, the receive loop failed, or start failed.
                // Disconnect the transport; the server keeps it after a loop ends.
                group.cancelAll()
                await stop()
                _ = await group.next()
                if let error {
                    logger?.error("MCP server ended with an error", metadata: ["error": "\(error)"])
                    return .failure(error)
                }
                logger?.info("MCP server transport closed")
                return .success(())
            case .shutdownRequested?, .cancelled?, nil:
                let cancelled = Task.isCancelled
                await stop()
                var serverError: (any Error)?
                while let event = await group.next() {
                    // A start that stop() interrupted throws connectionClosed:
                    // part of stopping, not a failure.
                    if case .serverEnded(let error?) = event, !Self.isStopError(error) {
                        serverError = error
                    }
                }
                if let serverError {
                    logger?.error("MCP server ended with an error", metadata: ["error": "\(serverError)"])
                    return .failure(serverError)
                }
                logger?.info("MCP server stopped")
                return cancelled ? .failure(CancellationError()) : .success(())
            }
        }

        switch outcome {
        case .success:
            readiness.finish(failed: false)
        case .failure(let error):
            readiness.finish(failed: !(error is CancellationError))
            throw error
        }
    }

    private static func isStopError(_ error: any Error) -> Bool {
        if case .connectionClosed? = error as? MCPError { return true }
        return error is CancellationError
    }
}

/// A flag that is set once.
private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
