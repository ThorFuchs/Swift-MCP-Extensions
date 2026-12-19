# Bringing your own engine

Plug any JSON Schema implementation into the validating APIs.

## Overview

Conform two types: a ``ToolSchemaValidator`` that compiles a schema once, and
the ``CompiledToolSchema`` it returns, which checks instances.

```swift
struct MyValidator: ToolSchemaValidator {
    func compile(_ schema: Value) throws -> any CompiledToolSchema {
        try MyCompiledSchema(schema)  // throw for a schema you cannot use
    }
}

struct MyCompiledSchema: CompiledToolSchema {
    func validate(_ instance: Value) throws -> SchemaValidationResult {
        let failures = check(instance)
        return failures.isEmpty
            ? .valid
            : SchemaValidationResult(isValid: false, issues: failures.map {
                SchemaValidationIssue(instanceLocation: $0.path, keywordLocation: $0.schemaPath, keyword: $0.keyword)
            })
    }
}
```

Rules the validating APIs rely on:

- `compile(_:)` throws for a schema the engine cannot use: not a schema, an
  unsupported dialect, or a reference it cannot resolve offline. Never fetch
  references from the network; a schema comes from the peer.
- `validate(_:)` returns a result for an instance that does not conform.
  It throws only for operational failures, such as an exhausted work limit;
  the validating APIs then fail closed.
- Compiled schemas are immutable and shared across tasks (`Sendable`).
- Bound the work of both calls. A hostile schema or instance must not take
  unbounded time or memory.
- Issues name JSON Pointer locations in the instance and in the schema, and
  the failing keyword. Set `issuesComplete: false` when you stopped early.

The validation API and these protocols build on Swift 6.2 without any package
trait, so an engine of your own needs neither Swift 6.4 nor Swift-JSON.
