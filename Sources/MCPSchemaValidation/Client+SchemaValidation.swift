// SPDX-License-Identifier: Apache-2.0
import MCP

/// Compiled schemas for the tools a client listed, looked up by tool name.
///
/// ```swift
/// let catalog = try ToolSchemaCatalog(tools: try await client.listTools().tools,
///                                     validator: SwiftJSONSchemaValidator())
/// let result = try await client.callTool(name: "get_weather", arguments: ["city": "Berlin"],
///                                        validatingWith: catalog)
/// ```
public struct ToolSchemaCatalog: Sendable {
    /// What to do with a tool whose schema the validator cannot compile,
    /// for example a schema that declares draft-07.
    public enum UnusableSchemaHandling: Sendable, Hashable {
        /// Leave the tool out of the catalog: its calls are not checked.
        /// The failure is kept in ``unusable``.
        case skip
        /// Throw the first failure from the initializer.
        case fail
    }

    private var validations: [String: ToolSchemaValidation] = [:]
    /// The tools left out under ``UnusableSchemaHandling/skip``, with why.
    public private(set) var unusable: [ToolSchemaValidationError] = []

    /// An empty catalog.
    public init() {}

    /// Compiles the schemas of `tools`. A later tool with the same name replaces an earlier one.
    public init(tools: [Tool], validator: some ToolSchemaValidator,
                onUnusableSchema: UnusableSchemaHandling = .skip) throws {
        try add(tools, validator: validator, onUnusableSchema: onUnusableSchema)
    }

    /// Adds or replaces the schemas of `tools`, for instance for the next `tools/list` page.
    public mutating func add(_ tools: [Tool], validator: some ToolSchemaValidator,
                             onUnusableSchema: UnusableSchemaHandling = .skip) throws {
        for tool in tools {
            do {
                validations[tool.name] = try ToolSchemaValidation(tool: tool, validator: validator)
            } catch let error as ToolSchemaValidationError where onUnusableSchema == .skip {
                validations[tool.name] = nil
                unusable.append(error)
            }
        }
    }

    /// The compiled schemas of the tool named `name`, if any.
    public subscript(name: String) -> ToolSchemaValidation? { validations[name] }

    /// The names of the tools whose calls are checked.
    public var toolNames: some Collection<String> { validations.keys }
}

extension Client {
    /// Calls a tool and checks the result's `structuredContent` against the
    /// tool's `outputSchema`.
    ///
    /// The call itself is ``Client/callTool(name:arguments:meta:)``. Error
    /// results are returned unchecked, as the specification exempts them.
    ///
    /// - Parameters:
    ///   - validation: The compiled schemas of the tool to call.
    ///   - arguments: Arguments to use for the tool call.
    ///   - meta: Optional request metadata, such as a progress token.
    ///   - checksArguments: Also check `arguments` against the `inputSchema`
    ///     before sending. Off by default: the server is the authority on its input.
    /// - Throws: ``ToolSchemaValidationError`` when a check fails, or any
    ///   error of the call.
    public func callTool(
        _ validation: ToolSchemaValidation,
        arguments: [String: Value]? = nil,
        meta: Metadata? = nil,
        checksArguments: Bool = false
    ) async throws -> CallTool.Result {
        if checksArguments { try validation.requireValidArguments(arguments) }
        let result = try await callTool(name: validation.tool.name, arguments: arguments, meta: meta)
        try validation.requireValidResult(result)
        return result
    }

    /// Calls a tool by name and checks its result when `catalog` holds the
    /// tool's schemas; a tool the catalog does not hold is called unchecked.
    ///
    /// See ``callTool(_:arguments:meta:checksArguments:)``.
    public func callTool(
        name: String,
        arguments: [String: Value]? = nil,
        meta: Metadata? = nil,
        validatingWith catalog: ToolSchemaCatalog,
        checksArguments: Bool = false
    ) async throws -> CallTool.Result {
        guard let validation = catalog[name] else {
            return try await callTool(name: name, arguments: arguments, meta: meta)
        }
        return try await callTool(validation, arguments: arguments, meta: meta, checksArguments: checksArguments)
    }
}
