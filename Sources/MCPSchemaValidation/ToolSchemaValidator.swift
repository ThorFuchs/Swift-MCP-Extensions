// SPDX-License-Identifier: Apache-2.0
import MCP

/// A JSON Schema engine that checks tool arguments and structured results.
///
/// The official SDK carries schemas as `Value` and does not validate them
/// (SEP-1613 is partial upstream). Conform a type to this protocol to plug in
/// any engine. With the `JSONSchema` package trait, ``SwiftJSONSchemaValidator``
/// is a ready-made, offline, Draft 2020-12 engine built on Swift-JSON.
public protocol ToolSchemaValidator: Sendable {
    /// Prepares a schema once, so that each later check reuses it.
    ///
    /// - Throws: When the schema cannot be used: it is not a valid schema,
    ///   declares an unsupported dialect, or references a document the
    ///   engine cannot resolve offline.
    func compile(_ schema: Value) throws -> any CompiledToolSchema
}

/// A schema prepared by a ``ToolSchemaValidator``. Immutable and shareable.
public protocol CompiledToolSchema: Sendable {
    /// Checks one instance. An instance that does not conform is a result,
    /// not an error; errors are operational failures such as an exhausted
    /// work limit.
    func validate(_ instance: Value) throws -> SchemaValidationResult
}

/// The verdict of one schema check.
public struct SchemaValidationResult: Sendable, Hashable {
    /// Whether the instance conforms.
    public var isValid: Bool
    /// Why it does not conform. May be empty for an invalid instance when the
    /// engine reports only a flag.
    public var issues: [SchemaValidationIssue]
    /// Whether ``issues`` lists every failing keyword the engine found.
    public var issuesComplete: Bool

    /// Creates a verdict.
    ///
    /// - Parameters:
    ///   - isValid: See ``isValid``.
    ///   - issues: See ``issues``.
    ///   - issuesComplete: See ``issuesComplete``.
    public init(isValid: Bool, issues: [SchemaValidationIssue] = [], issuesComplete: Bool = true) {
        self.isValid = isValid
        self.issues = issues
        self.issuesComplete = issuesComplete
    }

    /// A conforming verdict.
    public static let valid = SchemaValidationResult(isValid: true)
}

/// One failed schema keyword.
public struct SchemaValidationIssue: Sendable, Hashable, CustomStringConvertible {
    /// JSON Pointer to the failing part of the instance (`""` is the root).
    public var instanceLocation: String
    /// JSON Pointer to the failing keyword in the schema.
    public var keywordLocation: String
    /// The failing keyword, such as `required` or `type`, or `false` for a
    /// `false` subschema (such as `"additionalProperties": false`).
    public var keyword: String

    /// Creates an issue.
    ///
    /// - Parameters:
    ///   - instanceLocation: See ``instanceLocation``.
    ///   - keywordLocation: See ``keywordLocation``.
    ///   - keyword: See ``keyword``.
    public init(instanceLocation: String, keywordLocation: String, keyword: String) {
        self.instanceLocation = instanceLocation
        self.keywordLocation = keywordLocation
        self.keyword = keyword
    }

    /// The issue as `<instance location> fails <keyword> at <keyword location>`.
    public var description: String {
        "\(instanceLocation.isEmpty ? "/" : instanceLocation) fails \(keyword) at \(keywordLocation.isEmpty ? "/" : keywordLocation)"
    }
}
