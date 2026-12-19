# Swift MCP Extensions

Add-ons for the official [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
(`MCP`, 1.x). Each add-on is its own library product, plugs into one of the SDK's
public extension points, and depends on nothing it does not need.

These packages replace the matching parts of our earlier standalone SDK
(Swift-MCP-SDK), which is being retired in favour of the official SDK.

## Products

| Product | Extension point | Status |
|---|---|---|
| `MCPTaskStoreSQLite` | `TaskStore` | Phase 1, ready for review |
| `MCPHummingbird` | `HTTPServerTransport` hosting | Planned |
| `MCPServiceLifecycle` | `Server` start/stop | Planned |
| `MCPObservability` | `TransportWrapper` | Planned |
| `MCPSchemaValidation` | tool input/output validation | Planned |
| `MCPAsyncHTTPClientTransport` | `Transport` | Planned |

## Requirements

- Swift 6.4 or later (the SQLite store's dependency, Swift-SQLite, needs it).
- macOS 15, iOS 18 or Linux.
- The official `MCP` package, 1.0.0 up to the next major version.

## MCPTaskStoreSQLite

A durable task store for `TaskManager`: tasks survive restarts and crashes.

```swift
import MCP
import MCPTaskStoreSQLite

let store = try await SQLiteTaskStore.open(path: "/var/lib/my-server/tasks.sqlite")
let tasks = TaskManager(store: store, configuration: [.defaultTimeToLive(.seconds(600))])
await server.serveTasks(with: tasks)
// ...
await store.close()
```

- Every write commits with `synchronous=FULL` before it returns.
- `update(_:ifUnchangedFrom:)` is atomic (the SDK's default is not).
- `tasks/list` pages through an index instead of reading every task.
- On open, tasks that were working or waiting for input are marked failed:
  their work lived in the old process. Turn this off with
  `SQLiteTaskStore.Options(failsUnfinishedTasksOnOpen: false)`.
- Identifiers and owners compare byte for byte, as in `InMemoryTaskStore`.
- A task's encoding is limited to `Options.maximumRecordBytes` (8 MiB by default).

## Rules for add-ons

- Depend on the official `MCP` product within its major version; never fork or
  re-export its types.
- Each heavy dependency lives in exactly one product.
- Swift-JSON or other JSON libraries never appear in public signatures; the
  public JSON type is `MCP.Value`. See [Docs/value-fidelity.md](Docs/value-fidelity.md)
  for what `Value` keeps and loses.

## Testing

```bash
swift test
# The official conformance suite's server legs, with tasks kept in SQLite:
Scripts/conformance/run-official-conformance.sh 1.0.0
```

The conformance script clones the official SDK at the given ref, patches its
`everything-server` to use `SQLiteTaskStore`, and runs the default, 2025-11-25
and 2026-07-28 server legs against the official baselines. It needs Node 24.

## License

Apache License 2.0. See [LICENSE](LICENSE).
