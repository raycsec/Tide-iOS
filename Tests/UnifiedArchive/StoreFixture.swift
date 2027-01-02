import Foundation

// Temporary host storage adapter for exercising the shipping RecordStore and
// HistorySQLite transaction code (not a replacement for testing the real app
// schema on iOS). Every test invocation gets a new private scratch directory.
final class HistoryDatabase {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("TideUnifiedFixture-" + UUID().uuidString)
    private static var file: URL { root.appendingPathComponent("db/history.sqlite") }
    let sql: HistorySQLite
    static func hasInput() throws -> Bool { FileManager.default.fileExists(atPath: file.path) }
    init(maintenanceOnly: Bool = false) throws {
        if !maintenanceOnly { try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true) }
        sql = try HistorySQLite(Self.file, create: !maintenanceOnly)
        if !maintenanceOnly {
            try sql.execute("CREATE TABLE IF NOT EXISTS works (key TEXT PRIMARY KEY, data BLOB NOT NULL); CREATE TABLE IF NOT EXISTS favorites(key TEXT PRIMARY KEY); CREATE TABLE IF NOT EXISTS hidden(key TEXT PRIMARY KEY, until REAL NOT NULL)")
        }
    }
    func write<T>(removing: Bool = false, retryWriter: Bool, _ body: () throws -> T) throws -> T {
        try sql.transaction(retryWriter: retryWriter, body)
    }
    func ensureSpace(_ bytes: Int64 = 0) throws {}
    func verifyFile() throws { guard try sql.first("PRAGMA quick_check") == "ok" else { throw HistorySQLite.Failure.invalid } }
    func upsert(_ value: HistoryItem, version: UUID, budget: inout Int64) throws {
        try sql.run("INSERT OR REPLACE INTO works VALUES(?,?)", [.text(HistoryFavorites.key(value)), .bytes(try JSONEncoder().encode(value))])
    }
    func item(_ key: String) throws -> HistoryItem? {
        var result: HistoryItem?
        try sql.rows("SELECT data FROM works WHERE key=?", [.text(key)]) {
            result = try JSONDecoder().decode(HistoryItem.self, from: $0.data(0)); return false
        }
        return result
    }
    func favorite(_ key: String, enabled: Bool) throws { try sql.run("INSERT OR IGNORE INTO favorites VALUES(?)", [.text(key)]) }
    func favorites() throws -> Set<String> {
        var result = Set<String>()
        try sql.rows("SELECT key FROM favorites") { result.insert(try $0.text(0)); return true }
        return result
    }
    func page(before cursor: HistoryItem?, limit: Int, favoritesOnly: Bool, search: String, excluding: Set<String>, strict: Bool) throws -> [HistoryItem] {
        var result = [HistoryItem]()
        try sql.rows("SELECT data FROM works WHERE key > ? ORDER BY key LIMIT ?", [.text(cursor.map(HistoryFavorites.key) ?? ""), .number(Int64(limit))]) {
            result.append(try JSONDecoder().decode(HistoryItem.self, from: $0.data(0))); return true
        }
        return result
    }
}
