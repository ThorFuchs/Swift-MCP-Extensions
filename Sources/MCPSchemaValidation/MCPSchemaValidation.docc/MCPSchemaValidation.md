# ``MCPSchemaValidation``

Check MCP tool arguments and structured results against the tools' JSON Schemas, on servers and clients.

## Overview

The official MCP Swift SDK carries a tool's `inputSchema` and `outputSchema`
as `Value` and does not check them (SEP-1613 is partial upstream). This module
checks them:

- On a server, register a tool through
  ``MCP/Server/addTool(_:validatingWith:policy:handler:)``. Arguments that do
  not match never reach the handler; a result that does not match its
  `outputSchema` is not sent.
- On a client, compile the listed tools once into a ``ToolSchemaCatalog`` and
  call through ``MCP/Client/callTool(name:arguments:meta:validatingWith:checksArguments:)``.

The schema engine is pluggable: anything that conforms to
``ToolSchemaValidator``. With the `JSONSchema` package trait (Swift 6.4),
``SwiftJSONSchemaValidator`` is a ready-made engine: offline, Draft 2020-12,
with finite work limits. Without the trait, SwiftPM never loads its
dependencies and the module builds on Swift 6.2 for an engine of your own.

```swift
import MCP
import MCPSchemaValidation

try await server.addTool(weatherTool, validatingWith: SwiftJSONSchemaValidator()) { arguments, context in
    CallTool.Result(structuredContent: ["temperature": 18, "conditions": "cloudy"])
}
```

## Topics

### Essentials

- <doc:ValidatingTools>
- ``MCP/Server/addTool(_:validatingWith:policy:handler:)``
- ``ToolSchemaCatalog``
- ``MCP/Client/callTool(name:arguments:meta:validatingWith:checksArguments:)``

### Engines

- <doc:BringingYourOwnEngine>
- ``SwiftJSONSchemaValidator``
- ``ToolSchemaValidator``
- ``CompiledToolSchema``

### Policies and results

- ``ToolValidationPolicy``
- ``ToolSchemaValidation``
- ``SchemaValidationResult``
- ``SchemaValidationIssue``
- ``ToolSchemaKind``

### Errors

- ``ToolSchemaValidationError``
