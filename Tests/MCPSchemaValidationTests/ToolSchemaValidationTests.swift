// SPDX-License-Identifier: Apache-2.0
import MCP
@testable import MCPSchemaValidation
import Synchronization
import Testing

@Suite("ToolSchemaValidation with a pluggable engine")
struct ToolSchemaValidationTests {
    @Test("Arguments are checked against inputSchema; omitted arguments are the empty object")
    func arguments() throws {
        let validation = try ToolSchemaValidation(tool: weatherTool, validator: MiniValidator())
        #expect(try validation.validateArguments(["city": "Berlin"]).isValid)
        let missing = try validation.validateArguments(nil)
        #expect(!missing.isValid && missing.issues.map(\.keyword) == ["required"])
        #expect(throws: ToolSchemaValidationError.invalidArguments(tool: "get_weather", issues: [
            .init(instanceLocation: "/city", keywordLocation: "/properties/city/type", keyword: "type"),
        ])) { try validation.requireValidArguments(["city": 7]) }
    }

    @Test("Only finished, successful results are checked against outputSchema")
    func results() throws {
        let validation = try ToolSchemaValidation(tool: weatherTool, validator: MiniValidator())
        #expect(validation.hasOutputSchema)
        let good = CallTool.Result(structuredContent: ["temperature": 21, "conditions": "sunny"])
        #expect(try validation.validateResult(good)?.isValid == true)
        #expect(throws: ToolSchemaValidationError.missingStructuredContent(tool: "get_weather")) {
            try validation.requireValidResult(.text("21 degrees"))
        }
        #expect(throws: ToolSchemaValidationError.self) {
            try validation.requireValidResult(CallTool.Result(structuredContent: ["temperature": "warm", "conditions": "sunny"]))
        }
        // Error results are exempt.
        #expect(try validation.validateResult(.error("no such city")) == nil)
        try validation.requireValidResult(.error("no such city"))
    }

    @Test("A tool without outputSchema checks no results")
    func noOutputSchema() throws {
        let tool = Tool(name: "plain", inputSchema: ["type": "object"])
        let validation = try ToolSchemaValidation(tool: tool, validator: MiniValidator())
        #expect(!validation.hasOutputSchema)
        #expect(try validation.validateResult(.text("anything")) == nil)
    }

    @Test("A schema the engine cannot compile names the tool and the schema")
    func unusableSchema() {
        let tool = Tool(name: "broken", inputSchema: ["type": "object"], outputSchema: ["x-unusable": true])
        #expect(throws: ToolSchemaValidationError.unusableSchema(tool: "broken", kind: .output, reason: "x-unusable is set")) {
            _ = try ToolSchemaValidation(tool: tool, validator: MiniValidator())
        }
    }

    @Test("Error descriptions list at most eight issues")
    func descriptions() {
        let issue = SchemaValidationIssue(instanceLocation: "/a", keywordLocation: "/properties/a/type", keyword: "type")
        let text = ToolSchemaValidationError.invalidArguments(tool: "t", issues: Array(repeating: issue, count: 10)).description
        #expect(text.hasPrefix("The arguments of tool t do not match its inputSchema: /a fails type at /properties/a/type;"))
        #expect(text.hasSuffix("; and 2 more."))
        #expect(SchemaValidationIssue(instanceLocation: "", keywordLocation: "", keyword: "type").description == "/ fails type at /")
    }

    @Test("A catalog skips tools with unusable schemas, or fails on request")
    func catalog() throws {
        let broken = Tool(name: "broken", inputSchema: ["x-unusable": true])
        let catalog = try ToolSchemaCatalog(tools: [weatherTool, broken], validator: MiniValidator())
        #expect(catalog["get_weather"] != nil && catalog["broken"] == nil)
        #expect(Array(catalog.toolNames) == ["get_weather"])
        #expect(catalog.unusable.count == 1)
        #expect(throws: ToolSchemaValidationError.self) {
            _ = try ToolSchemaCatalog(tools: [weatherTool, broken], validator: MiniValidator(), onUnusableSchema: .fail)
        }
        // A later page replaces a tool of the same name; an unusable replacement removes it.
        var updated = catalog
        try updated.add([Tool(name: "get_weather", inputSchema: ["x-unusable": true])], validator: MiniValidator())
        #expect(updated["get_weather"] == nil && updated.unusable.count == 2)
    }
}

@Suite("ValidatedToolCall policies")
struct ValidatedToolCallTests {
    let validation: ToolSchemaValidation

    init() throws { validation = try ToolSchemaValidation(tool: weatherTool, validator: MiniValidator()) }

    @Test("Invalid arguments never reach the handler")
    func invalidArgumentsSkipHandler() async throws {
        let calls = Mutex(0)
        let body: () async throws -> CallTool.Result = {
            calls.withLock { $0 += 1 }
            return CallTool.Result(structuredContent: ["temperature": 1, "conditions": "x"])
        }
        let refused = try await ValidatedToolCall.run(validation, policy: .init(), arguments: [:], body: body)
        #expect(refused.isError && texts(refused.content).first?.contains("required") == true)
        await #expect(throws: MCPError.self) {
            _ = try await ValidatedToolCall.run(validation, policy: .init(onInvalidArguments: .invalidParams), arguments: [:], body: body)
        }
        #expect(calls.withLock { $0 } == 0)
        _ = try await ValidatedToolCall.run(validation, policy: .init(), arguments: ["city": "Oslo"], body: body)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("Arguments the engine cannot evaluate are refused like invalid ones")
    func operationalArgumentFailure() async throws {
        let result = try await ValidatedToolCall.run(validation, policy: .init(), arguments: ["explode": true]) {
            Issue.record("handler ran"); return .text("ran")
        }
        #expect(result.isError && texts(result.content) == ["The arguments of tool get_weather could not be validated: work limit exceeded"])
    }

