import Foundation
#if MAIN_APP && os(iOS) && canImport(os.proc)
import os.proc
#endif

/// One database for the app and share extension. The caller serializes the
/// connection in this process. SQLite arbitrates read/write transactions
/// across processes. Heavy work (JSON archives and media) stays outside SQL.
final class HistoryDatabase {
    typealias SQL = HistorySQLite
    typealias Value = SQL.Value
    typealias Failure = SQL.Failure
    typealias Stamp = StorageMaintenance.Stamp

    let sql: SQL
    private let fileNumber: UInt64?
    private let identifier: String
    private static var marker: URL { Space.root.appendingPathComponent("history.ready") }
    private static var journal: URL { Space.root.appendingPathComponent("history.sqlite-wal") }
    private static let mib: Int64 = 1 << 20
    // Only fixed-width, nonunique digests can be sorted in bulk. Keep
    // the unique key, variable-length aliases and references live on insert.
    private static let digestIndexes = [
        "CREATE INDEX original ON works(source)",
        "CREATE INDEX same_id ON works(identity)",
        "CREATE INDEX cover ON works(snapshot)"
    ]
    private static let schema = """
        CREATE TABLE meta(id TEXT NOT NULL PRIMARY KEY, firstOpen REAL NOT NULL,
                          oldSize INTEGER, oldDate REAL, oldNumber TEXT);
        CREATE TABLE works(
            key TEXT NOT NULL PRIMARY KEY, updated REAL NOT NULL, title TEXT NOT NULL,
            site TEXT NOT NULL, source TEXT NOT NULL, alias TEXT, identity TEXT NOT NULL,
            snapshot TEXT NOT NULL, version TEXT NOT NULL, payload BLOB NOT NULL
        );
        CREATE INDEX recent ON works(updated DESC,key DESC);
        CREATE INDEX short_link ON works(alias) WHERE alias IS NOT NULL;
        CREATE TABLE extra_files(key TEXT NOT NULL REFERENCES works(key) ON DELETE CASCADE,
                                  name TEXT NOT NULL, PRIMARY KEY(key,name)) WITHOUT ROWID;
        CREATE INDEX extras ON extra_files(name);
        CREATE TABLE favorites(key TEXT NOT NULL PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE hidden(key TEXT NOT NULL PRIMARY KEY, until REAL NOT NULL) WITHOUT ROWID;
        PRAGMA user_version=2;
        """

