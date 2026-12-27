import Foundation
import SQLite3

// Unix SQLite checks all ancestor paths, not only the final file. Keep the
// alias outside Transfers and prove that internal links are still denied.
@main enum HistoryAliasTest {
    private static let fm = FileManager.default
    private static let title = "收藏 🎞️\u{0}仍在"
    private static let payload = Data([0, 255, 37, 0, 9])

    private static func denied(_ file: URL) throws {
        do {
            _ = try HistorySQLite(file, create: false)
            fatalError("HistorySQLite followed an untrusted symlink")
        } catch HistorySQLite.Failure.sqlite(let code) where code & 255 == SQLITE_CANTOPEN {
            return
        }
    }

    private static func seed(_ file: URL) throws {
        let db = try HistorySQLite(file, create: true)
        let mode = try db.first("PRAGMA journal_mode=WAL")
        precondition(mode == "wal", "WAL was not enabled")
        try db.transaction {
            try db.execute("CREATE TABLE works(title TEXT NOT NULL, payload BLOB NOT NULL, extra BLOB NOT NULL)")
            try db.run("INSERT INTO works VALUES(?,?,?)", [.text(title), .bytes(payload), .bytes(Data())])
        }
    }

    private static func verify(_ file: URL) throws {
        let db = try HistorySQLite(file, create: false)
        var seen = 0
        try db.rows("SELECT title, payload, extra FROM works") { row in
            let stored = try row.text(0)
            let data = try row.data(1)
            let empty = try row.data(2)
            precondition(stored == title && data == payload && empty.isEmpty, "Row changed")
            seen += 1
            return true
        }
        let healthy = try db.first("PRAGMA quick_check(1)")
        precondition(seen == 1 && healthy == "ok", "Reopen changed library")
    }

    static func main() throws {
        let scratch = fm.temporaryDirectory.appendingPathComponent("HistoryAlias-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let physical = scratch.appendingPathComponent("private/var", isDirectory: true)
        let alias = scratch.appendingPathComponent("var", isDirectory: true)
        let relative = "mobile/容器 %23 🎞️/Transfers"
        let folder = physical.appendingPathComponent(relative, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: physical)
        let file = folder.appendingPathComponent("history.sqlite")
        let viaAlias = alias.appendingPathComponent(relative, isDirectory: true).appendingPathComponent("history.sqlite")
        try seed(viaAlias)
        try verify(file)
        try verify(viaAlias)
        #if canImport(Darwin) || canImport(Glibc)
        let leaf = folder.appendingPathComponent("indirect.sqlite")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: file)
        try denied(leaf)
        let linkedFolder = folder.deletingLastPathComponent().appendingPathComponent("linked", isDirectory: true)
        try fm.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        try denied(linkedFolder.appendingPathComponent("history.sqlite"))
        try verify(file)
        print("PASS: aliased container create + reopen, UTF-8 and BLOB, linked database and Transfers refused")
        #else
        print("PASS: aliased container create + reopen, UTF-8 and BLOB (Unix symlink assertions skipped)")
        #endif
    }
}
