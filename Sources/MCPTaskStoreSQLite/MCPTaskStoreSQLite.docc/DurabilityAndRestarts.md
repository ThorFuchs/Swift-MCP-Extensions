# Durability and restarts

What the store promises, and what happens to tasks when the process stops.

## Overview

### Durability

Every write returns only after its `COMMIT` succeeded with `synchronous=FULL`
(and `F_FULLFSYNC` on Apple platforms by default). A task the server has
reported to a client is on disk, and survives a crash or a power loss.

Each task is stored as the official `TaskRecord` encoding, its `Codable` form,
whose keys the SDK keeps stable across releases, next to the columns the store
queries: identifier, owner, status, creation and expiry time.

### Restarts

A task that was working or waiting for input when the process stopped has no
work behind it any more: the code that ran it lived in the old process.
``SQLiteTaskStore/open(_:options:)`` marks such tasks failed, with
``SQLiteTaskStore/Options/restartFailureMessage``, as the official SDK's task
design asks of durable stores. Clients polling them then see a final state
instead of waiting forever.

Turn this off with `failsUnfinishedTasksOnOpen: false` if you resume work
yourself, and call ``SQLiteTaskStore/failUnfinishedTasks(at:)`` when you
decide.

### Concurrency

- ``SQLiteTaskStore/update(_:ifUnchangedFrom:)`` is atomic: it compares and
  replaces inside one write transaction. (The protocol's default
  implementation is not.)
- One store per file and process. The store owns its database file and its
  schema migrations (``SQLiteTaskStore/migrations``).
- Call ``SQLiteTaskStore/close()`` before discarding the store; later
  operations throw.

### Listing and expiry

`tasks/list` pages through an index on `(owner, created, id)`, so a page costs
the same however many tasks an owner has.
``SQLiteTaskStore/removeExpired(asOf:)`` deletes tasks past their time to live
through an index on the expiry time.

### Limits and identity

- A task's JSON encoding, result and input requests included, is limited to
  ``SQLiteTaskStore/Options/maximumRecordBytes`` (8 MiB by default); larger
  tasks are refused with
  ``SQLiteTaskStoreError/recordTooLarge(bytes:limit:)``.
- Identifiers and owners compare byte for byte: two strings that differ only
  in Unicode normalization are different tasks and different owners, as in the
  SDK's `InMemoryTaskStore`.