    /// Missing, unavailable and malformed files have different meanings.
    /// Never create a second empty library over unreadable data.
    private static func exists(_ file: URL) throws -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: file.path); return true }
        catch CocoaError.fileReadNoSuchFile { return false }
        catch CocoaError.fileNoSuchFile { return false }
    }

    private static func checkedFile(_ file: URL) throws -> Stamp? {
        if let stamp = Stamp(file) { return stamp }
        guard try !exists(file) else { throw Failure.invalid }
        return nil
    }

    /// Pure reads must not create a library or claim a migration slot on
    /// first run. Treat only confirmed absence as empty, never an I/O error.
    static func hasInput() throws -> Bool {
        guard StorageMaintenance.directory(Space.root) else { throw Failure.invalid }
        for file in [HistoryItem.path, HistoryItem.legacyPath, marker, journal,
                     Space.root.appendingPathComponent("history.sqlite-shm")] {
            if try exists(file) { return true }
        }
        return false
    }

    init(maintenanceOnly: Bool = false) throws {
        guard StorageMaintenance.directory(Space.root) else { throw Failure.invalid }
        let file = HistoryItem.path
        let stamp = try Self.checkedFile(file)
        let marker = try Self.checkedFile(Self.marker)
        // Housekeeping can use only a verified, fully installed library.
        // It must never initialize an empty store or import legacy history.
        if maintenanceOnly, marker == nil || stamp == nil { throw Failure.invalid }
        if marker != nil && (stamp?.bytes ?? 0) < 512 { throw Failure.invalid }
        if stamp == nil {
            guard DownloadBudget.permitsWrite(256 * 1024, at: Space.root),
                  try Self.checkedFile(Self.journal) == nil,
                  try Self.checkedFile(Space.root.appendingPathComponent("history.sqlite-shm")) == nil
            else { throw Failure.space }
        }
        let db = try SQL(file, create: stamp == nil)
        let version = try db.int("PRAGMA user_version")
        guard version == 2 || (version == 1 && !maintenanceOnly) ||
                (version == 0 && marker == nil) else { throw Failure.invalid }
        let importing = version == 0 && Stamp(HistoryItem.legacyPath) != nil
        let progress: (() -> Int64)? = importing ? { Stamp(Self.journal)?.bytes ?? 0 } : nil
        if version == 0 {
            guard try db.int("SELECT count(*) FROM sqlite_master") == 0 ||
                    (1...2).contains(db.int("PRAGMA user_version")) else { throw Failure.invalid }
            try db.execute("PRAGMA temp_store=FILE")
            try db.configureVacuum(importProgress: progress)
        }
        let journalMode = maintenanceOnly ? "PRAGMA journal_mode" : "PRAGMA journal_mode=WAL"
        guard try db.first(journalMode) == "wal" else { throw Failure.invalid }
        try db.execute("""
            PRAGMA synchronous=FULL;
            PRAGMA journal_size_limit=2097152;
            PRAGMA wal_autocheckpoint=256;
            """)
        if version == 0 {
            // A second process can finish an import while this process is
            // waiting for the writer. Recheck under the transaction lock.
            try db.transaction(importProgress: progress) {
                if try db.int("PRAGMA user_version") == 0 { try Self.install(db) }
            }
            // Reclaim the initial bulk journal as soon as readers permit.
            try db.checkpoint()
        }
        let installedVersion = try db.int("PRAGMA user_version")
        guard installedVersion == 1 || installedVersion == 2,
              let id = try db.first("SELECT id FROM meta"), UUID(uuidString: id) != nil,
              let installed = Stamp(file) else { throw Failure.invalid }
        if maintenanceOnly, installed.fileNumber != stamp?.fileNumber { throw Failure.invalid }
        if try Self.checkedFile(Self.marker) == nil {
            guard !maintenanceOnly else { throw Failure.invalid }
            guard try db.first("PRAGMA quick_check(1)") == "ok" else { throw Failure.invalid }
            try Data(id.utf8).write(to: Self.marker, options: .atomic)
        }
        sql = db
        fileNumber = installed.fileNumber
        identifier = id
        try verifyFile()
        if installedVersion == 1 { try upgradeWebRoutes() }
    }

    /// Version 1 stripped hash routes along with ordinary anchor links.
    /// Change only the derived key. Snapshot paths, raw payloads, dates and
    /// file references must survive the upgrade, or the whole change rolls back.
    private func upgradeWebRoutes() throws {
        try write {
            let current = try sql.int("PRAGMA user_version")
            if current == 2 { return }
            guard current == 1 else { throw Failure.invalid }
            try sql.execute("PRAGMA defer_foreign_keys=ON")
            var cursor: Int64 = 0
            while true {
                try Task.checkCancellation()
                var updates = [(String, String)]()
                var count = 0
                try sql.rows("""
                    SELECT rowid,key,payload FROM works
                    WHERE rowid>? AND site=? AND instr(payload,x'23')>0
                    ORDER BY rowid LIMIT 128
                    """, [.number(cursor), .text(Site.web.rawValue)]) { row in
                    cursor = try row.int(0)
                    count += 1
                    let item = try JSONDecoder().decode(HistoryItem.self, from: row.data(2))
                    guard item.site == .web, HistoryFavorites.routed(item.url) else { return true }
                    let previous = try row.text(1)
                    guard previous == HistoryFavorites.derivedKey(item, includingRoute: false) else { throw Failure.invalid }
                    let next = HistoryFavorites.key(item)
                    if previous != next { updates.append((previous, next)) }
                    return true
                }
                for (previous, next) in updates {
                    let values: [Value] = [.text(next), .text(previous)]
                    try sql.run("UPDATE works SET key=? WHERE key=?", values)
                    try sql.run("UPDATE extra_files SET key=? WHERE key=?", values)
                    try Self.moveFavorite(sql, from: previous, to: next)
                }
                if !updates.isEmpty { try Self.checkImportSpace(sql) }
                if count < 128 { break }
            }
            try sql.execute("PRAGMA user_version=2")
        }
    }

    private static func moveFavorite(_ db: SQL, from old: String, to key: String) throws {
        guard old != key else { return }
        try db.run("UPDATE OR IGNORE favorites SET key=? WHERE key=?", [.text(key), .text(old)])
        try db.run("DELETE FROM favorites WHERE key=?", [.text(old)])
    }

    func sameStore(as other: HistoryDatabase) -> Bool {
        identifier == other.identifier && fileNumber == other.fileNumber
    }

    func verifyFile() throws {
        guard StorageMaintenance.directory(Space.root),
              let stamp = Stamp(HistoryItem.path), stamp.bytes >= 512,
              stamp.fileNumber == fileNumber,
              StorageMaintenance.read(Self.marker, limit: 64) == Data(identifier.utf8)
        else { throw Failure.invalid }
    }

    /// Parse one top-level object at a time so migration never builds both
    /// a decoded copy of the entire old library and a second encoded index.
    /// JSONDecoder validates every object, the delimiters are strict here.
    static func legacyRows(_ stamp: Stamp, _ accept: (HistoryItem, Data) throws -> Void) throws {
        try Task.checkCancellation()
        let path = HistoryItem.legacyPath
        guard stamp.bytes >= 2 else { throw Failure.invalid }
        let data = try Data(contentsOf: path, options: .mappedIfSafe)
        guard data.count == stamp.bytes, Stamp(path) == stamp else { throw Failure.invalid }
        let decoder = JSONDecoder()
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var p = 0
            // A single field or run of legal whitespace can span many MiB.
            // Bound cancellation latency even before we reach a row boundary.
            func skipSpaces() throws {
                while p < bytes.count {
                    let end = min(bytes.count, p + 65536)
                    while p < end {
                        switch bytes[p] {
                        case 32, 9, 10, 13: p += 1
                        default: return
                        }
                    }
                    try Task.checkCancellation()
                }
            }
            if bytes.count >= 3 && bytes[0] == 239 && bytes[1] == 187 && bytes[2] == 191 { p = 3 }
            try skipSpaces()
            guard p < bytes.count, bytes[p] == 91 else { throw Failure.invalid }
            p += 1
            try skipSpaces()
            if p < bytes.count && bytes[p] != 93 {
                while true {
                    try Task.checkCancellation()
                    guard p < bytes.count, bytes[p] == 123 else { throw Failure.invalid }
                    let start = p
                    var depth = 0, quoted = false, escaped = false
                    repeat {
                        let byte = bytes[p]
                        p += 1
                        if p & 0xffff == 0 { try Task.checkCancellation() }
                        if escaped { escaped = false }
                        else if quoted && byte == 92 { escaped = true }
                        else if byte == 34 { quoted.toggle() }
                        else if !quoted {
                            if byte == 123 { depth += 1 }
                            else if byte == 125 { depth -= 1 }
                        }
                    } while p < bytes.count && depth > 0
                    guard depth == 0 && !quoted else { throw Failure.invalid }
                    if p - start >= 65536 { try Task.checkCancellation() }
                    let blob = data.subdata(in: start..<p)
                    try accept(decoder.decode(HistoryItem.self, from: blob), blob)
                    try skipSpaces()
                    if p == bytes.count || bytes[p] != 44 { break }
                    p += 1
                    try skipSpaces()
                }
            }
            guard p < bytes.count, bytes[p] == 93 else { throw Failure.invalid }
            p += 1
            try skipSpaces()
            guard p == bytes.count else { throw Failure.invalid }
        }
        guard Stamp(path) == stamp else { throw Failure.invalid }
    }

    // Small legacy rows can cost many times their JSON size after indexing.
    // Count actual dirty pages while importing. Both WAL and main file can
    // exist at their full size until the first successful checkpoint.
    private static func checkImportSpace(_ db: SQL, indexing rows: Int64 = 0) throws {
        let pages = try db.int("PRAGMA page_count")
        let size = try db.int("PRAGMA page_size")
        guard pages >= 0, (512...65536).contains(size),
              pages <= DownloadBudget.maximumTransferBytes / (size * 3) else { throw Failure.space }
        let remainingMain = max(0, pages * size - (Stamp(HistoryItem.path)?.bytes ?? 0))
        let remainingLog = max(0, pages * (size + 24) + 32 - (Stamp(journal)?.bytes ?? 0))
        // One index at a time. Reserve the index in both files, external
        // sort runs and at most one dirty page cache for the statement.
        guard rows >= 0, rows <= DownloadBudget.maximumTransferBytes / 384 else { throw Failure.space }
        let scratch = rows == 0 ? 0 : rows * 384 + min(pages * size, 6 * mib)
        guard DownloadBudget.permitsWrite(remainingMain + remainingLog + scratch + 256 * 1024, at: Space.root)
        else { throw Failure.space }
    }

    private static func raiseImportCache(_ db: SQL, bytes: Int64) throws -> Int64? {
        #if MAIN_APP && os(iOS) && canImport(os.proc)
        if bytes >= 8 * mib, os_proc_available_memory() >= 64 * 1024 * 1024 {
            let current = try db.int("PRAGMA cache_size")
            if current == -2048 {
                try db.execute("PRAGMA cache_size=-6144")
                return current
            }
        }
        #endif
        return nil
    }

    private static func install(_ db: SQL) throws {
        try Task.checkCancellation()
        let old = try checkedFile(HistoryItem.legacyPath)
        let cost = old?.bytes ?? 0
        // Account for the B-tree, lookup indexes and WAL together. The old
        // file stays untouched while a transaction is prepared and verified.
        guard cost <= DownloadBudget.maximumTransferBytes / 4,
              DownloadBudget.permitsWrite(256 * 1024 + cost * 3, at: Space.root)
        else { throw Failure.space }
        try db.execute(schema)
        // Fall back to incremental updates on memory-only SQLite builds.
        let bulk = old != nil && (try? db.int("SELECT sqlite_compileoption_used('TEMP_STORE=3')")) == 0
        if !bulk {
            for index in digestIndexes { try db.execute(index) }
        }
        let oldNumber = old?.fileNumber.map { String($0) }
        try db.run("INSERT INTO meta VALUES(?,?,?,?,?)",
                   [.text(UUID().uuidString), .real(Date().timeIntervalSinceReferenceDate),
                    old.map { .number($0.bytes) } ?? .null,
                    old.map { .real($0.modified.timeIntervalSinceReferenceDate) } ?? .null,
                    .optional(oldNumber)])
        let add = try db.prepare("INSERT INTO favorites VALUES(?)")
        let favorites = HistoryFavorites.legacy()
        for key in favorites {
            try Task.checkCancellation()
            try add.run([.text(key)])
        }
        try Task.checkCancellation()
        guard let old else { return }
        var savedCache = try raiseImportCache(db, bytes: cost)
        defer {
            if let savedCache { try? db.execute("PRAGMA cache_size=\(savedCache)") }
        }
        let insert = try db.prepare("INSERT OR IGNORE INTO works " + columns)
        let extra = try db.prepare("INSERT OR IGNORE INTO extra_files VALUES(?,?)")
        var count: Int64 = 0, scanned: Int64 = 0
        try legacyRows(old) { item, blob in
            try Task.checkCancellation()
            scanned += 1
            if blob.count > 512 * 1024 {
                guard DownloadBudget.permitsWrite(Int64(blob.count) * 3, at: Space.root) else { throw Failure.space }
            }
            if !favorites.isEmpty, item.site == .web, HistoryFavorites.routed(item.url) {
                let previous = HistoryFavorites.derivedKey(item, includingRoute: false)
                if favorites.contains(previous) {
                    try moveFavorite(db, from: previous, to: HistoryFavorites.key(item))
                }
            }
            let values = try bindings(for: item, payload: blob, snapshot: item.hashKey, version: "")
            try insert.run(values)
            if try db.int("SELECT changes()") == 1 { count += 1 }
            else { try extra.run([values[0], .text(item.hashKey)]) }
            if scanned % 128 == 0 { try checkImportSpace(db) }
        }
        if let current = savedCache {
            try db.execute("PRAGMA cache_size=\(current)")
            savedCache = nil
        }
        if bulk {
            for index in digestIndexes {
                try Task.checkCancellation()
                try checkImportSpace(db, indexing: count)
                try db.execute(index)
            }
        }
        try Task.checkCancellation()
        try checkImportSpace(db)
        guard try db.int("SELECT count(*) FROM works") == count,
              try db.first("PRAGMA quick_check(1)") == "ok",
              Stamp(HistoryItem.legacyPath) == old else { throw Failure.invalid }
        try Task.checkCancellation()
    }

    private static let columns = """
        (key,updated,title,site,source,alias,identity,snapshot,version,payload)
        VALUES(?,?,?,?,?,?,?,?,?,?)
        """
    private static func bindings(for item: HistoryItem, payload: Data, snapshot: String, version: String) throws -> [Value] {
        guard StorageMaintenance.digest(snapshot) else { throw Failure.invalid }
        return [.text(HistoryFavorites.key(item)), .real(item.date.timeIntervalSinceReferenceDate),
                .text(item.title), .text(item.site.rawValue), .text(HistoryItem.digest(item.url)),
                .optional(item.inputDigest), .text(item.hashKey), .text(snapshot), .text(version), .bytes(payload)]
    }

    /// A large old index does not block new records. Bound the work a single
    /// incoming post can cause, and leave room for both new and checkpointed
    /// pages. Explicit removals can still be attempted below the reserve.
    func ensureSpace(_ cost: Int64 = 0) throws {
        guard cost >= 0, cost <= DownloadBudget.maximumTransferBytes / 2,
              DownloadBudget.permitsWrite(128 * 1024 + cost * 2, at: Space.root)
        else { throw Failure.space }
    }

    func write<T>(removing: Bool = false, retryWriter: Bool = false, _ body: () throws -> T) throws -> T {
        try verifyFile()
        // A stalled reader can prevent automatic checkpoints indefinitely.
        // Do not keep appending a full journal while waiting for that reader.
        if (Stamp(Self.journal)?.bytes ?? 0) > 16 * Self.mib {
            try sql.checkpoint()
            if (Stamp(Self.journal)?.bytes ?? 0) > 16 * Self.mib { throw Failure.full }
        }
        if !removing { try ensureSpace() }
        return try sql.transaction(retryWriter: retryWriter) {
            let result = try body()
            if !removing { try ensureSpace() }
            return result
        }
    }

    func upsert(_ item: HistoryItem, version: UUID, budget: inout Int64) throws {
        let payload = try JSONEncoder().encode(item)
        guard payload.count <= DownloadBudget.maximumRecordBytes else { throw Failure.full }
        budget += Int64(payload.count + item.title.utf8.count) + 8192
        guard budget <= 32 * Self.mib else { throw Failure.full }
        try ensureSpace(budget)
        let values = try Self.bindings(for: item, payload: payload, snapshot: item.snapshotName,
                                       version: version.uuidString)
        try sql.run("INSERT INTO works " + Self.columns + """
             ON CONFLICT(key) DO UPDATE SET updated=excluded.updated, title=excluded.title,
             site=excluded.site, source=excluded.source, alias=excluded.alias, identity=excluded.identity,
             snapshot=excluded.snapshot, version=excluded.version, payload=excluded.payload
            """, values)
        try sql.run("DELETE FROM hidden WHERE key=?", [values[0]])
    }

    func isCurrent(_ key: String, version: UUID) throws -> Bool {
        try sql.first("SELECT version FROM works WHERE key=?", [.text(key)]) == version.uuidString
    }

    private static let select = "SELECT key,snapshot,payload FROM works"
    private static func decode(_ row: SQL.Statement) throws -> HistoryItem {
        let key = try row.text(0), name = try row.text(1)
        var item = try JSONDecoder().decode(HistoryItem.self, from: row.data(2))
        guard StorageMaintenance.digest(name), key == HistoryFavorites.key(item) else { throw Failure.invalid }
        item.workKey = key
        item.savedSnapshot = name
        return item
    }

    func item(_ key: String) throws -> HistoryItem? {
        var result: HistoryItem?
        try sql.rows(Self.select + " WHERE key=?", [.text(key)]) { row in
            result = try Self.decode(row)
            return false
        }
        return result
    }

    // Only a malformed row may be skipped by a listing. Opening the store,
    // stepping a statement, cancellation, writes and maintenance stay strict.
    private static func damagedRow(_ error: Error) -> Bool {
        if case Failure.invalid = error { return true }
        return error is DecodingError
    }

    private static func listing(_ row: SQL.Statement) throws -> HistoryItem {
        var item = try decode(row)
        // Seek with exactly the timestamp used by the SQLite sort. A stale
        // payload timestamp must not skip other rows or repeat the same page.
        item.date = Date(timeIntervalSinceReferenceDate: try row.real(3))
        return item
    }

    /// Seek by date and stable key. Localized Unicode matching is performed
    /// only on title and platform; unmatched rows never decode payloads.
    func page(before: HistoryItem?, limit: Int, favoritesOnly: Bool,
              search: String, excluding: Set<String>, strict: Bool = false) throws -> [HistoryItem] {
        guard limit > 0 else { return [] }
        let matchingSites = search.isEmpty ? Set<String>() :
            Set(Site.allCases.filter { $0.label.localizedCaseInsensitiveContains(search) }.map(\.rawValue))
        var values: [Value] = [], filters = [String]()
        if let before {
            filters.append("(updated,key) < (?,?)")
            values = [.real(before.date.timeIntervalSinceReferenceDate), .text(HistoryFavorites.key(before))]
        }
        if favoritesOnly { filters.append("key IN (SELECT key FROM favorites)") }
        let searchColumns = search.isEmpty ? "" : ",title,site"
        let clause = filters.isEmpty ? "" : " WHERE " + filters.joined(separator: " AND ")
        let query = "SELECT key,snapshot,payload,updated" + searchColumns + " FROM works" + clause +
            " ORDER BY updated DESC,key DESC"
        var result = [HistoryItem]()
        var skipped = false
        try sql.rows(query, values) { row in
            try Task.checkCancellation()
            do {
                if !excluding.isEmpty, excluding.contains(try row.text(0)) { return true }
                if !search.isEmpty {
                    let site = try row.text(5)
                    if !matchingSites.contains(site), !(try row.text(4)).localizedCaseInsensitiveContains(search) {
                        return true
                    }
                }
                result.append(try Self.listing(row))
            } catch where !strict && Self.damagedRow(error) {
                skipped = true
            }
            return result.count < limit
        }
        if skipped { HistoryNotice.partialRead.report() }
        return result
    }

    private func keyed(_ keys: Set<String>, query: String, visit: (SQL.Statement) throws -> Void) throws {
        guard !keys.isEmpty else { return }
        let items = Array(keys)
        try sql.transaction(write: false) {
            for start in stride(from: 0, to: items.count, by: 400) {
                try Task.checkCancellation()
                let values = items[start..<min(items.count, start + 400)].map(Value.text)
                let params = Array(repeating: "?", count: values.count).joined(separator: ",")
                try sql.rows(query + " WHERE key IN (" + params + ")", values) { row in
                    try Task.checkCancellation()
                    try visit(row)
                    return true
                }
            }
        }
    }

    func records(_ keys: Set<String>) throws -> [HistoryItem] {
        var items = [HistoryItem]()
        var skipped = false
        try keyed(keys, query: "SELECT key,snapshot,payload,updated FROM works") { row in
            do { items.append(try Self.listing(row)) }
            catch where Self.damagedRow(error) { skipped = true }
        }
        if skipped { HistoryNotice.partialRead.report() }
        return items
    }

    func hiddenDates(_ keys: Set<String>) throws -> [String: Date] {
        var items = [String: Date]()
        try keyed(keys, query: "SELECT key,until FROM hidden") { row in
            items[try row.text(0)] = Date(timeIntervalSinceReferenceDate: try row.real(1))
        }
        return items
    }

    func lookup(input: URL, site: Site, id: String) throws -> HistoryItem? {
        let digest = HistoryItem.digest(input)
        let condition = site == .web ? "" : " OR (identity=? AND site=?)"
        var values: [Value] = [.text(digest), .text(digest)]
        if site != .web { values += [.text(HistoryItem.hexDigest(id)), .text(site.rawValue)] }
        var result: HistoryItem?
        try sql.rows(Self.select + " WHERE alias=? OR source=?" + condition +
                     " ORDER BY updated DESC,key DESC LIMIT 1", values) { row in
            result = try Self.decode(row)
            return false
        }
        return result
    }

    func favorites() throws -> Set<String> {
        var result = Set<String>()
        try sql.rows("SELECT key FROM favorites") { row in
            result.insert(try row.text(0))
            return true
        }
        return result
    }

    func favorite(_ key: String, enabled: Bool) throws {
        try sql.run(enabled ? "INSERT OR IGNORE INTO favorites VALUES(?)" : "DELETE FROM favorites WHERE key=?",
                    [.text(key)])
        if enabled { try sql.run("DELETE FROM hidden WHERE key=?", [.text(key)]) }
    }

    func remove(_ key: String) throws {
        try favorite(key, enabled: false)
        try sql.run("DELETE FROM works WHERE key=?", [.text(key)])
        try sql.run("INSERT OR REPLACE INTO hidden VALUES(?,?)",
                    [.text(key), .real(Date().timeIntervalSinceReferenceDate)])
    }

    func referenced(_ name: String) throws -> Bool {
        try sql.int("""
            SELECT EXISTS(SELECT 1 FROM works WHERE snapshot=?)
                OR EXISTS(SELECT 1 FROM extra_files WHERE name=?)
            """, [.text(name), .text(name)]) != 0
    }

    func references(_ names: [String]) throws -> Set<String> {
        guard !names.isEmpty else { return [] }
        let slots = Array(repeating: "?", count: names.count).joined(separator: ",")
        let keys = names.map(Value.text)
        let query = "SELECT snapshot FROM works WHERE snapshot IN (" + slots + ")" +
                    " UNION ALL SELECT name FROM extra_files WHERE name IN (" + slots + ")"
        var used = Set<String>()
        try sql.rows(query, keys + keys) { row in
            try Task.checkCancellation()
            used.insert(try row.text(0))
            return true
        }
        return used
    }

    /// Drop free pages in bounded increments, never rewrite the live database.
    /// One verified legacy copy is kept for a grace period. If it changes
    /// externally, it no longer belongs to this migration and is left alone.
    func maintain() throws {
        try verifyFile()
        let free = try sql.int("PRAGMA freelist_count")
        let low = !DownloadBudget.permitsWrite(512 * Self.mib, at: Space.root)
        if free >= (low ? 1 : 128) {
            try sql.execute(low ? "PRAGMA incremental_vacuum(512)" : "PRAGMA incremental_vacuum(128)")
        }
        if (Stamp(Self.journal)?.bytes ?? 0) > 2 * Self.mib {
            try sql.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        let file = HistoryItem.legacyPath
        guard let stamp = Stamp(file), let number = stamp.fileNumber else { return }
        let matches = try sql.int("""
            SELECT count(*) FROM meta WHERE oldSize=? AND oldDate=? AND oldNumber=? AND firstOpen<?
            """, [.number(stamp.bytes), .real(stamp.modified.timeIntervalSinceReferenceDate),
                  .text(String(number)), .real(Date().timeIntervalSinceReferenceDate - 7 * 86400)])
        guard matches == 1 else { return }
        // SQLite can verify a structurally sound B-tree without recognizing
        // a damaged Codable payload. Before retiring the only legacy copy,
        // check both layers and reject a concurrent cross-process change.
        try Task.checkCancellation()
        let revision = try sql.int("PRAGMA data_version")
        guard try sql.first("PRAGMA quick_check(1)") == "ok" else { return }
        try Task.checkCancellation()
        guard try sql.first("PRAGMA foreign_key_check") == nil else { return }
        // Release the WAL read snapshot between batches. A peer write
        // invalidates the entire proof, including the preceding integrity
        // checks. Retry on a later pass instead of pinning more WAL frames.
        let batch = try sql.prepare("""
            SELECT key,snapshot,payload,rowid FROM works
            WHERE rowid>=? ORDER BY rowid LIMIT 128
            """)
        var cursor = Int64.min
        while true {
            try Task.checkCancellation()
            guard try sql.int("PRAGMA data_version") == revision else { return }
            var last: Int64?
            try batch.rows([.number(cursor)]) { row in
                try Task.checkCancellation()
                _ = try Self.decode(row)
                last = try row.int(3)
                return true
            }
            guard let last, last < Int64.max else { break }
            cursor = last + 1
        }
        try sql.transaction {
            try Task.checkCancellation()
            try verifyFile()
            guard try sql.int("PRAGMA data_version") == revision else { return }
            StorageMaintenance.remove(file, ifUnchanged: stamp)
        }
    }
}

