// SPDX-License-Identifier: Apache-2.0
// Built only with the `SQLite` package trait.
#if SQLite
import Foundation
import MCP
import SQLiteSwift

/// A durable `TaskStore` in one SQLite file.
///
/// Give it to a `TaskManager` (`TaskManager(store: store)`) to keep tasks across
/// restarts. Every write returns only after `COMMIT` succeeded with `synchronous=FULL`
/// (and `F_FULLFSYNC` on Apple platforms by default), so a task the server has
/// reported to a client survives a crash or power loss.
///
/// Each task is stored as the official `TaskRecord` encoding (its `Codable`
/// form, whose keys the SDK keeps stable across releases), next to the columns the
/// store queries: identifier, owner, status, creation and expiry time.
///
/// - Comparisons of identifiers and owners are exact: two strings that differ only
///   in Unicode normalization are different tasks and different owners, as in the
///   SDK's `InMemoryTaskStore`.
/// - ``update(_:ifUnchangedFrom:)`` is atomic: it compares and replaces inside one
///   write transaction.
/// - Listing pages through an index on `(owner, created, id)`, so a page costs the
///   same however many tasks an owner has.
/// - A task that was working or waiting for input when the process stopped has no
///   work behind it any more. ``open(path:options:)`` marks such tasks failed unless
///   ``Options/failsUnfinishedTasksOnOpen`` is off.
///
/// The store owns its database file: open one store per file and process, and call
/// ``close()`` before discarding it.
public final class SQLiteTaskStore: TaskStore {
    /// How the store behaves.
    public struct Options: Sendable, Hashable {
        /// The largest stored task, in bytes of its JSON encoding (result and input
        /// requests included). A larger task is refused with
        /// ``SQLiteTaskStoreError/Code/recordTooLarge``. Default 8 MiB.
        public var maximumRecordBytes: Int
        /// Whether ``SQLiteTaskStore/open(path:options:)`` marks tasks that were working
        /// or waiting for input as failed. Default `true`.
        public var failsUnfinishedTasksOnOpen: Bool
        /// The message of the error such a task fails with.
        public var restartFailureMessage: String
        /// How long a write waits for the database lock before it fails with
        /// ``SQLiteTaskStoreError/Code/storage``. Default 5 seconds, at most 10 minutes.
        public var busyTimeout: Duration
        /// Whether writes on Apple platforms also flush the drive's write cache
        /// (`F_FULLFSYNC`), so a returned write survives power loss. Default `true`;
        /// ignored on Linux.
        public var flushesDriveCache: Bool

        /// Creates options.
        ///
        /// - Parameters:
        ///   - maximumRecordBytes: See ``maximumRecordBytes``.
        ///   - failsUnfinishedTasksOnOpen: See ``failsUnfinishedTasksOnOpen``.
        ///   - restartFailureMessage: See ``restartFailureMessage``.
        ///   - busyTimeout: See ``busyTimeout``.
        ///   - flushesDriveCache: See ``flushesDriveCache``.
        public init(
            maximumRecordBytes: Int = 8 << 20,
            failsUnfinishedTasksOnOpen: Bool = true,
            restartFailureMessage: String = "The server restarted before the task finished",
            busyTimeout: Duration = .seconds(5),
            flushesDriveCache: Bool = true
        ) {
            self.maximumRecordBytes = maximumRecordBytes
            self.failsUnfinishedTasksOnOpen = failsUnfinishedTasksOnOpen
            self.restartFailureMessage = restartFailureMessage
            self.busyTimeout = busyTimeout
            self.flushesDriveCache = flushesDriveCache
        }
    }

    /// The version of the file's schema that this release writes. A file written by
    /// a newer release, with a higher version, is refused.
    public static let schemaVersion = 1

