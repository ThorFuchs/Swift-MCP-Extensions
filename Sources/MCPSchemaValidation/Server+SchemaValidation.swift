// SPDX-License-Identifier: Apache-2.0
import MCP

/// How a server answers calls that fail schema validation.
public struct ToolValidationPolicy: Sendable, Hashable {
    /// What the client gets when arguments do not match the `inputSchema`.
    public enum ArgumentFailure: Sendable, Hashable {
        /// A tool error result (`isError: true`) that names the failing
        /// keywords, so the model can correct its call. The MCP specification
        /// (2025-11-25 and later) asks for this.
        case toolError
        /// A JSON-RPC `invalid params` error (-32602), as earlier revisions did.
        case invalidParams
    }

    /// What the client gets when the handler's `structuredContent` does not
    /// match the `outputSchema`.
    public enum ResultFailure: Sendable, Hashable {
        /// A JSON-RPC internal error: the server broke its own contract.
        case internalError
        /// A tool error result (`isError: true`) that names the failing keywords.
        case toolError
    }

    /// What the client gets when arguments do not match the `inputSchema`.
    /// Default ``ArgumentFailure/toolError``.
    public var onInvalidArguments: ArgumentFailure
    /// What the client gets when a result does not match the `outputSchema`.
    /// Default ``ResultFailure/internalError``.
    public var onInvalidResult: ResultFailure

    /// Creates a policy.
    ///
    /// - Parameters:
    ///   - onInvalidArguments: See ``onInvalidArguments``.
    ///   - onInvalidResult: See ``onInvalidResult``.
    public init(onInvalidArguments: ArgumentFailure = .toolError, onInvalidResult: ResultFailure = .internalError) {
        self.onInvalidArguments = onInvalidArguments
        self.onInvalidResult = onInvalidResult
    }
}

extension Server {
    /// Registers a tool whose arguments and structured results are checked
    /// against its schemas.
    ///
    /// The schemas are compiled once, here. Before each call, the arguments
    /// are checked against `inputSchema`; the handler only runs when they
    /// conform. After each successful call of a tool with an `outputSchema`,
    /// the result's `structuredContent` is checked; error results, input
    /// requests and task handles are passed through unchecked. Arguments the
    /// validator cannot evaluate (for example, because they exceed its work
    /// limits) are refused like invalid ones.
    ///
    /// Otherwise this behaves like the SDK's
    /// `addTool(_:handler:)`, which it calls.
    ///
    /// - Parameters:
    ///   - tool: The tool definition exposed in `tools/list`.
    ///   - validator: The schema engine, such as ``SwiftJSONSchemaValidator``.
    ///   - policy: How invalid calls and results are answered.
    ///   - handler: Receives the checked arguments (empty when omitted).
    /// - Throws: ``ToolSchemaValidationError/unusableSchema(tool:kind:reason:)``
    ///   when a schema cannot be compiled. Nothing is registered then.
    @discardableResult
    public func addTool(
        _ tool: Tool,
        validatingWith validator: some ToolSchemaValidator,
        policy: ToolValidationPolicy = .init(),
        handler: @escaping @Sendable ([String: Value], HandlerContext) async throws -> CallTool.Result
    ) throws -> ToolRegistration {
        let validation = try ToolSchemaValidation(tool: tool, validator: validator)
        return addTool(validation, policy: policy, handler: handler)
    }

    /// Registers a tool with schemas that are already compiled.
    ///
    /// See ``addTool(_:validatingWith:policy:handler:)``.
    @discardableResult
    public func addTool(
        _ validation: ToolSchemaValidation,
        policy: ToolValidationPolicy = .init(),
        handler: @escaping @Sendable ([String: Value], HandlerContext) async throws -> CallTool.Result
    ) -> ToolRegistration {
        addTool(validation.tool) { arguments, context in
            try await ValidatedToolCall.run(validation, policy: policy, arguments: arguments) {
                try await handler(arguments, context)
            }
        }
    }
}

/// The checks around one call, apart from `Server` so they can be tested directly.
enum ValidatedToolCall {
    static func run(
        _ validation: ToolSchemaValidation,
        policy: ToolValidationPolicy,
        arguments: [String: Value],
        body: () async throws -> CallTool.Result
    ) async throws -> CallTool.Result {
        let name = validation.tool.name
        let argumentFailure: String?
        do {
            let verdict = try validation.validateArguments(arguments)
            argumentFailure = verdict.isValid
                ? nil : ToolSchemaValidationError.invalidArguments(tool: name, issues: verdict.issues).description
        } catch let error as CancellationError {
            throw error
        } catch {
            argumentFailure = "The arguments of tool \(name) could not be validated: \(error)"
        }
        if let argumentFailure {
            switch policy.onInvalidArguments {
            case .toolError: return .error(argumentFailure)
            case .invalidParams: throw MCPError.invalidParams(argumentFailure)
            }
        }

        let result = try await body()

        let resultFailure: String?
        do {
            try validation.requireValidResult(result)
            resultFailure = nil
        } catch let error as CancellationError {
            throw error
        } catch let error as ToolSchemaValidationError {
            resultFailure = error.description
        } catch {
            resultFailure = "The result of tool \(name) could not be validated: \(error)"
        }
        guard let resultFailure else { return result }
        switch policy.onInvalidResult {
        case .internalError: throw MCPError.internalError(resultFailure)
        case .toolError: return .error(resultFailure)
        }
    }
}