extension HistoryDatabase {
    // Track only files published by this version. The writer transaction
    // serializes the app and share extension. Old files have no ledger entry.
    func publishDetail(_ file: URL, key: String, bytes: Int, hasCaption: Bool,
                       limit: Int64, publish: () throws -> Void) throws -> Bool {
        let name = file.deletingPathExtension().lastPathComponent
        let folder = file.deletingLastPathComponent()
        guard StorageMaintenance.digest(name), file.pathExtension == "json",
              folder.lastPathComponent == "Details", StorageMaintenance.directory(folder),
              bytes > 0, bytes <= StorageMaintenance.snapshotLimit else { throw Failure.invalid }
        // Charging at least 32 KiB also caps the number of directory entries.
        let cost = Int64(max(32768, (bytes + 16383) / 16384 * 16384))
        guard cost <= limit else { return false }
        try sql.execute("""
            CREATE TABLE IF NOT EXISTS detail_cache(
                name TEXT PRIMARY KEY NOT NULL, owner TEXT NOT NULL, cost INTEGER NOT NULL,
                stamp TEXT NOT NULL, disposable INTEGER NOT NULL, touched REAL NOT NULL
            ) WITHOUT ROWID;
            """)
        var used = try sql.int("SELECT COALESCE(sum(cost),0) FROM detail_cache WHERE name<>?", [.text(name)])
        if used > limit - cost {
            // Never evict captions, favorites, or a replacement that another
            // version has written since this entry was recorded.
            var candidates = [(String, String, Int64)]()
            try sql.rows("""
                SELECT name,stamp,cost FROM detail_cache WHERE name<>? AND disposable=1
                AND NOT EXISTS(SELECT 1 FROM favorites WHERE key=detail_cache.owner)
                ORDER BY touched ASC LIMIT 32
                """, [.text(name)]) { row in
                candidates.append((try row.text(0), try row.text(1), try row.int(2)))
                return true
            }
            for (old, fingerprint, oldCost) in candidates where used > limit - cost {
                try Task.checkCancellation()
                guard StorageMaintenance.digest(old), oldCost > 0, oldCost <= used else { continue }
                let path = folder.appendingPathComponent(old + ".json")
                if let stamp = Stamp(path) {
                    guard fingerprint == stamp.thumbnailKey,
                          StorageMaintenance.remove(path, ifUnchanged: stamp) else { continue }
                } else if FileManager.default.fileExists(atPath: path.path) { continue }
                try sql.run("DELETE FROM detail_cache WHERE name=?", [.text(old)])
                used -= oldCost
            }
        }
        guard used <= limit - cost else { return false }
        try publish()
        guard let stamp = Stamp(file), stamp.bytes == bytes else { throw Failure.invalid }
        try sql.run("INSERT OR REPLACE INTO detail_cache(name,owner,cost,stamp,disposable,touched) VALUES(?,?,?,?,?,?)",
                    [.text(name), .text(key), .number(cost), .text(stamp.thumbnailKey),
                     .number(hasCaption ? 0 : 1), .real(Date().timeIntervalSinceReferenceDate)])
        return true
    }

    func forgetDetail(_ name: String) throws {
        if try sql.int("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='detail_cache')") != 0 {
            try sql.run("DELETE FROM detail_cache WHERE name=?", [.text(name)])
        }
    }
}
