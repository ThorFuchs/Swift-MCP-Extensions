import MCP
import MCPSchemaValidation

let weather = Tool(
    name: "get_weather", description: "The weather in a city.",
    inputSchema: [
        "type": "object",
        "properties": ["city": ["type": "string"]],
        "required": ["city"],
    ])

let server = Server(name: "weather", version: "1", capabilities: .init(tools: .init()))
try await server.addTool(weather, validatingWith: SwiftJSONSchemaValidator()) { arguments, _ in
    // Only calls that match the schema get here.
    let city = arguments["city"]?.stringValue ?? ""
    return CallTool.Result(content: [.text("Cloudy in \(city).")])
}

let (front, back) = InMemoryTransport.makePair()
let client = Client(name: "example", version: "1")
try await server.start(transport: back)
try await client.connect(transport: front)

let calls: [[String: Value]] = [["city": "Berlin"], ["city": 7]]
for arguments in calls {
    let result = try await client.callTool(name: "get_weather", arguments: arguments)
    if case .text(let text, _, _) = result.content.first {
        print(result.isError == true ? "Refused:" : "Answer:", text)
    }
}

await client.disconnect()
await server.stop()
