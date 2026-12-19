// SPDX-License-Identifier: Apache-2.0
import Foundation
import JSON
import MCP
@testable import MCPSchemaValidation
import Testing

@Suite("SwiftJSONSchemaValidator")
struct SwiftJSONSchemaValidatorTests {
    let engine = SwiftJSONSchemaValidator()

    @Test("Draft 2020-12 keywords are enforced, with issue locations")
    func keywords() throws {
        let validation = try ToolSchemaValidation(tool: weatherTool, validator: engine)
        #expect(try validation.validateArguments(["city": "Berlin", "days": 3]).isValid)
        let result = try validation.validateArguments(["city": 5, "days": 0, "extra": true])
        #expect(!result.isValid && result.issuesComplete)
        let found = Set(result.issues.map { "\($0.instanceLocation) \($0.keyword)" })
        #expect(found.isSuperset(of: ["/city type", "/days minimum", "/extra false"]))
        let typeIssue = try #require(result.issues.first { $0.keyword == "type" })
        #expect(typeIssue.keywordLocation == "/properties/city/type")
        let extra = try #require(result.issues.first { $0.instanceLocation == "/extra" })
        #expect(extra.keywordLocation == "/additionalProperties")
    }

    @Test("Flag output reports the verdict without issues")
    func flagOutput() throws {
        let validation = try ToolSchemaValidation(tool: weatherTool, validator: try SwiftJSONSchemaValidator(options: .init(reportsIssues: false)))
        let result = try validation.validateArguments(["city": 5])
        #expect(!result.isValid && result.issues.isEmpty)
    }

