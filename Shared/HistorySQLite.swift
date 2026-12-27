import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A connection belongs to the history store. Neither handles nor column
/// pointers escape a query. Errors carry result codes, never paths or SQL.
final class HistorySQLite {
    enum Failure: Error {
        case invalid, space, full, sqlite(Int32)

        var isBusy: Bool {
            guard case .sqlite(let code) = self else { return false }
            return code & 255 == SQLITE_BUSY || code & 255 == SQLITE_LOCKED
        }

        static func sqliteCode(_ code: Int32) -> Self {
            switch code & 255 {
            case SQLITE_FULL: return .space
            case SQLITE_TOOBIG: return .full
            case SQLITE_NOTADB, SQLITE_CORRUPT: return .invalid
            default: return .sqlite(code)
            }
        }
    }

    enum Value {
        case text(String), number(Int64), real(Double), bytes(Data), null
        static func optional(_ value: String?) -> Self { value.map(Self.text) ?? .null }
    }

    private let handle: OpaquePointer

    // The Unix VFS checks every component with SQLITE_OPEN_NOFOLLOW.
    // Resolve OS container aliases (/var -> /private/var) only above our
    // Transfers folder. Leave that folder and the database leaf untouched.
    private static func openPath(_ file: URL) -> String {
        #if canImport(Darwin) || canImport(Glibc)
        let folder = file.deletingLastPathComponent()
        let container = folder.deletingLastPathComponent()
        guard let resolved = realpath(container.path, nil) else { return file.path }
        defer { free(resolved) }
        return String(cString: resolved) + "/" + folder.lastPathComponent + "/" + file.lastPathComponent
        #else
        return file.path
        #endif
    }

