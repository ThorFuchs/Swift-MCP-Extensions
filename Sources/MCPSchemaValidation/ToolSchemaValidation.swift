// SPDX-License-Identifier: Apache-2.0
import MCP

/// Which schema of a tool a check or failure concerns.
public enum ToolSchemaKind: String, Sendable, Hashable {
    /// The tool's `inputSchema`, which its arguments must match.
    case input = "inputSchema"
    /// The tool's `outputSchema`, which its `structuredContent` must match.
    case output = "outputSchema"
}

/// A failure of tool schema validation.
///
/// Match on ``code``; new codes can be added in a minor release, so a `switch` over
/// codes needs a `default` branch.
public struct ToolSchemaValidationError: Error, Sendable, Hashable, CustomStringConvertible {
    /// What went wrong.
    public struct Code: Hashable, Sendable, CustomStringConvertible {
        private enum Value: Hashable, Sendable {
            case unusableSchema, invalidArguments, missingStructuredContent, invalidStructuredContent
        }
        private let value: Value
        private init(_ value: Value) { self.value = value }

        /// The tool's schema cannot be compiled by the validator.
        public static let unusableSchema = Code(.unusableSchema)
        /// The arguments do not conform to the tool's `inputSchema`.
        public static let invalidArguments = Code(.invalidArguments)
        /// A successful result of a tool with an `outputSchema` has no `structuredContent`.
        public static let missingStructuredContent = Code(.missingStructuredContent)
        /// The result's `structuredContent` does not conform to the tool's `outputSchema`.
        public static let invalidStructuredContent = Code(.invalidStructuredContent)

        /// The code's name, such as `invalidArguments`.
        public var description: String { "\(value)" }
    }

    /// What went wrong.
    public var code: Code
    /// The tool's name.
    public var tool: String
    /// The schema concerned.
    public var kind: ToolSchemaKind
    /// The failing keywords, for ``Code/invalidArguments`` and
    /// ``Code/invalidStructuredContent``; otherwise empty.
    public var issues: [SchemaValidationIssue]
    /// Why the schema cannot be used, for ``Code/unusableSchema``; otherwise `nil`.
    public var reason: String?

    /// Creates an error.
    ///
    /// - Parameters:
    ///   - code: What went wrong.
    ///   - tool: The tool's name.
    ///   - kind: The schema concerned.
    ///   - issues: The failing keywords.
    ///   - reason: Why the schema cannot be used.
    public init(
        _ code: Code, tool: String, kind: ToolSchemaKind, issues: [SchemaValidationIssue] = [], reason: String? = nil
    ) {
        self.code = code
        self.tool = tool
        self.kind = kind
        self.issues = issues
        self.reason = reason
    }

    /// The tool's `kind` schema cannot be compiled by the validator, for `reason`.
    ///
    /// - Returns: An error with the code ``Code/unusableSchema``.
    public static func unusableSchema(tool: String, kind: ToolSchemaKind, reason: String) -> Self {
        Self(.unusableSchema, tool: tool, kind: kind, reason: reason)
    }

    /// The arguments do not conform to the tool's `inputSchema`.
    ///
    /// - Returns: An error with the code ``Code/invalidArguments``.
    public static func invalidArguments(tool: String, issues: [SchemaValidationIssue]) -> Self {
        Self(.invalidArguments, tool: tool, kind: .input, issues: issues)
    }

    /// A successful result of a tool with an `outputSchema` has no `structuredContent`.
    ///
    /// - Returns: An error with the code ``Code/missingStructuredContent``.
    public static func missingStructuredContent(tool: String) -> Self {
        Self(.missingStructuredContent, tool: tool, kind: .output)
    }

    /// The result's `structuredContent` does not conform to the tool's `outputSchema`.
    ///
    /// - Returns: An error with the code ``Code/invalidStructuredContent``.
    public static func invalidStructuredContent(tool: String, issues: [SchemaValidationIssue]) -> Self {
        Self(.invalidStructuredContent, tool: tool, kind: .output, issues: issues)
    }

    /// A message that names the tool, the schema and the failing keywords.
    public var description: String {
        switch code {
        case .unusableSchema:
            "The \(kind.rawValue) of tool \(tool) cannot be used: \(reason ?? "unknown reason")"
        case .invalidArguments:
            "The arguments of tool \(tool) do not match its inputSchema" + Self.list(issues)
        case .missingStructuredContent:
            "The result of tool \(tool) has no structuredContent, but the tool declares an outputSchema"
        default:
            "The structuredContent of tool \(tool) does not match its \(kind.rawValue)" + Self.list(issues)
        }
    }