    /// The schema migrations, numbered from 1 up to ``schemaVersion``. The store owns
    /// its database file, so these are the file's complete migration list.
    static let migrations: [SQLiteMigration] = [
        SQLiteMigration(
            version: 1, name: "create mcp_tasks",
            sql: """
                CREATE TABLE mcp_tasks (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner TEXT,
                    status TEXT NOT NULL,
                    created REAL NOT NULL,
                    expires REAL,
                    record BLOB NOT NULL
                ) STRICT, WITHOUT ROWID;
                CREATE INDEX mcp_tasks_owner ON mcp_tasks (owner, created, id);
                CREATE INDEX mcp_tasks_expires ON mcp_tasks (expires) WHERE expires IS NOT NULL;
                CREATE INDEX mcp_tasks_unfinished ON mcp_tasks (status) WHERE status IN ('working', 'input_required');
                """)
    ]

    /// The database the store writes to.
    let database: SQLiteDatabase
    /// The options the store was opened with.
    public let options: Options

    /// The largest row the store reads back: the record plus 64 KiB for the other columns.
    private var rowBytes: Int { options.maximumRecordBytes + 65536 }

    private init(database: SQLiteDatabase, options: Options) {
        self.database = database
        self.options = options
    }

    /// Opens, and if needed creates and migrates, the task database at `path`.
    ///
    /// The file is opened in WAL mode with `synchronous=FULL`, so every write is on
    /// disk when it returns.
    ///
    /// - Parameters:
    ///   - path: The database file. It is created if it does not exist.
    ///   - options: The store's options.
    /// - Returns: The open store.
    /// - Throws: ``SQLiteTaskStoreError/Code/invalidOptions`` when an option is out of
    ///   range, and ``SQLiteTaskStoreError/Code/storage`` when the file cannot be
    ///   opened or migrated (for example, a file written by a newer release).
    public static func open(path: String, options: Options = Options()) async throws -> SQLiteTaskStore {
        var configuration = SQLiteConfiguration(path: path)
        guard options.busyTimeout >= .zero, options.busyTimeout <= .seconds(600) else {
            throw SQLiteTaskStoreError(.invalidOptions, "busyTimeout must be between 0 and 10 minutes")
        }
        configuration.busyTimeout = options.busyTimeout
        configuration.appleFullFSync = options.flushesDriveCache
        return try await open(configuration, options: options)
    }

    /// Opens the store with a full SQLiteSwift configuration. Internal so that no
    /// SQLiteSwift type is part of the public API; tests use it for in-memory files.
    static func open(_ configuration: SQLiteConfiguration, options: Options) async throws -> SQLiteTaskStore {
        guard options.maximumRecordBytes > 0,
            options.maximumRecordBytes <= configuration.limits.hardMaxResultBytes - 65536
        else {
            throw SQLiteTaskStoreError(
                .invalidOptions, "maximumRecordBytes must be positive and at most \(configuration.limits.hardMaxResultBytes - 65536)")
        }
        let database: SQLiteDatabase
        do {
            database = try await SQLiteDatabase.open(configuration, migrations: migrations)
        } catch {
            throw SQLiteTaskStoreError(.storage, "Could not open the task database", underlying: error)
        }
        let store = SQLiteTaskStore(database: database, options: options)
        if options.failsUnfinishedTasksOnOpen {
            do {
                _ = try await store.failUnfinishedTasks(at: Date())
            } catch {
                await database.close()
                throw error
            }
        }
        return store
    }

    /// Closes the database; later operations throw.
    public func close() async {
        await database.close()
    }

    // MARK: TaskStore

