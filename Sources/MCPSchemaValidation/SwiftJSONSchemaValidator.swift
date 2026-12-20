// SPDX-License-Identifier: Apache-2.0
import JSON
import JSONSchema
import MCP

/// An offline JSON Schema Draft 2020-12 engine on Swift-JSON.
///
/// No Swift-JSON type appears in its API: schemas and instances are `MCP.Value`.
///
/// - A schema without `$schema` is read as Draft 2020-12, the MCP default.
///   Other dialects (such as draft-07) are refused at compile time.
/// - `$ref` resolves only inside the schema and in ``Options/documents``;
///   nothing is fetched from the network or the file system.
/// - Every compile and check runs under finite ``Limits``. Exceeding
///   them is an operational error, not an invalid verdict.
/// - `format` is an annotation unless ``Options/assertsFormats`` is set.
public struct SwiftJSONSchemaValidator: ToolSchemaValidator {
    /// Bounds on the work and memory of one compile or one check.
    ///
    /// A struct rather than an enum so that later releases can add presets or
    /// custom bounds without breaking callers.
    public struct Limits: Sendable, Hashable, CustomStringConvertible {
        enum Preset: Hashable, Sendable { case conservative, balanced, generous }
        let preset: Preset
        private init(_ preset: Preset) { self.preset = preset }

        /// For small schemas and instances from untrusted peers.
        public static let conservative = Limits(.conservative)
        /// The default for general use.
        public static let balanced = Limits(.balanced)
        /// Larger, still finite bounds for trusted offline work.
        public static let generous = Limits(.generous)

        /// The preset's name, such as `balanced`.
        public var description: String { "\(preset)" }
    }

    /// How the validator compiles and checks schemas.
    public struct Options: Sendable {
        /// Bounds for compiling one schema.
        public var compileLimits: Limits
        /// Bounds for each check of one instance.
        public var validationLimits: Limits
        /// Whether known `format` values are asserted.
        public var assertsFormats: Bool
        /// Schema documents that `$ref` may resolve to offline, by absolute URI.
        public var documents: [String: Value]
        /// Whether to report failing keywords (`basic` output) or only the verdict (`flag`).
        public var reportsIssues: Bool

        /// Creates options.
        ///
        /// - Parameters:
        ///   - compileLimits: See ``compileLimits``.
        ///   - validationLimits: See ``validationLimits``.
        ///   - assertsFormats: See ``assertsFormats``.
        ///   - documents: See ``documents``.
        ///   - reportsIssues: See ``reportsIssues``.
        public init(compileLimits: Limits = .balanced, validationLimits: Limits = .balanced,
                    assertsFormats: Bool = false, documents: [String: Value] = [:], reportsIssues: Bool = true) {
            self.compileLimits = compileLimits
            self.validationLimits = validationLimits
            self.assertsFormats = assertsFormats
            self.documents = documents
            self.reportsIssues = reportsIssues
        }
    }

    /// The options the validator was created with.
    public let options: Options
    let compileLimits: JSONLimits
    let validationLimits: JSONLimits
    let registry: JSONSchemaRegistry

    /// Creates a validator with the default options.
    public init() {
        self.options = Options()
        self.compileLimits = .balanced
        self.validationLimits = .balanced
        self.registry = .empty
    }

    /// Creates a validator.
    ///
    /// - Throws: When a document in ``Options/documents`` is not a schema or
    ///   its URI is not absolute.
    public init(options: Options) throws {
        try self.init(options: options, compileLimits: options.compileLimits.json,
                      validationLimits: options.validationLimits.json)
    }

    /// Creates a validator with exact Swift-JSON limits (for tests).
    init(options: Options, compileLimits: JSONLimits, validationLimits: JSONLimits) throws {
        self.options = options
        self.compileLimits = compileLimits
        self.validationLimits = validationLimits
        let documents = try options.documents.sorted { $0.key < $1.key }.map { uri, schema in
            try JSONSchemaDocument(SwiftJSONValueBridge.json(from: schema, limits: compileLimits),
                                   retrievalURI: JSONSchemaURI(uri, limits: compileLimits), limits: compileLimits)
        }
        self.registry = try JSONSchemaRegistry(documents: documents, limits: compileLimits)
    }

    /// The base URI of a schema that has no `$id`.
    static let defaultBaseURI = "https://tool-schema.invalid/root"

