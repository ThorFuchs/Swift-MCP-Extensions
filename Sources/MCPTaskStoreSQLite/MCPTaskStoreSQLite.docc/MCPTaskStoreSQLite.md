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

The store is built on Swift-SQLite 1.7 or later and, like every product of
this package, builds on Swift 6.2. None of Swift-SQLite's types are part of
its API.

The official conformance suite's server legs pass with the official
everything-server keeping its tasks in this store.

## Topics

### Essentials

- <doc:DurabilityAndRestarts>
- ``SQLiteTaskStore``
- ``SQLiteTaskStore/Options``

### Errors

- ``SQLiteTaskStoreError``
