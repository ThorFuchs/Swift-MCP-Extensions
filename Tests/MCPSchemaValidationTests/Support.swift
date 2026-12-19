// SPDX-License-Identifier: Apache-2.0
import MCP
import MCPSchemaValidation

/// A deliberately small engine for tests that need no Swift-JSON: it knows
/// `type` (object, string, integer) at the root and per property, and
/// `required`. A schema with `"x-unusable": true` fails to compile, and an
/// instance with `"explode": true` fails operationally.
struct MiniValidator: ToolSchemaValidator {
    struct Unusable: Error, CustomStringConvertible { var description: String { "x-unusable is set" } }
    struct Exploded: Error, CustomStringConvertible { var description: String { "work limit exceeded" } }

    func compile(_ schema: Value) throws -> any CompiledToolSchema {
        if schema.objectValue?["x-unusable"] == .bool(true) { throw Unusable() }
        return Compiled(schema: schema)
    }

    struct Compiled: CompiledToolSchema {
        let schema: Value

        func validate(_ instance: Value) throws -> SchemaValidationResult {
            if instance.objectValue?["explode"] == .bool(true) { throw Exploded() }
            var issues: [SchemaValidationIssue] = []
            check(instance, against: schema, at: "", schemaAt: "", into: &issues)
            if let object = instance.objectValue, let properties = schema.objectValue?["properties"]?.objectValue {
                for (key, sub) in properties.sorted(by: { $0.key < $1.key }) {
                    if let value = object[key] {
                        check(value, against: sub, at: "/\(key)", schemaAt: "/properties/\(key)", into: &issues)
                    }
                }
            }
            for case .string(let key) in schema.objectValue?["required"]?.arrayValue ?? []
            where instance.objectValue?[key] == nil {
                issues.append(.init(instanceLocation: "", keywordLocation: "/required", keyword: "required"))
            }
            return SchemaValidationResult(isValid: issues.isEmpty, issues: issues)
        }

        private func check(_ value: Value, against schema: Value, at path: String, schemaAt: String,
                           into issues: inout [SchemaValidationIssue]) {
            guard let type = schema.objectValue?["type"]?.stringValue else { return }
            let matches = switch (type, value) {
            case ("object", .object), ("string", .string), ("integer", .int): true
            default: false
            }
            if !matches { issues.append(.init(instanceLocation: path, keywordLocation: schemaAt + "/type", keyword: "type")) }
        }
    }
}

let weatherTool = Tool(
    name: "get_weather",
    description: "Current weather for a city",
    inputSchema: [
        "type": "object",
        "properties": ["city": ["type": "string"], "days": ["type": "integer", "minimum": 1]],
        "required": ["city"],
        "additionalProperties": false,
    ],
    outputSchema: [
        "type": "object",
        "properties": ["temperature": ["type": "integer"], "conditions": ["type": "string"]],
        "required": ["temperature", "conditions"],
    ])

func texts(_ content: [Tool.Content]) -> [String] {
    content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }
}

/// A server with `tools` registered through the validating `addTool`, and a
/// client connected to it in memory.
func connectedPair(
    mode: Client.ProtocolMode = .handshake,
    register: (Server) async throws -> Void
) async throws -> (Server, Client) {
    let server = Server(name: "com.example/validated", version: "1.0.0")
    try await register(server)
    let (clientTransport, serverTransport) = await InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(name: "test", version: "1.0", configuration: Client.Configuration(protocolMode: mode))
    try await client.connect(transport: clientTransport)
    return (server, client)
}