    public func compile(_ schema: Value) throws -> any CompiledToolSchema {
        let raw = try SwiftJSONValueBridge.json(from: schema, limits: compileLimits)
        let compiler = JSONSchemaCompiler(options: .init(limits: compileLimits, formatAssertion: options.assertsFormats))
        // A schema without `$id` gets a hierarchical base URI. Swift-JSON's
        // default base is a URN, and Foundation on Apple platforms resolves
        // `#/$defs/x` against a URN to `urn://#/$defs/x`, which breaks local
        // `$ref`s there. The `.invalid` host is never fetched.
        let base = try JSONSchemaURI(Self.defaultBaseURI, limits: compileLimits)
        let plan = try compiler.compileWithReport(raw, retrievalURI: base, registry: registry).result
        let validator = JSONSchemaValidator(options: .init(
            limits: validationLimits,
            formatAssertion: options.assertsFormats,
            output: options.reportsIssues ? .basic : .flag,
            diagnosticPolicy: .bestEffort))
        return Compiled(plan: plan, validator: validator, limits: validationLimits)
    }

    struct Compiled: CompiledToolSchema {
        let plan: CompiledJSONSchema
        let validator: JSONSchemaValidator
        let limits: JSONLimits

        func validate(_ instance: Value) throws -> SchemaValidationResult {
            let json = try SwiftJSONValueBridge.json(from: instance, limits: limits)
            let result = try validator.validateWithReport(json, against: plan).result
            return SchemaValidationResult(
                isValid: result.isValid,
                issues: result.issues.map {
                    SchemaValidationIssue(instanceLocation: $0.instanceLocation.string,
                                          keywordLocation: $0.keywordLocation.string,
                                          // Swift-JSON reports a `false` subschema without a keyword.
                                          keyword: $0.keyword.string.isEmpty ? "false" : $0.keyword.string)
                },
                issuesComplete: result.diagnosticsComplete)
        }
    }
}

extension SwiftJSONSchemaValidator.Limits {
    var json: JSONLimits {
        switch preset {
        case .conservative: .conservative
        case .balanced: .balanced
        case .generous: .offline
        }
    }
}

/// Converts the SDK's `Value` to Swift-JSON's `JSON`.
///
/// `Value` has no key order, so object members are sorted by key for
/// deterministic issue order. Integers stay exact; doubles convert through
/// their shortest round-trip text. Non-finite doubles cannot be JSON and throw.
enum SwiftJSONValueBridge {
    static let maximumDepth = 512

    struct NestingTooDeep: Error, CustomStringConvertible {
        let maximumDepth: Int
        var description: String { "The value nests deeper than \(maximumDepth) levels." }
    }

    /// Converts `value`, at most ``maximumDepth`` containers deep.
    ///
    /// The conversion keeps its own stack instead of recursing: a debug build
    /// recursing 512 levels deep overflows the 512 KiB stack of a Swift
    /// concurrency thread on Apple platforms.
    static func json(from value: Value, limits: JSONLimits) throws -> JSON {
        // An array or object whose children are being converted.
        enum Open {
            case array([Value], next: Int, converted: [JSON])
            case object([(key: String, value: Value)], next: Int, converted: [JSONMember])
        }
        var open: [Open] = []
        var current = value
        descend: while true {
            guard open.count <= maximumDepth else { throw NestingTooDeep(maximumDepth: maximumDepth) }
            var result: JSON
            switch current {
            case .null: result = .null
            case .bool(let bool): result = .boolean(bool)
            case .int(let int): result = .number(JSONNumber(integer: int))
            case .double(let double): result = .number(try JSONNumber.fromFiniteDouble(double, limits: limits))
            case .string(let string): result = .string(string)
            case .array(let array):
                guard let first = array.first else { result = .array([]); break }
                open.append(.array(array, next: 1, converted: []))
                current = first
                continue descend
            case .object(let object):
                let members = object.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
                    .map { (key: $0.key, value: $0.value) }
                guard let first = members.first else {
                    result = .object(try JSONObject(members: [], limits: limits))
                    break
                }
                open.append(.object(members, next: 1, converted: []))
                current = first.value
                continue descend
            }
            // Hand the result to the innermost open container; close every
            // container that is now complete.
            while let container = open.popLast() {
                switch container {
                case .array(let array, let next, var converted):
                    converted.append(result)
                    if next < array.count {
                        open.append(.array(array, next: next + 1, converted: converted))
                        current = array[next]
                        continue descend
                    }
                    result = .array(converted)
                case .object(let members, let next, var converted):
                    converted.append(JSONMember(members[next - 1].key, value: result))
                    if next < members.count {
                        open.append(.object(members, next: next + 1, converted: converted))
                        current = members[next].value
                        continue descend
                    }
                    result = .object(try JSONObject(members: converted, limits: limits))
                }
            }
            return result
        }
    }
}