    /// Adds a new task and commits before returning.
    ///
    /// - Parameter record: The task to insert.
    /// - Throws: ``SQLiteTaskStoreError/Code/duplicateID`` when a task with the same
    ///   identifier exists, ``SQLiteTaskStoreError/Code/recordTooLarge``, or
    ///   a database error.
    public func insert(_ record: TaskRecord) async throws {
        let row = try Row(record, limit: options.maximumRecordBytes)
        let inserted = try await write { (transaction) throws(SQLiteError) -> Bool in
            guard try transaction.scalar("SELECT 1 FROM mcp_tasks WHERE id = ?", [.text(record.id)]) == nil else {
                return false
            }
            try transaction.execute(
                "INSERT INTO mcp_tasks (id, owner, status, created, expires, record) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(record.id), row.owner, row.status, row.created, row.expires, row.record])
            return true
        }
        guard inserted else {
            throw SQLiteTaskStoreError(.duplicateID, "A task with this identifier is already stored", taskID: record.id)
        }
    }

    /// Returns the task with `id`, or `nil`.
    ///
    /// - Parameter id: The task's identifier, compared byte for byte.
    /// - Returns: The stored task, or `nil` when there is none.
    /// - Throws: ``SQLiteTaskStoreError/Code/invalidRecord`` for a row that does not
    ///   decode, or ``SQLiteTaskStoreError/Code/storage``.
    public func record(id: String) async throws -> TaskRecord? {
        let bytes = rowBytes
        let stored = try await read { (transaction) throws(SQLiteError) -> [UInt8]? in
            try transaction.queryOne("SELECT record FROM mcp_tasks WHERE id = ?", [.text(id)], maxBytes: bytes)?.blob(0)
        }
        return try stored.map { try Self.decode($0, id: id) }
    }

    /// Replaces the stored task with the same identifier; does nothing for a task
    /// that is not stored, so a removed or expired task is never added back.
    ///
    /// - Parameter record: The task's new state.
    /// - Throws: ``SQLiteTaskStoreError/Code/recordTooLarge`` or
    ///   ``SQLiteTaskStoreError/Code/storage``.
    public func update(_ record: TaskRecord) async throws {
        let row = try Row(record, limit: options.maximumRecordBytes)
        try await write { (transaction) throws(SQLiteError) in
            try transaction.execute(
                "UPDATE mcp_tasks SET status = ?, expires = ?, record = ? WHERE id = ?",
                [row.status, row.expires, row.record, .text(record.id)])
        }
    }

    /// Atomically replaces the stored task with `record` when it is unchanged from
    /// `expected`.
    ///
    /// The stored task matches when its stored encoding is the encoding of
    /// `expected`, or when it decodes to a record equal to `expected`. The compare
    /// and the write run in one transaction.
    ///
    /// - Parameters:
    ///   - record: The task's new state.
    ///   - expected: The state the caller read before.
    /// - Returns: `true` when the task matched and was replaced; otherwise `false`.
    /// - Throws: ``SQLiteTaskStoreError/Code/recordTooLarge`` or
    ///   ``SQLiteTaskStoreError/Code/storage``.
    public func update(_ record: TaskRecord, ifUnchangedFrom expected: TaskRecord) async throws -> Bool {
        let row = try Row(record, limit: options.maximumRecordBytes)
        // An expected record that cannot be encoded can't be stored either; compare
        // by value only.
        let expectedBytes = try? Self.encode(expected)
        let bytes = rowBytes
        return try await translate { [database] () async throws(SQLiteError) -> Bool in
            try await database.writeOrRollback { (transaction) throws(SQLiteError) -> SQLiteTransactionOutcome<Bool> in
                guard
                    let stored = try transaction.queryOne(
                        "SELECT record FROM mcp_tasks WHERE id = ?", [.text(record.id)], maxBytes: bytes)?.blob(0),
                    expected.id.utf8.elementsEqual(record.id.utf8),
                    Self.matches(stored, expected: expected, expectedBytes: expectedBytes)
                else {
                    return .rollback(false)
                }
                try transaction.execute(
                    "UPDATE mcp_tasks SET status = ?, expires = ?, record = ? WHERE id = ?",
                    [row.status, row.expires, row.record, .text(record.id)])
                return .commit(true)
            }
        }
    }

    /// Removes the task with `id`; does nothing when there is none.
    ///
    /// - Parameter id: The task's identifier.
    /// - Throws: A database error.
    public func remove(id: String) async throws {
        try await write { (transaction) throws(SQLiteError) in
            try transaction.execute("DELETE FROM mcp_tasks WHERE id = ?", [.text(id)])
        }
    }

    /// Returns every task of `owner`, oldest first.
    ///
    /// Prefer ``records(owner:startingAt:limit:)``, which the SDK uses for
    /// `tasks/list`; this method reads every task of the owner.
    ///
    /// - Parameter owner: The principal, or `nil` for unowned tasks.
    /// - Returns: The owner's tasks, ordered by creation time, then identifier.
    /// - Throws: ``SQLiteTaskStoreError/Code/invalidRecord`` or ``SQLiteTaskStoreError/Code/storage``.
    public func records(owner: String?) async throws -> [TaskRecord] {
        let bytes = rowBytes
        let rows = try await read { (transaction) throws(SQLiteError) -> [(String, [UInt8])] in
            let ids = try transaction.query(
                "SELECT id FROM mcp_tasks WHERE owner IS ? ORDER BY created, id", [Self.owner(owner)],
                limits: SQLiteQueryLimits(maxRows: Int.max, maxBytes: transaction.limits.hardMaxResultBytes))
            return try Self.fetch(ids, in: transaction, maxBytes: bytes)
        }
        return try rows.map { try Self.decode($0.1, id: $0.0) }
    }

    /// Returns up to `limit` tasks of `owner`, oldest first, starting with the task
    /// `cursor` names.
    ///
    /// - Parameters:
    ///   - owner: The principal, or `nil` for unowned tasks.
    ///   - cursor: The identifier of the first task to return, or `nil` to start with
    ///     the oldest.
    ///   - limit: The most tasks to return.
    /// - Returns: The page, ordered by creation time, then identifier.
    /// - Throws: `MCPError.invalidParams` when `cursor` names no task of `owner`,
    ///   ``SQLiteTaskStoreError/Code/invalidRecord``, or ``SQLiteTaskStoreError/Code/storage``.
    public func records(owner: String?, startingAt cursor: String?, limit: Int) async throws -> [TaskRecord] {
        let bytes = rowBytes
        let ownerValue = Self.owner(owner)
        let page = try await read { (transaction) throws(SQLiteError) -> [(String, [UInt8])]? in
            var start: (created: SQLiteValue, id: String)?
            if let cursor {
                guard
                    let created = try transaction.scalar(
                        "SELECT created FROM mcp_tasks WHERE id = ? AND owner IS ?", [.text(cursor), ownerValue])
                else { return nil }
                start = (created, cursor)
            }
            guard limit > 0 else { return [] }
            let ids: [SQLiteRow]
            if let start {
                ids = try transaction.query(
                    """
                    SELECT id FROM mcp_tasks
                    WHERE owner IS ? AND (created > ? OR (created = ? AND id >= ?))
                    ORDER BY created, id LIMIT ?
                    """, [ownerValue, start.created, start.created, .text(start.id), .integer(Int64(limit))],
                    limits: SQLiteQueryLimits(maxRows: limit, maxBytes: transaction.limits.hardMaxResultBytes))
            } else {
                ids = try transaction.query(
                    "SELECT id FROM mcp_tasks WHERE owner IS ? ORDER BY created, id LIMIT ?",
                    [ownerValue, .integer(Int64(limit))], limits: SQLiteQueryLimits(maxRows: limit, maxBytes: transaction.limits.hardMaxResultBytes))
            }
            return try Self.fetch(ids, in: transaction, maxBytes: bytes)
        }
        guard let page else { throw MCPError.invalidParams("Invalid cursor") }
        return try page.map { try Self.decode($0.1, id: $0.0) }
    }

    /// Removes the tasks whose lifetime ended at `date` and returns their identifiers.
    ///
    /// - Parameter date: The point in time; a task expires when its `expiresAt` is at
    ///   or before it, as `TaskRecord.isExpired(at:)` decides.
    /// - Returns: The identifiers of the removed tasks.
    /// - Throws: A database error.
    public func removeExpired(asOf date: Date) async throws -> [String] {
        let cutoff = SQLiteValue.real(date.timeIntervalSinceReferenceDate)
        return try await write { (transaction) throws(SQLiteError) -> [String] in
            let rows = try transaction.query(
                "DELETE FROM mcp_tasks WHERE expires IS NOT NULL AND expires <= ? RETURNING id", [cutoff],
                limits: SQLiteQueryLimits(maxRows: Int.max, maxBytes: transaction.limits.hardMaxResultBytes))
            var ids: [String] = []
            ids.reserveCapacity(rows.count)
            for row in rows { ids.append(try row.text(0)) }
            return ids
        }
    }

    // MARK: Restart

    /// Marks every task that is working or waiting for input as failed, and returns
    /// their identifiers.
    ///
    /// The SDK keeps a task's work and its pending input in memory, so after a
    /// restart such a task can never finish. ``open(path:options:)`` calls this unless
    /// ``Options/failsUnfinishedTasksOnOpen`` is off. Call it yourself only when no
    /// `TaskManager` is using the store.
    ///
    /// - Parameter date: The tasks' new `lastUpdatedAt`.
    /// - Returns: The identifiers of the tasks that were marked failed.
    /// - Throws: ``SQLiteTaskStoreError/Code/invalidRecord`` or ``SQLiteTaskStoreError/Code/storage``.
    @discardableResult
    public func failUnfinishedTasks(at date: Date) async throws -> [String] {
        let bytes = rowBytes
        let unfinished = try await read { (transaction) throws(SQLiteError) -> [(String, [UInt8])] in
            let ids = try transaction.query(
                "SELECT id FROM mcp_tasks WHERE status IN ('working', 'input_required') ORDER BY id",
                limits: SQLiteQueryLimits(maxRows: Int.max, maxBytes: transaction.limits.hardMaxResultBytes))
            return try Self.fetch(ids, in: transaction, maxBytes: bytes)
        }
        var failed: [String] = []
        for (id, bytes) in unfinished {
            let expected = try Self.decode(bytes, id: id)
            var record = expected
            record.status = .failed
            record.statusMessage = options.restartFailureMessage
            record.error = .internalError(options.restartFailureMessage)
            record.inputRequests = [:]
            record.lastUpdatedAt = max(date, record.lastUpdatedAt)
            if try await update(record, ifUnchangedFrom: expected) { failed.append(id) }
        }
        return failed
    }

    // MARK: Encoding

    /// The columns of one task.
    private struct Row {
        let owner: SQLiteValue
        let status: SQLiteValue
        let created: SQLiteValue
        let expires: SQLiteValue
        let record: SQLiteValue

        init(_ record: TaskRecord, limit: Int) throws {
            let bytes = try SQLiteTaskStore.encode(record)
            guard bytes.count <= limit else {
                throw SQLiteTaskStoreError(
                    .recordTooLarge, "The task is \(bytes.count) bytes; the limit is \(limit)", taskID: record.id)
            }
            owner = SQLiteTaskStore.owner(record.owner)
            status = .text(record.status.rawValue)
            created = .real(record.createdAt.timeIntervalSinceReferenceDate)
            expires = record.expiresAt.map { .real($0.timeIntervalSinceReferenceDate) } ?? .null
            self.record = .blob(bytes)
        }
    }

    private static func owner(_ owner: String?) -> SQLiteValue {
        owner.map(SQLiteValue.text) ?? .null
    }

    /// The stored form: the record's `Codable` encoding with sorted keys, so the same
    /// record always has the same bytes.
    static func encode(_ record: TaskRecord) throws -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Array(try encoder.encode(record))
    }