    static func list(_ issues: [SchemaValidationIssue], limit: Int = 8) -> String {
        guard !issues.isEmpty else { return "." }
        let shown = issues.prefix(limit).map(\.description).joined(separator: "; ")
        return ": " + shown + (issues.count > limit ? "; and \(issues.count - limit) more." : ".")
    }
}

/// A tool's input and output schemas, compiled once and checked many times.
///
/// Build one per tool definition, on the server when the tool is registered
/// and on the client after `tools/list`. It is immutable and `Sendable`.
public struct ToolSchemaValidation: Sendable {
    /// The tool whose schemas this checks.
    public let tool: Tool
    private let input: any CompiledToolSchema
    private let output: (any CompiledToolSchema)?

    /// Compiles the tool's `inputSchema` and, when present, its `outputSchema`.
    ///
    /// - Throws: ``ToolSchemaValidationError/Code/unusableSchema``
    ///   when the validator cannot compile a schema.
    public init(tool: Tool, validator: some ToolSchemaValidator) throws {
        self.tool = tool
        self.input = try Self.compile(tool.inputSchema, tool: tool.name, kind: .input, validator: validator)
        self.output = try tool.outputSchema.map {
            try Self.compile($0, tool: tool.name, kind: .output, validator: validator)
        }
    }

    private static func compile(_ schema: Value, tool: String, kind: ToolSchemaKind,
                                validator: some ToolSchemaValidator) throws -> any CompiledToolSchema {
        do { return try validator.compile(schema) }
        catch let error as CancellationError { throw error }
        catch { throw ToolSchemaValidationError.unusableSchema(tool: tool, kind: kind, reason: "\(error)") }
    }

    /// Whether the tool declares an `outputSchema`.
    public var hasOutputSchema: Bool { output != nil }

    /// Checks `tools/call` arguments against the `inputSchema`.
    ///
    /// Omitted arguments are checked as the empty object, as the SDK passes
    /// them to handlers.
    public func validateArguments(_ arguments: [String: Value]?) throws -> SchemaValidationResult {
        try input.validate(.object(arguments ?? [:]))
    }

    /// Checks arguments and throws when they do not conform.
    ///
    /// - Throws: ``ToolSchemaValidationError/Code/invalidArguments``,
    ///   or the validator's operational error.
    public func requireValidArguments(_ arguments: [String: Value]?) throws {
        let result = try validateArguments(arguments)
        guard result.isValid else {
            throw ToolSchemaValidationError.invalidArguments(tool: tool.name, issues: result.issues)
        }
    }

    /// Whether a `tools/call` result is one the `outputSchema` applies to:
    /// a finished, successful result. Error results, input requests and
    /// task handles are not checked.
    public static func appliesOutputSchema(to result: CallTool.Result) -> Bool {
        !result.isError && result.task == nil && result.inputRequirement == nil
    }

    /// Checks a result's `structuredContent` against the `outputSchema`.
    ///
    /// Returns `nil` when nothing is checked: the tool has no `outputSchema`,
    /// or the result is an error, an input request or a task handle.
    ///
    /// - Throws: ``ToolSchemaValidationError/Code/missingStructuredContent``
    ///   when a checked result has no `structuredContent`, or the validator's
    ///   operational error.
    public func validateResult(_ result: CallTool.Result) throws -> SchemaValidationResult? {
        guard let output, Self.appliesOutputSchema(to: result) else { return nil }
        guard let structured = result.structuredContent else {
            throw ToolSchemaValidationError.missingStructuredContent(tool: tool.name)
        }
        return try output.validate(structured)
    }

    /// Checks a result and throws when its `structuredContent` does not conform.
    ///
    /// - Throws: ``ToolSchemaValidationError/Code/missingStructuredContent``,
    ///   ``ToolSchemaValidationError/Code/invalidStructuredContent``,
    ///   or the validator's operational error.
    public func requireValidResult(_ result: CallTool.Result) throws {
        guard let verdict = try validateResult(result), !verdict.isValid else { return }
        throw ToolSchemaValidationError.invalidStructuredContent(tool: tool.name, issues: verdict.issues)
    }
}
