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
``SQLiteTaskStore/open(path:options:)`` marks such tasks failed, with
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
  schema, version ``SQLiteTaskStore/schemaVersion``. A file written by a newer
  release has a higher version and is refused with
  ``SQLiteTaskStoreError/Code/storage``.
- Call ``SQLiteTaskStore/close()`` before discarding the store; later
  operations throw.

### Listing and expiry

`tasks/list` pages through an index on `(owner, created, id)`, so a page costs
the same however many tasks an owner has.
``SQLiteTaskStore/removeExpired(asOf:)`` deletes tasks past their time to live
through an index on the expiry time.

### Busy timeout and drive cache

``SQLiteTaskStore/Options/busyTimeout`` bounds how long a write waits for the
database lock (5 seconds by default). On Apple platforms,
``SQLiteTaskStore/Options/flushesDriveCache`` (on by default) also flushes the
drive's write cache on every commit; turn it off only if losing the last
writes on power loss is acceptable.

### Errors

Every error the store throws is a ``SQLiteTaskStoreError``; match on its
``SQLiteTaskStoreError/code``. Database failures have the code
``SQLiteTaskStoreError/Code/storage`` and carry the database's own error in
``SQLiteTaskStoreError/underlying``, for logs. Cancelling the calling task
while it waits for the database throws `CancellationError`.

### Limits and identity

- A task's JSON encoding, result and input requests included, is limited to
  ``SQLiteTaskStore/Options/maximumRecordBytes`` (8 MiB by default); larger
  tasks are refused with ``SQLiteTaskStoreError/Code/recordTooLarge``.
- Identifiers and owners compare byte for byte: two strings that differ only
  in Unicode normalization are different tasks and different owners, as in the
  SDK's `InMemoryTaskStore`.
