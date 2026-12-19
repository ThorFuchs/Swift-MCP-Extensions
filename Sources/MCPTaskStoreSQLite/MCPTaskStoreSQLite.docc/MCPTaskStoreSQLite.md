# ``MCPTaskStoreSQLite``

A durable task store for the official MCP Swift SDK: tasks survive restarts and crashes.

## Overview

The official SDK's `TaskManager` keeps tasks in an `InMemoryTaskStore` by
default, so every task is lost when the process stops. ``SQLiteTaskStore``
conforms to the SDK's `TaskStore` protocol and keeps tasks in one SQLite file.

```swift
import MCP
import MCPTaskStoreSQLite

let store = try await SQLiteTaskStore.open(path: "/var/lib/my-server/tasks.sqlite")
let tasks = TaskManager(store: store, configuration: [.defaultTimeToLive(.seconds(600))])
await server.serveTasks(with: tasks)
// ...
await store.close()
```

The store is built on Swift-SQLite, which needs Swift 6.4, so the module is
behind the opt-in `SQLite` package trait:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-MCP-Extensions.git", from: "0.1.0",
         traits: ["SQLite"]),
// ...
.product(name: "MCPTaskStoreSQLite", package: "Swift-MCP-Extensions"),
```

> Note: The store's API exists only with the `SQLite` trait. Documentation
> built without it, such as on the Swift Package Index, shows these articles
> but no symbols; build the full reference with `Scripts/docs.sh` on Swift 6.4.

The official conformance suite's server legs pass with the official
everything-server keeping its tasks in this store.

## Topics

### Essentials

- <doc:DurabilityAndRestarts>
- ``SQLiteTaskStore``
- ``SQLiteTaskStore/Options``

### Errors

- ``SQLiteTaskStoreError``