    @Test("An invalid result is an internal error by default, or a tool error")
    func invalidResult() async throws {
        let bad: () async throws -> CallTool.Result = { CallTool.Result(structuredContent: ["temperature": "hot"]) }
        do {
            _ = try await ValidatedToolCall.run(validation, policy: .init(), arguments: ["city": "Rome"], body: bad)
            Issue.record("expected an internal error")
        } catch let MCPError.internalError(message) {
            #expect(message?.contains("does not match its outputSchema") == true)
        }
        let asToolError = try await ValidatedToolCall.run(
            validation, policy: .init(onInvalidResult: .toolError), arguments: ["city": "Rome"], body: bad)
        #expect(asToolError.isError)
        let missing = try await ValidatedToolCall.run(
            validation, policy: .init(onInvalidResult: .toolError), arguments: ["city": "Rome"]) { .text("21") }
        #expect(texts(missing.content).first?.contains("has no structuredContent") == true)
    }

    @Test("Tool error results from the handler pass through unchecked")
    func errorResultsPass() async throws {
        let result = try await ValidatedToolCall.run(validation, policy: .init(), arguments: ["city": "Atlantis"]) {
            .error("unknown city")
        }
        #expect(result.isError && texts(result.content) == ["unknown city"])
    }
}

@Suite("Validation between an official Server and Client")
struct ServerClientValidationTests {
    @Test("The server refuses invalid arguments and checks its results", arguments: [Client.ProtocolMode.handshake, .automatic])
    func serverSide(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connectedPair(mode: mode) { server in
            try await server.addTool(weatherTool, validatingWith: MiniValidator()) { arguments, _ in
                if arguments["city"] == "Nowhere" { return CallTool.Result(structuredContent: ["temperature": "?"]) }
                return CallTool.Result(structuredContent: ["temperature": 18, "conditions": "cloudy"])
            }
        }
        let tools = try await client.listTools().tools
        #expect(tools.map(\.name) == ["get_weather"])

        let ok = try await client.callTool(name: "get_weather", arguments: ["city": "Hamburg"])
        #expect(!ok.isError && ok.structuredContent?.objectValue?["temperature"] == 18)

        let refused = try await client.callTool(name: "get_weather", arguments: ["city": 1])
        #expect(refused.isError && texts(refused.content).first?.contains("/city fails type") == true)

        await #expect(throws: MCPError.self) {
            _ = try await client.callTool(name: "get_weather", arguments: ["city": "Nowhere"])
        }
        await client.disconnect()
        await server.stop()
    }

    @Test("Registering a tool with an unusable schema registers nothing")
    func unusableRegistration() async throws {
        let server = Server(name: "com.example/validated", version: "1.0.0")
        await #expect(throws: ToolSchemaValidationError.self) {
            try await server.addTool(Tool(name: "broken", inputSchema: ["x-unusable": true]),
                                     validatingWith: MiniValidator()) { _, _ in .text("") }
        }
    }

    @Test("The client checks structured results against the listed outputSchema")
    func clientSide() async throws {
        // A server that lies about its output, registered without validation.
        let (server, client) = try await connectedPair { server in
            await server.addTool(weatherTool) { arguments, _ in
                if arguments["city"] == "Nowhere" { return CallTool.Result(structuredContent: ["temperature": "?"]) }
                if arguments["city"] == "Void" { return .text("no structure") }
                return CallTool.Result(structuredContent: ["temperature": 18, "conditions": "cloudy"])
            }
        }
        let catalog = try ToolSchemaCatalog(tools: try await client.listTools().tools, validator: MiniValidator())

        let ok = try await client.callTool(name: "get_weather", arguments: ["city": "Hamburg"], validatingWith: catalog)
        #expect(!ok.isError)
        await #expect(throws: ToolSchemaValidationError.self) {
            _ = try await client.callTool(name: "get_weather", arguments: ["city": "Nowhere"], validatingWith: catalog)
        }
        await #expect(throws: ToolSchemaValidationError.missingStructuredContent(tool: "get_weather")) {
            _ = try await client.callTool(name: "get_weather", arguments: ["city": "Void"], validatingWith: catalog)
        }
        // Arguments are checked before sending only when asked.
        await #expect(throws: ToolSchemaValidationError.self) {
            _ = try await client.callTool(name: "get_weather", arguments: [:], validatingWith: catalog, checksArguments: true)
        }
        // A tool the catalog does not hold is called unchecked.
        let unchecked = try await client.callTool(name: "get_weather", arguments: ["city": "Nowhere"], validatingWith: ToolSchemaCatalog())
        #expect(unchecked.structuredContent?.objectValue?["temperature"] == "?")
        await client.disconnect()
        await server.stop()
    }
}
