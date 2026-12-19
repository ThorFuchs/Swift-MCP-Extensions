// SPDX-License-Identifier: Apache-2.0
import MCPSchemaValidation
import Testing

@Suite("ToolSchemaValidationError")
struct ErrorValueTests {
    @Test("Each factory sets its code, schema kind and details")
    func factories() {
        let issue = SchemaValidationIssue(instanceLocation: "/city", keywordLocation: "/properties/city/type", keyword: "type")
        let unusable = ToolSchemaValidationError.unusableSchema(tool: "t", kind: .output, reason: "bad")
        #expect(unusable.code == .unusableSchema && unusable.kind == .output && unusable.reason == "bad")
        let arguments = ToolSchemaValidationError.invalidArguments(tool: "t", issues: [issue])
        #expect(arguments.code == .invalidArguments && arguments.kind == .input && arguments.issues == [issue])
        let missing = ToolSchemaValidationError.missingStructuredContent(tool: "t")
        #expect(missing.code == .missingStructuredContent && missing.kind == .output && missing.issues.isEmpty)
        let structured = ToolSchemaValidationError.invalidStructuredContent(tool: "t", issues: [issue])
        #expect(structured.code == .invalidStructuredContent && structured.kind == .output)
        #expect(structured.description.hasPrefix("The structuredContent of tool t does not match its outputSchema: "))
        let codes: [ToolSchemaValidationError.Code] = [
            .unusableSchema, .invalidArguments, .missingStructuredContent, .invalidStructuredContent,
        ]
        #expect(codes.map(\.description) == [
            "unusableSchema", "invalidArguments", "missingStructuredContent", "invalidStructuredContent",
        ])
        #expect(ToolSchemaValidationError(.unusableSchema, tool: "t", kind: .input).description
            == "The inputSchema of tool t cannot be used: unknown reason")
    }
}
