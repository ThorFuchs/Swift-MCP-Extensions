# Validating tool calls

Refuse bad arguments before a handler runs, and bad results before they leave.

## Overview

### Enable the engine

``SwiftJSONSchemaValidator`` needs the `JSONSchema` package trait and Swift 6.4:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0",
         traits: ["JSONSchema"]),
// ...
.product(name: "MCPSchemaValidation", package: "Swift-MCP-Extensions"),
```

### On a server

```swift
let validator = SwiftJSONSchemaValidator()
try await server.addTool(weatherTool, validatingWith: validator) { arguments, _ in
    let city = arguments["city"]?.stringValue ?? ""
    return CallTool.Result(structuredContent: try await weather(in: city))
}
```

- The schemas compile once, at registration. An unusable schema throws
  ``ToolSchemaValidationError/unusableSchema(tool:kind:reason:)`` and registers
  nothing.
- Arguments that do not match never reach the handler. By default the client
  gets a tool error result (`isError: true`) naming the failing keywords, so a
  model can correct its call, as the 2025-11-25 specification asks. With
  `ToolValidationPolicy(onInvalidArguments: .invalidParams)` it gets a JSON-RPC
  invalid-params error instead. Arguments the engine cannot evaluate within
  its limits are refused the same way.
- A successful result of a tool with an `outputSchema` must carry
  `structuredContent` that matches. Otherwise the client gets a JSON-RPC
  internal error (the server broke its own contract), or a tool error with
  `onInvalidResult: .toolError`. Error results, input requests and task
  handles pass through unchecked.
- Engine failures fail closed: the call is refused, never passed through.

To compile once and register on many servers (one per HTTP session), make a
``ToolSchemaValidation`` and pass it to
``MCP/Server/addTool(_:policy:handler:)``.

### On a client

```swift
let catalog = try ToolSchemaCatalog(tools: try await client.listTools().tools,
                                    validator: SwiftJSONSchemaValidator())
let result = try await client.callTool(name: "get_weather", arguments: ["city": "Berlin"],
                                       validatingWith: catalog)
```

A result that does not match its `outputSchema` throws
``ToolSchemaValidationError``. Pass `checksArguments: true` to check your own
arguments before sending them. A tool whose schema the engine cannot compile
(for instance one that declares draft-07) is left out of the catalog and
called unchecked; ``ToolSchemaCatalog/unusable`` says why, and
`onUnusableSchema: .fail` throws instead.

### What the engine accepts

``SwiftJSONSchemaValidator`` reads schemas without `$schema` as Draft 2020-12,
the MCP default, and refuses other dialects. `$ref` resolves inside the schema
and against ``SwiftJSONSchemaValidator/Options/documents`` only; nothing is
fetched from the network. Every compile and every check runs under finite
limits (``SwiftJSONSchemaValidator/Limits``). `format` is an annotation unless
``SwiftJSONSchemaValidator/Options/assertsFormats`` is set.

Arguments arrive as `MCP.Value`, which keeps integers in the Int64 range
exactly but turns `1.0` into `1` and larger integers into `Double`; see the
repository's `Docs/value-fidelity.md` for what that means for `integer` and
`multipleOf`.
