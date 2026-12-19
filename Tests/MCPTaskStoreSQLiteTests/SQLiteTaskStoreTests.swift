// SPDX-License-Identifier: Apache-2.0
// Built only with the `SQLite` package trait.
#if SQLite
import Foundation
import MCP
import SQLiteSwift
import Testing

@testable import MCPTaskStoreSQLite

/// A temporary directory holding one database file, removed at the end of the test.
private struct TemporaryDatabase: ~Copyable {
    let directory: URL
    var path: String { directory.appendingPathComponent("tasks.sqlite").path }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "mcp-task-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private let epoch = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func task(
    _ id: String, owner: String? = nil, created: Date = epoch, status: TaskStatus = .working,
    timeToLive: Duration? = nil, result: Value? = nil
) -> TaskRecord {
    TaskRecord(
        id: id, protocolVersion: "2026-07-28", method: "tools/call", createdAt: created, owner: owner,
        timeToLive: timeToLive, pollInterval: .milliseconds(500), status: status, result: result)
}

@Suite("SQLiteTaskStore")
struct SQLiteTaskStoreTests {
    @Test("A task reads back as inserted, and a second insert of its id is refused")
    func insertAndRead() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        var record = task("a", owner: "alice", timeToLive: .seconds(60))
        record.statusMessage = "Collecting"
        record.inputRequests = ["q1": .elicitation(message: "Include drafts?")]
        try await store.insert(record)
        #expect(try await store.record(id: "a") == record)
        #expect(try await store.record(id: "missing") == nil)
        let error = await #expect(throws: SQLiteTaskStoreError.self) { try await store.insert(record) }
        #expect(error?.code == .duplicateID)
        #expect(error?.taskID == "a")
        await store.close()
    }

    @Test("update replaces a stored task and never adds back a removed one")
    func updateDoesNotResurrect() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        var record = task("a")
        try await store.insert(record)
        record.status = .completed
        record.result = ["content": [["type": "text", "text": "done"]]]
        try await store.update(record)
        #expect(try await store.record(id: "a")?.status == .completed)
        try await store.remove(id: "a")
        try await store.update(record)
        #expect(try await store.record(id: "a") == nil)
        await store.close()
    }

    @Test("Compare-and-set succeeds once against the stored state and fails on a stale expectation")
    func compareAndSet() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let original = task("a")
        try await store.insert(original)
        var first = original
        first.statusMessage = "first"
        var second = original
        second.statusMessage = "second"
        #expect(try await store.update(first, ifUnchangedFrom: original))
        #expect(try await store.update(second, ifUnchangedFrom: original) == false)
        #expect(try await store.record(id: "a")?.statusMessage == "first")
        // Missing task.
        #expect(try await store.update(task("b"), ifUnchangedFrom: task("b")) == false)
        await store.close()
    }

    @Test("Compare-and-set accepts both the record a caller wrote and the record it read back")
    func compareAndSetAfterRoundTrip() async throws {
        // `Value.double(1)` encodes as `1` and decodes as `.int(1)`: the record read
        // back differs from the one written, but both describe the stored task.
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let written = task("a", status: .completed, result: ["score": .double(1), "ratio": .double(0.1)])
        try await store.insert(written)
        let readBack = try #require(try await store.record(id: "a"))
        var next = written
        next.statusMessage = "one"
        #expect(try await store.update(next, ifUnchangedFrom: written))
        let readBackNext = try #require(try await store.record(id: "a"))
        next.statusMessage = "two"
        #expect(try await store.update(next, ifUnchangedFrom: readBackNext))
        #expect(try await store.update(next, ifUnchangedFrom: readBack) == false)
        await store.close()
    }

    @Test("Concurrent compare-and-set writers: exactly one wins")
    func concurrentCompareAndSet() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let original = task("a")
        try await store.insert(original)
        let wins = try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<16 {
                group.addTask {
                    var record = original
                    record.statusMessage = "writer \(index)"
                    return try await store.update(record, ifUnchangedFrom: original)
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(wins == 1)
        await store.close()
    }

    @Test("Identifiers and owners compare byte for byte, not by canonical equivalence")
    func exactStrings() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        #expect(composed == decomposed)  // Swift treats them as equal.
        try await store.insert(task(composed, owner: composed))
        try await store.insert(task(decomposed, owner: decomposed, created: epoch + 1))
        #expect(try await store.record(id: composed)?.owner?.utf8.elementsEqual(composed.utf8) == true)
        #expect(try await store.record(id: decomposed)?.owner?.utf8.elementsEqual(decomposed.utf8) == true)
        let composedTasks = try await store.records(owner: composed)
        #expect(composedTasks.count == 1)
        #expect(composedTasks.first?.id.utf8.elementsEqual(composed.utf8) == true)
        await #expect(throws: MCPError.self) {
            _ = try await store.records(owner: composed, startingAt: decomposed, limit: 10)
        }
        await store.close()
    }

    @Test("Paging walks an owner's tasks oldest first, ties broken by id")
    func paging() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        // Two tasks share a creation time; c is oldest.
        try await store.insert(task("b", owner: "alice", created: epoch + 10))
        try await store.insert(task("a", owner: "alice", created: epoch + 10))
        try await store.insert(task("c", owner: "alice", created: epoch))
        try await store.insert(task("d", owner: "alice", created: epoch + 20))
        try await store.insert(task("x", owner: "bob", created: epoch))
        try await store.insert(task("n", owner: nil, created: epoch))

        #expect(try await store.records(owner: "alice").map(\.id) == ["c", "a", "b", "d"])
        #expect(try await store.records(owner: nil).map(\.id) == ["n"])

        var pages: [[String]] = []
        var cursor: String?
        repeat {
            // The SDK asks for one more than a page and uses the extra task as the cursor.
            let page = try await store.records(owner: "alice", startingAt: cursor, limit: 3)
            pages.append(page.prefix(2).map(\.id))
            cursor = page.count == 3 ? page[2].id : nil
        } while cursor != nil
        #expect(pages == [["c", "a"], ["b", "d"]])

        #expect(try await store.records(owner: "alice", startingAt: "a", limit: 0).isEmpty)
        await #expect(throws: MCPError.self) {
            _ = try await store.records(owner: "alice", startingAt: "x", limit: 2)
        }
        await #expect(throws: MCPError.self) {
            _ = try await store.records(owner: "alice", startingAt: "nope", limit: 2)
        }
        await store.close()
    }

    @Test("The store pages like InMemoryTaskStore")
    func pagingMatchesInMemoryStore() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let reference = InMemoryTaskStore()
        for index in 0..<40 {
            let record = task(
                String(format: "t%02d", (index * 7) % 40), owner: index % 3 == 0 ? nil : "p\(index % 2)",
                created: epoch + Double(index % 5))
            try await store.insert(record)
            await reference.insert(record)
        }
        for owner in [nil, "p0", "p1"] as [String?] {
            #expect(try await store.records(owner: owner) == reference.records(owner: owner))
            for cursor in await reference.records(owner: owner).map(\.id) {
                for limit in [1, 2, 5] {
                    #expect(
                        try await store.records(owner: owner, startingAt: cursor, limit: limit)
                            == reference.records(owner: owner, startingAt: cursor, limit: limit))
                }
            }
        }
        await store.close()
    }

    @Test("removeExpired removes exactly the tasks TaskRecord.isExpired reports")
    func removeExpired() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        let records = [
            task("short", timeToLive: .milliseconds(1500)),
            task("edge", timeToLive: .seconds(2)),
            task("long", timeToLive: .seconds(60)),
            task("forever"),
        ]
        for record in records { try await store.insert(record) }
        let now = epoch + 2
        let removed = try await store.removeExpired(asOf: now)
        #expect(Set(removed) == Set(records.filter { $0.isExpired(at: now) }.map(\.id)))
        #expect(Set(removed) == ["short", "edge"])
        #expect(try await store.records(owner: nil).map(\.id).sorted() == ["forever", "long"])
        #expect(try await store.removeExpired(asOf: now).isEmpty)
        await store.close()
    }

    @Test("Tasks survive a reopen; unfinished ones are marked failed")
    func restart() async throws {
        let db = try TemporaryDatabase()
        do {
            let store = try await SQLiteTaskStore.open(path: db.path)
            try await store.insert(task("working"))
            var waiting = task("waiting", status: .inputRequired)
            waiting.inputRequests = ["q": .elicitation(message: "?")]
            try await store.insert(waiting)
            try await store.insert(task("done", status: .completed, result: ["content": []]))
            await store.close()
        }
        let store = try await SQLiteTaskStore.open(path: db.path)
        for id in ["working", "waiting"] {
            let record = try #require(try await store.record(id: id))
            #expect(record.status == .failed)
            #expect(record.error != nil)
            #expect(record.inputRequests.isEmpty)
        }
        #expect(try await store.record(id: "done")?.status == .completed)
        #expect(try await store.failUnfinishedTasks(at: Date()).isEmpty)
        await store.close()
    }

    @Test("With failsUnfinishedTasksOnOpen off, a reopen leaves tasks as they were")
    func restartWithoutFailing() async throws {
        let db = try TemporaryDatabase()
        let options = SQLiteTaskStore.Options(failsUnfinishedTasksOnOpen: false)
        do {
            let store = try await SQLiteTaskStore.open(path: db.path, options: options)
            try await store.insert(task("working"))
            await store.close()
        }
        let store = try await SQLiteTaskStore.open(path: db.path, options: options)
        #expect(try await store.record(id: "working")?.status == .working)
        await store.close()
    }

    @Test("A task larger than maximumRecordBytes is refused")
    func recordTooLarge() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(
            path: db.path, options: SQLiteTaskStore.Options(maximumRecordBytes: 4096))
        let big = task("big", status: .completed, result: ["text": .string(String(repeating: "x", count: 8192))])
        let insertError = await #expect(throws: SQLiteTaskStoreError.self) { try await store.insert(big) }
        #expect(insertError?.code == .recordTooLarge)
        #expect(insertError?.taskID == "big")
        try await store.insert(task("small"))
        let updateError = await #expect(throws: SQLiteTaskStoreError.self) {
            try await store.update(big.withID("small"))
        }
        #expect(updateError?.code == .recordTooLarge)
        let conditionalError = await #expect(throws: SQLiteTaskStoreError.self) {
            _ = try await store.update(big.withID("small"), ifUnchangedFrom: task("small"))
        }
        #expect(conditionalError?.code == .recordTooLarge)
        await store.close()
    }

    @Test("Options that do not fit the configuration are refused")
    func invalidOptions() async throws {
        let db = try TemporaryDatabase()
        for options in [
            SQLiteTaskStore.Options(maximumRecordBytes: 0),
            SQLiteTaskStore.Options(busyTimeout: .seconds(-1)),
            SQLiteTaskStore.Options(busyTimeout: .seconds(601)),
        ] {
            let error = await #expect(throws: SQLiteTaskStoreError.self) {
                _ = try await SQLiteTaskStore.open(path: db.path, options: options)
            }
            #expect(error?.code == .invalidOptions)
        }
    }

    @Test("Durability options reach the database, and a store opens with both settings")
    func durabilityOptions() async throws {
        let db = try TemporaryDatabase()
        let options = SQLiteTaskStore.Options(busyTimeout: .milliseconds(250), flushesDriveCache: false)
        let store = try await SQLiteTaskStore.open(path: db.path, options: options)
        try await store.insert(task("a"))
        #expect(try await store.record(id: "a") != nil)
        #expect(store.options.busyTimeout == .milliseconds(250))
        #expect(store.options.flushesDriveCache == false)
        await store.close()
    }

    @Test("The schema version matches the migrations")
    func schemaVersion() {
        #expect(SQLiteTaskStore.schemaVersion == SQLiteTaskStore.migrations.count)
        #expect(SQLiteTaskStore.migrations.map(\.version) == Array(1...SQLiteTaskStore.schemaVersion))
    }

    @Test("A file that is not a task database is refused with a storage error")
    func notADatabase() async throws {
        let db = try TemporaryDatabase()
        try Data(repeating: 0x42, count: 8192).write(to: URL(fileURLWithPath: db.path))
        let error = await #expect(throws: SQLiteTaskStoreError.self) {
            _ = try await SQLiteTaskStore.open(path: db.path)
        }
        #expect(error?.code == .storage)
        #expect(error?.underlying != nil)
    }

    @Test("A file written by a newer release is refused")
    func newerSchema() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        try await store.database.write { (transaction) throws(SQLiteError) in
            try transaction.execute("PRAGMA user_version = \(SQLiteTaskStore.schemaVersion + 1)")
        }
        await store.close()
        let error = await #expect(throws: SQLiteTaskStoreError.self) {
            _ = try await SQLiteTaskStore.open(path: db.path)
        }
        #expect(error?.code == .storage)
    }

    @Test("Operations after close throw storage errors")
    func afterClose() async throws {
        let db = try TemporaryDatabase()
        let store = try await SQLiteTaskStore.open(path: db.path)
        await store.close()
        let error = await #expect(throws: SQLiteTaskStoreError.self) { try await store.insert(task("a")) }
        #expect(error?.code == .storage)
    }

    @Test("Errors compare by code, message and task, and describe themselves")
    func errorValue() {
        struct Cause: Error, CustomStringConvertible { var description: String { "disk on fire" } }
        let plain = SQLiteTaskStoreError(.storage, "Write failed", taskID: "t")
        let caused = SQLiteTaskStoreError(.storage, "Write failed", taskID: "t", underlying: Cause())
        #expect(plain == caused)
        #expect(plain.hashValue == caused.hashValue)
        #expect(plain != SQLiteTaskStoreError(.invalidRecord, "Write failed", taskID: "t"))
        #expect(caused.description == "storage: Write failed (task t): disk on fire")
        #expect(SQLiteTaskStoreError(.duplicateID, "Twice").description == "duplicateID: Twice")
        let codes: [SQLiteTaskStoreError.Code] = [.duplicateID, .recordTooLarge, .invalidRecord, .invalidOptions, .storage]
        #expect(Set(codes).count == 5)
        #expect(codes.map(\.description) == ["duplicateID", "recordTooLarge", "invalidRecord", "invalidOptions", "storage"])
    }
}

extension TaskRecord {
    fileprivate func withID(_ id: String) -> TaskRecord {
        TaskRecord(
            id: id, protocolVersion: protocolVersion, method: method, createdAt: createdAt, owner: owner,
            timeToLive: timeToLive, pollInterval: pollInterval, status: status, statusMessage: statusMessage,
            lastUpdatedAt: lastUpdatedAt, inputRequests: inputRequests, result: result, error: error)
    }
}
#endif