    static func decode(_ bytes: [UInt8], id: String) throws -> TaskRecord {
        do {
            let record = try JSONDecoder().decode(TaskRecord.self, from: Data(bytes))
            guard record.id.utf8.elementsEqual(id.utf8) else {
                throw SQLiteTaskStoreError(.invalidRecord, "The stored row is filed under another task", taskID: id)
            }
            return record
        } catch let error as SQLiteTaskStoreError {
            throw error
        } catch {
            throw SQLiteTaskStoreError(
                .invalidRecord, "The stored row does not decode to a task", taskID: id, underlying: error)
        }
    }

    private static func matches(_ stored: [UInt8], expected: TaskRecord, expectedBytes: [UInt8]?) -> Bool {
        if let expectedBytes, stored == expectedBytes { return true }
        guard let decoded = try? JSONDecoder().decode(TaskRecord.self, from: Data(stored)) else { return false }
        // `String ==` treats canonically equivalent strings as equal; identifiers and
        // owners must match byte for byte.
        return decoded == expected && decoded.id.utf8.elementsEqual(expected.id.utf8)
            && exactlyEqual(decoded.owner, expected.owner)
    }

    private static func exactlyEqual(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.utf8.elementsEqual(rhs.utf8)
        default: false
        }
    }

    /// Reads the records of `ids`, each under the per-row byte limit.
    private static func fetch(_ ids: [SQLiteRow], in transaction: SQLiteTransaction, maxBytes: Int)
        throws(SQLiteError) -> [(String, [UInt8])]
    {
        var rows: [(String, [UInt8])] = []
        rows.reserveCapacity(ids.count)
        for idRow in ids {
            let id = try idRow.text(0)
            if let record = try transaction.queryOne(
                "SELECT record FROM mcp_tasks WHERE id = ?", [.text(id)], maxBytes: maxBytes)
            {
                rows.append((id, try record.blob(0)))
            }
        }
        return rows
    }

    // MARK: Transactions

    @discardableResult
    private func write<T: Sendable>(_ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> T)
        async throws -> T
    {
        try await translate { [database] () async throws(SQLiteError) -> T in try await database.write(body) }
    }

    private func read<T: Sendable>(_ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> T)
        async throws -> T
    {
        try await translate { [database] () async throws(SQLiteError) -> T in try await database.read(body) }
    }

    private func translate<T: Sendable>(_ operation: () async throws(SQLiteError) -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            if error.code == .interrupted { throw CancellationError() }
            throw SQLiteTaskStoreError(.storage, "The task database failed", underlying: error)
        }
    }
}

