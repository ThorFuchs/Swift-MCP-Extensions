// SPDX-License-Identifier: Apache-2.0
import MCPHTTPEndpoint
import ServiceLifecycle

/// Runs an ``MCPHTTPEndpoint`` as a service: starts it when the service group
/// runs, and stops its servers and sessions on graceful shutdown.
///
/// Add it to the Hummingbird application's `services`, so the endpoint is ready
/// when the application accepts requests.
public struct MCPEndpointService: Service {
    /// The endpoint the service runs.
    public let endpoint: MCPHTTPEndpoint

    /// Creates the service.
    ///
    /// - Parameter endpoint: The endpoint to start and stop.
    public init(_ endpoint: MCPHTTPEndpoint) {
        self.endpoint = endpoint
    }

    /// Starts the endpoint, waits for graceful shutdown or cancellation, then stops it.
    public func run() async throws {
        try await endpoint.start()
        try? await gracefulShutdown()
        await endpoint.stop()
    }
}