    @Test("Local $ref and $defs resolve; network and file references are refused offline",
          arguments: [#"https://unavailable.invalid/schema"#, #"file:///not-registered.json"#])
    func references(remote: String) throws {
        let local: Value = [
            "$defs": ["city": ["type": "string", "minLength": 2]],
            "type": "object",
            "properties": ["city": ["$ref": "#/$defs/city"]],
        ]
        let compiled = try engine.compile(local)
        #expect(try compiled.validate(["city": "Oslo"]).isValid)
        #expect(!(try compiled.validate(["city": "O"]).isValid))
        #expect(throws: (any Error).self) { _ = try engine.compile(["$ref": .string(remote)]) }
    }

    @Test("$ref resolves to registered documents, offline")
    func registeredDocuments() throws {
        let shared: Value = ["$id": "https://schemas.example/city", "type": "string", "minLength": 2]
        let engine = try SwiftJSONSchemaValidator(options: .init(documents: ["https://schemas.example/city": shared]))
        let compiled = try engine.compile(["type": "object", "properties": ["city": ["$ref": "https://schemas.example/city"]]])
        #expect(try compiled.validate(["city": "Oslo"]).isValid)
        #expect(!(try compiled.validate(["city": "O"]).isValid))
    }

    @Test("Limit presets map to Swift-JSON's limits and describe themselves")
    func limitPresets() throws {
        let presets: [SwiftJSONSchemaValidator.Limits] = [.conservative, .balanced, .generous]
        #expect(presets.map(\.description) == ["conservative", "balanced", "generous"])
        #expect(presets.map(\.json) == [JSONLimits.conservative, .balanced, .offline])
        let validator = try SwiftJSONSchemaValidator(options: .init(compileLimits: .conservative, validationLimits: .generous))
        #expect(validator.options.compileLimits == .conservative)
    }

    @Test("A schema that declares another dialect is unusable, not silently reinterpreted")
    func otherDialect() {
        let tool = Tool(name: "legacy", inputSchema: ["$schema": "http://json-schema.org/draft-07/schema#", "type": "object"])
        do {
            _ = try ToolSchemaValidation(tool: tool, validator: engine)
            Issue.record("draft-07 must not compile as 2020-12")
        } catch let error as ToolSchemaValidationError where error.code == .unusableSchema {
            #expect(error.tool == "legacy" && error.kind == .input && error.reason != nil)
        } catch { Issue.record("unexpected \(error)") }
        // The explicit 2020-12 dialect is accepted.
        #expect((try? engine.compile(["$schema": "https://json-schema.org/draft/2020-12/schema", "type": "object"])) != nil)
    }

    @Test("Numbers keep JSON semantics: 1.0 is an integer, 1.5 is not")
    func numbers() throws {
        let compiled = try engine.compile(["type": "integer", "maximum": 9_007_199_254_740_993])
        #expect(try compiled.validate(.double(1.0)).isValid)
        #expect(!(try compiled.validate(.double(1.5)).isValid))
        #expect(try compiled.validate(.int(9_007_199_254_740_993)).isValid)
        #expect(!(try compiled.validate(.int(9_007_199_254_740_994)).isValid))
        let multiple = try engine.compile(["multipleOf": 0.1])
        #expect(try multiple.validate(.double(0.3)).isValid)
    }

    @Test("A non-finite double cannot be JSON and fails operationally")
    func nonFinite() throws {
        let compiled = try engine.compile(["type": "number"])
        #expect(throws: (any Error).self) { _ = try compiled.validate(.double(.infinity)) }
        #expect(throws: (any Error).self) { _ = try compiled.validate(.double(.nan)) }
    }

    @Test("Exhausted work limits are operational errors, which the server refuses like invalid arguments")
    func limits() async throws {
        var tight = JSONLimits.balanced
        tight[.evaluationWorkUnits] = 1
        let validation = try ToolSchemaValidation(tool: weatherTool, validator: try SwiftJSONSchemaValidator(options: .init(), compileLimits: .balanced, validationLimits: tight))
        #expect(throws: (any Error).self) { _ = try validation.validateArguments(["city": "Berlin"]) }
        let result = try await ValidatedToolCall.run(validation, policy: .init(), arguments: ["city": "Berlin"]) {
            Issue.record("handler ran"); return .text("")
        }
        #expect(result.isError && texts(result.content).first?.contains("could not be validated") == true)
    }

    @Test("Deep nesting is refused before conversion recurses further")
    func depth() throws {
        var value: Value = .null
        for _ in 0...SwiftJSONValueBridge.maximumDepth { value = .array([value]) }
        #expect(throws: SwiftJSONValueBridge.NestingTooDeep.self) {
            _ = try SwiftJSONValueBridge.json(from: value, limits: .balanced)
        }
    }

    @Test("Deep values convert or are refused on a small stack")
    func depthOnSmallStack() async throws {
        // Nests `levels` containers, alternating arrays and objects, around a leaf.
        func nested(_ levels: Int) -> Value {
            var value: Value = .string("leaf")
            for level in 0..<levels {
                value = level.isMultiple(of: 2) ? .array([value, .int(level)]) : ["b": value, "a": .int(level)]
            }
            return value
        }
        // Runs `body` on a thread with 256 KiB of stack, half of what a Swift
        // concurrency thread gets on Apple platforms.
        func onSmallStack(_ body: @escaping @Sendable () -> String) async -> String {
            await withCheckedContinuation { continuation in
                let thread = Thread { continuation.resume(returning: body()) }
                thread.stackSize = 256 << 10
                thread.start()
            }
        }
        @Sendable func outcome(_ value: Value) -> String {
            do {
                _ = try SwiftJSONValueBridge.json(from: value, limits: .offline)
                return "converted"
            } catch is SwiftJSONValueBridge.NestingTooDeep {
                return "too deep"
            } catch {
                return "\(error)"
            }
        }
        let deepest = min(SwiftJSONValueBridge.maximumDepth, Int(JSONLimits.offline[.maxDepth]))
        let allowed = nested(deepest)
        let refused = nested(SwiftJSONValueBridge.maximumDepth + 1)
        #expect(await onSmallStack { outcome(allowed) } == "converted")
        #expect(await onSmallStack { outcome(refused) } == "too deep")
    }

    @Test("Members are sorted by key and nested values keep their kind")
    func conversion() throws {
        let value: Value = ["b": [1, ["z": .null, "a": false]], "a": "text", "c": [:], "d": []]
        let json = try SwiftJSONValueBridge.json(from: value, limits: .balanced)
        let expected: JSON = .object(try JSONObject(members: [
            JSONMember("a", value: .string("text")),
            JSONMember("b", value: .array([
                .number(JSONNumber(integer: 1)),
                .object(try JSONObject(members: [JSONMember("a", value: .boolean(false)), JSONMember("z", value: .null)], limits: .balanced)),
            ])),
            JSONMember("c", value: .object(try JSONObject(members: [], limits: .balanced))),
            JSONMember("d", value: .array([])),
        ], limits: .balanced))
        #expect(json == expected)
    }

    @Test("Format is an annotation unless asserted")
    func formats() throws {
        let schema: Value = ["type": "string", "format": "date"]
        #expect(try engine.compile(schema).validate("not a date").isValid)
        let asserting = try SwiftJSONSchemaValidator(options: .init(assertsFormats: true))
        #expect(!(try asserting.compile(schema).validate("not a date").isValid))
        #expect(try asserting.compile(schema).validate("2026-12-19").isValid)
    }

    @Test("End to end: a server and a client both validate with Swift-JSON", arguments: [Client.ProtocolMode.handshake, .automatic])
    func endToEnd(mode: Client.ProtocolMode) async throws {
        let (server, client) = try await connectedPair(mode: mode) { server in
            try await server.addTool(weatherTool, validatingWith: SwiftJSONSchemaValidator()) { arguments, _ in
                CallTool.Result(structuredContent: ["temperature": 18, "conditions": "cloudy"])
            }
        }
        let catalog = try ToolSchemaCatalog(tools: try await client.listTools().tools, validator: SwiftJSONSchemaValidator())
        let ok = try await client.callTool(name: "get_weather", arguments: ["city": "Hamburg", "days": 2], validatingWith: catalog)
        #expect(!ok.isError)
        let refused = try await client.callTool(name: "get_weather", arguments: ["city": "Hamburg", "days": 0], validatingWith: catalog)
        #expect(refused.isError && texts(refused.content).first?.contains("/days fails minimum") == true)
        await client.disconnect()
        await server.stop()
    }
}