    init(_ file: URL, create: Bool) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
            | (create ? SQLITE_OPEN_CREATE : 0)
        #if os(iOS)
        // Match the protection class of the old index and task checkpoints.
        let options = flags | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #else
        let options = flags
        #endif
        let result = sqlite3_open_v2(Self.openPath(file), &db, options, nil)
        guard result == SQLITE_OK, let db else {
            let code = db.map { sqlite3_extended_errcode($0) } ?? result
            if let db { sqlite3_close_v2(db) }
            throw Failure.sqliteCode(code == SQLITE_OK ? result : code)
        }
        handle = db
        try Self.check(sqlite3_busy_timeout(db, 1_500))
        try execute("PRAGMA trusted_schema=OFF")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA cache_size=-2048")
    }

    deinit { sqlite3_close_v2(handle) }

    private static func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw Failure.sqliteCode(result) }
    }

    /// Only constant statements from the store. All content uses bindings.
    func execute(_ sql: String) throws {
        try Self.check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    final class Statement {
        private let raw: OpaquePointer

        fileprivate init(_ db: OpaquePointer, _ sql: String) throws {
            var statement: OpaquePointer?
            try HistorySQLite.check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            guard let statement else { throw Failure.invalid }
            raw = statement
        }

        deinit { sqlite3_finalize(raw) }

        private func bind(_ value: Value, at slot: Int32) throws {
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let code: Int32
            switch value {
            case .text(let text):
                guard let n = Int32(exactly: text.utf8.count) else { throw Failure.full }
                code = text.withCString { sqlite3_bind_text(raw, slot, $0, n, copy) }
            case .bytes(let data):
                guard let n = Int32(exactly: data.count) else { throw Failure.full }
                code = data.isEmpty ? sqlite3_bind_zeroblob(raw, slot, 0) : data.withUnsafeBytes { sqlite3_bind_blob(raw, slot, $0.baseAddress, n, copy) }
            case .number(let number): code = sqlite3_bind_int64(raw, slot, number)
            case .real(let value):
                guard value.isFinite else { throw Failure.invalid }
                code = sqlite3_bind_double(raw, slot, value)
            case .null: code = sqlite3_bind_null(raw, slot)
            }
            try HistorySQLite.check(code)
        }

        func rows(_ values: [Value] = [], _ read: (Statement) throws -> Bool) throws {
            guard values.count == sqlite3_bind_parameter_count(raw) else { throw Failure.invalid }
            defer {
                sqlite3_reset(raw)
                sqlite3_clear_bindings(raw)
            }
            for (index, value) in values.enumerated() { try bind(value, at: Int32(index + 1)) }
            while true {
                let rc = sqlite3_step(raw)
                switch rc {
                case SQLITE_ROW: if try !read(self) { return }
                case SQLITE_DONE: return
                default: throw Failure.sqliteCode(rc)
                }
            }
        }

        func run(_ values: [Value]) throws {
            try rows(values) { _ in throw Failure.invalid }
        }

        func text(_ column: Int32) throws -> String {
            guard sqlite3_column_type(raw, column) == SQLITE_TEXT,
                  let bytes = sqlite3_column_text(raw, column) else { throw Failure.invalid }
            let count = Int(sqlite3_column_bytes(raw, column))
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }

        func data(_ column: Int32) throws -> Data {
            guard sqlite3_column_type(raw, column) == SQLITE_BLOB else { throw Failure.invalid }
            let count = Int(sqlite3_column_bytes(raw, column))
            if count == 0 { return Data() }
            guard let bytes = sqlite3_column_blob(raw, column) else { throw Failure.invalid }
            return Data(bytes: bytes, count: count)
        }

        func int(_ column: Int32) throws -> Int64 {
            guard sqlite3_column_type(raw, column) == SQLITE_INTEGER else { throw Failure.invalid }
            return sqlite3_column_int64(raw, column)
        }

        func real(_ column: Int32) throws -> Double {
            guard sqlite3_column_type(raw, column) == SQLITE_FLOAT ||
                    sqlite3_column_type(raw, column) == SQLITE_INTEGER else { throw Failure.invalid }
            let result = sqlite3_column_double(raw, column)
            guard result.isFinite else { throw Failure.invalid }
            return result
        }
    }

    func prepare(_ sql: String) throws -> Statement { try Statement(handle, sql) }

    func run(_ sql: String, _ values: [Value]) throws {
        try prepare(sql).run(values)
    }

    func rows(_ sql: String, _ values: [Value] = [], _ visit: (Statement) throws -> Bool) throws {
        try prepare(sql).rows(values, visit)
    }

    func int(_ sql: String, _ values: [Value] = []) throws -> Int64 {
        var output: Int64?
        try rows(sql, values) { row in output = try row.int(0); return false }
        guard let output else { throw Failure.invalid }
        return output
    }

    func first(_ sql: String, _ values: [Value] = []) throws -> String? {
        var output: String?
        try rows(sql, values) { row in output = try row.text(0); return false }
        return output
    }

    /// Another process may already be importing the old library. Wait only
    /// while acquiring the writer, never replay the transaction body. Keep
    /// SQLite's normal short timeout per attempt so cancellation is observed.
    private func acquire(_ command: String, progress: (() -> Int64)?) throws {
        guard let journalBytes = progress else { return try execute(command) }
        let absolute = ContinuousClock.now + .seconds(22)
        var idle = ContinuousClock.now + .seconds(8)
        var previous = journalBytes()
        var attempts = 0
        while true {
            try Task.checkCancellation()
            do {
                try execute(command)
                return
            } catch Failure.sqlite(let code) where code & 255 == SQLITE_BUSY {
                let now = ContinuousClock.now
                let size = journalBytes()
                if size > previous { previous = size; idle = now + .seconds(8) }
                attempts += 1
                guard now < absolute, now < idle, attempts < 15 else { throw Failure.sqlite(code) }
            }
        }
    }

    func configureVacuum(importProgress: (() -> Int64)?) throws {
        guard try int("PRAGMA auto_vacuum") != 2 else { return }
        try acquire("PRAGMA auto_vacuum=INCREMENTAL", progress: importProgress)
    }

    /// A competing checkpointer bypasses the busy handler and reports -1
    /// frame counts. Give that specific race a short grace period. An actual
    /// reader holding the journal must still trigger the normal WAL limit.
    func checkpoint() throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            var competing = false
            try rows("PRAGMA wal_checkpoint(TRUNCATE)") { row in
                let busy = try row.int(0), frames = try row.int(1)
                competing = busy != 0 && frames < 0
                return false
            }
            guard competing, ContinuousClock.now < deadline else { return }
            try Task.checkCancellation()
            sqlite3_sleep(25)
        }
    }

    func transaction<T>(write: Bool = true, importProgress: (() -> Int64)? = nil,
                        retryWriter: Bool = false, _ body: () throws -> T) throws -> T {
        if write {
            do { try acquire("BEGIN IMMEDIATE", progress: importProgress) }
            catch let error as Failure where retryWriter && importProgress == nil && error.isBusy &&
                    !Thread.isMainThread && sqlite3_get_autocommit(handle) != 0 {
                // Only retry admission. A second BEGIN has the same bounded
                // busy timeout. Never replay SQL, COMMIT or the caller's body.
                try Task.checkCancellation()
                sqlite3_sleep(100)
                try Task.checkCancellation()
                try execute("BEGIN IMMEDIATE")
            }
        } else { try execute("BEGIN") }
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try? execute("ROLLBACK") }
            throw error
        }
    }
}
