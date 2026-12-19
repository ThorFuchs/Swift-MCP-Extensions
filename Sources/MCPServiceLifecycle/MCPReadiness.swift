// SPDX-License-Identifier: Apache-2.0
import Synchronization

/// Where an ``MCPServerService`` is in its one run.
///
/// Only the service changes the state; holders of the value can read it and
/// wait for it, for example to answer a readiness probe. It is local process
/// state, never an MCP capability.
public final class MCPReadiness: Sendable {
    /// The states of a run, in the order they occur.
    public enum State: Sendable, Hashable, CustomStringConvertible {
        /// The service has not run yet.
        case idle
        /// The service is making the transport and starting the server.
        case starting
        /// The server is started and serves its transport.
        case ready
        /// The service is stopping the server.
        case draining
        /// The run ended without an error.
        case stopped
        /// The run ended with an error.
        case failed

        /// The state's name, such as `ready`.
        public var description: String {
            switch self {
            case .idle: "idle"
            case .starting: "starting"
            case .ready: "ready"
            case .draining: "draining"
            case .stopped: "stopped"
            case .failed: "failed"
            }
        }

        /// `true` for ``stopped`` and ``failed``.
        public var isFinal: Bool { self == .stopped || self == .failed }
    }

    private struct Storage {
        var state = State.idle
        var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        var nextWaiter = 0
    }

    private let storage = Mutex(Storage())

    init() {}

    /// The current state.
    public var state: State { storage.withLock { $0.state } }

    /// `true` while the server is started and not yet stopping.
    public var isReady: Bool { state == .ready }

    /// Waits until the server is started.
    ///
    /// Returns at once if it is ready now.
    ///
    /// - Throws: ``MCPServiceLifecycleError/endedBeforeReady(_:)`` when the run
    ///   reaches draining, stopped or failed without having been ready, or has
    ///   ended already; `CancellationError` when the waiting task is cancelled.
    public func waitUntilReady() async throws {
        let id = storage.withLock { storage -> Int in
            defer { storage.nextWaiter += 1 }
            return storage.nextWaiter
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = storage.withLock { storage in
                    switch storage.state {
                    case .ready: return .success(())
                    case .idle, .starting:
                        if Task.isCancelled { return .failure(CancellationError()) }
                        storage.waiters[id] = continuation
                        return nil
                    case .draining, .stopped, .failed:
                        return .failure(MCPServiceLifecycleError.endedBeforeReady(storage.state))
                    }
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let waiter = storage.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    // MARK: Transitions, for MCPServerService only

    /// Moves from idle to starting; `false` if the service ran before.
    func begin() -> Bool {
        storage.withLock { storage in
            guard storage.state == .idle else { return false }
            storage.state = .starting
            return true
        }
    }

    func markReady() {
        transition(to: .ready) { $0 == .starting }
    }

    func beginDrain() {
        transition(to: .draining) { $0 == .starting || $0 == .ready }
    }

    func finish(failed: Bool) {
        transition(to: failed ? .failed : .stopped) { !$0.isFinal }
    }

    private func transition(to next: State, if allowed: (State) -> Bool) {
        let (waiters, outcome) = storage.withLock {
            storage -> ([CheckedContinuation<Void, any Error>], Result<Void, any Error>?) in
            guard allowed(storage.state) else { return ([], nil) }
            storage.state = next
            guard next != .starting else { return ([], nil) }
            let waiters = Array(storage.waiters.values)
            storage.waiters.removeAll()
            let outcome: Result<Void, any Error> =
                next == .ready ? .success(()) : .failure(MCPServiceLifecycleError.endedBeforeReady(next))
            return (waiters, outcome)
        }
        if let outcome {
            for waiter in waiters { waiter.resume(with: outcome) }
        }
    }
}

/// Errors from ``MCPServerService`` and ``MCPReadiness``.
public enum MCPServiceLifecycleError: Error, Hashable, Sendable {
    /// ``MCPServerService/run()`` was called a second time. A service runs once;
    /// make a new one, with a new transport, to serve again.
    case alreadyRun
    /// The run reached the given state without the server having been ready.
    case endedBeforeReady(MCPReadiness.State)
}