/// An error of ``SQLiteTaskStore``.
///
/// Match on ``code``; new codes can be added in a minor release, so a `switch` over
/// codes needs a `default` branch.
public struct SQLiteTaskStoreError: Error, Hashable, Sendable, CustomStringConvertible {
    /// What went wrong.
    public struct Code: Hashable, Sendable, CustomStringConvertible {
        private enum Value: Hashable, Sendable {
            case duplicateID, recordTooLarge, invalidRecord, invalidOptions, storage
        }
        private let value: Value
        private init(_ value: Value) { self.value = value }

        /// A task with this identifier is already stored.
        public static let duplicateID = Code(.duplicateID)
        /// A task's encoding is larger than ``SQLiteTaskStore/Options/maximumRecordBytes``.
        public static let recordTooLarge = Code(.recordTooLarge)
        /// A stored row does not decode to the task it is filed under.
        public static let invalidRecord = Code(.invalidRecord)
        /// An option is out of range.
        public static let invalidOptions = Code(.invalidOptions)
        /// The database file could not be opened, migrated, read or written.
        /// ``SQLiteTaskStoreError/underlying`` holds the database's own error.
        public static let storage = Code(.storage)

        /// The code's name, such as `duplicateID`.
        public var description: String { "\(value)" }
    }

    /// What went wrong.
    public var code: Code
    /// A description for logs.
    public var message: String
    /// The task the error is about, when there is one.
    public var taskID: String?
    /// The error that caused this one, such as the database's own error for
    /// ``Code/storage``. Not part of equality or hashing. Its type is an
    /// implementation detail that can change in any release.
    public var underlying: (any Error)?

    /// Creates an error.
    ///
    /// - Parameters:
    ///   - code: What went wrong.
    ///   - message: A description for logs.
    ///   - taskID: The task the error is about.
    ///   - underlying: The error that caused this one.
    public init(_ code: Code, _ message: String, taskID: String? = nil, underlying: (any Error)? = nil) {
        self.code = code
        self.message = message
        self.taskID = taskID
        self.underlying = underlying
    }

    /// `code: message`, with the task and the underlying error when there are any.
    public var description: String {
        var text = "\(code): \(message)"
        if let taskID { text += " (task \(taskID))" }
        if let underlying { text += ": \(underlying)" }
        return text
    }

    /// Compares code, message and task; ignores ``underlying``.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code && lhs.message == rhs.message && lhs.taskID == rhs.taskID
    }

    /// Hashes code, message and task.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(code)
        hasher.combine(message)
        hasher.combine(taskID)
    }
}
#endif
