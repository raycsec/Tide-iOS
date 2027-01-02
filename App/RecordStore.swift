import Foundation

/// The archive is always handled off the UI thread using a separate, short-
/// lived connection. A single writer transaction covers all three collections.
enum RecordStore {
    typealias Download = RecordArchive.Download
    typealias Totals = RecordArchive.Totals
    static let changed = Notification.Name("TideImportedDownloadsChanged")

    private static func hasDownloads(_ db: HistoryDatabase) throws -> Bool {
        try db.sql.int("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='imported_downloads')") != 0
    }

    static func export(_ rows: [Transfer], allowEmpty: Bool = false) throws -> (Data, Totals) {
        guard rows.count <= RecordArchive.maxRecords else { throw RecordArchive.Failure.tooLarge }
        var writer = RecordArchive.Writer()
        var workKeys = Set<String>(), portableKeys = Set<String>()
        var downloads = Set<UUID>()
        var extra = [String: HistoryItem]()
        for row in rows {
            guard downloads.insert(row.id).inserted else { continue }
            try writer.append(.download(Download(row)))
            if row.phase == .finished {
                let item = HistoryItem(row), key = HistoryFavorites.key(item)
                if extra[key].map({ $0.date < item.date }) ?? true { extra[key] = item }
            }
        }

        func append(_ item: HistoryItem, favorite: Bool) throws {
            let key = HistoryFavorites.key(item)
            guard workKeys.insert(key).inserted else { return }
            let row = RecordArchive.Work(item, favorite: favorite)
            // Don't produce a backup that silently merges two distinct works
            // after credentials and ephemeral URL parameters are stripped.
            guard portableKeys.insert(HistoryFavorites.key(row.record)).inserted else {
                throw RecordArchive.Failure.invalid
            }
            try writer.append(.history(row))
        }

        if try HistoryDatabase.hasInput() {
            let db = try HistoryDatabase()
            try db.sql.transaction(write: false) {
                guard try db.sql.int("SELECT count(*) FROM works") <= Int64(RecordArchive.maxRecords),
                      try db.sql.int("SELECT count(*) FROM favorites") <= Int64(RecordArchive.maxRecords)
                else { throw RecordArchive.Failure.tooLarge }
                let favorites = try db.favorites()
                var cursor: HistoryItem?
                while true {
                    let page = try db.page(before: cursor, limit: 128, favoritesOnly: false,
                                           search: "", excluding: [], strict: true)
                    for item in page { try append(item, favorite: favorites.contains(HistoryFavorites.key(item))) }
                    guard page.count == 128 else { break }
                    cursor = page.last
                }
                // The timeline also projects finished downloads for works
                // without an index row. Respect previous history deletions.
                for (key, item) in extra where !workKeys.contains(key) {
                    var hidden = item.legacyHidden
                    try db.sql.rows("SELECT until FROM hidden WHERE key=?", [.text(key)]) { row in
                        hidden = Date(timeIntervalSinceReferenceDate: try row.real(0))
                        return false
                    }
                    if let hidden, hidden >= item.date { continue }
                    try append(item, favorite: favorites.contains(key))
                }
                if try hasDownloads(db) {
                    try db.sql.rows("SELECT payload FROM imported_downloads ORDER BY created DESC,id DESC") { row in
                        let item = try JSONDecoder().decode(Download.self, from: row.data(0))
                        if downloads.insert(item.id).inserted { try writer.append(.download(item)) }
                        return true
                    }
                }
                try db.verifyFile()
            }
        } else {
            for item in extra.values {
                if let hidden = item.legacyHidden, hidden >= item.date { continue }
                try append(item, favorite: false)
            }
        }
        let data = try writer.finish(allowEmpty: allowEmpty)
        return (data, writer.totals)
    }

    static func merge(_ archive: RecordArchive.Verified, localIDs: Set<UUID>) throws -> Totals {
        // A cookie-only backup must not create a history database.
        guard archive.totals.count > 0 else { return Totals() }
        let db = try HistoryDatabase()
        return try db.write(retryWriter: true) {
            try db.ensureSpace(Int64(archive.size) * 2 + Int64(archive.totals.count) * 1024)
            var added = Totals()
            var hasTable = try hasDownloads(db)
            try archive.visit { entry in
                switch entry {
                case .history(let work):
                    let item = work.record
                    let key = HistoryFavorites.key(item)
                    if try db.item(key) == nil {
                        var budget: Int64 = 0
                        try db.upsert(item, version: UUID(), budget: &budget)
                        added.history += 1
                    }
                    if work.favorite, try db.sql.int("SELECT EXISTS(SELECT 1 FROM favorites WHERE key=?)", [.text(key)]) == 0 {
                        try db.favorite(key, enabled: true)
                        added.favorites += 1
                    }
                case .download(let item):
                    guard !localIDs.contains(item.id) else { return }
                    if !hasTable {
                        try db.sql.execute("""
                            CREATE TABLE imported_downloads(
                                id TEXT PRIMARY KEY NOT NULL, created REAL NOT NULL, payload BLOB NOT NULL
                            );
                            CREATE INDEX imported_recent ON imported_downloads(created DESC,id DESC);
                            """)
                        hasTable = true
                    }
                    let data = try JSONEncoder().encode(item)
                    try db.sql.run("INSERT OR IGNORE INTO imported_downloads(id,created,payload) VALUES(?,?,?)",
                                   [.text(item.id.uuidString), .real(item.date.timeIntervalSinceReferenceDate), .bytes(data)])
                    added.downloads += Int(try db.sql.int("SELECT changes()"))
                    if added.downloads.isMultiple(of: 128) { try db.ensureSpace() }
                }
            }
            try db.verifyFile()
            return added
        }
    }

    static func count() throws -> Int {
        guard try HistoryDatabase.hasInput() else { return 0 }
        let db = try HistoryDatabase(maintenanceOnly: true)
        guard try hasDownloads(db) else { return 0 }
        return Int(try db.sql.int("SELECT count(*) FROM imported_downloads"))
    }

    static func page(before cursor: Download?, search: String, limit: Int = 60,
                     matching include: (Download) -> Bool = { _ in true }) throws -> [Download] {
        guard limit > 0, try HistoryDatabase.hasInput() else { return [] }
        let db = try HistoryDatabase(maintenanceOnly: true)
        guard try hasDownloads(db) else { return [] }
        var args: [HistorySQLite.Value] = []
        var query = "SELECT payload FROM imported_downloads"
        if let cursor {
            query += " WHERE (created,id) < (?,?)"
            args = [.real(cursor.date.timeIntervalSinceReferenceDate), .text(cursor.id.uuidString)]
        }
        query += " ORDER BY created DESC,id DESC"
        let decoder = JSONDecoder()
        var result = [Download]()
        try db.sql.rows(query, args) { row in
            try Task.checkCancellation()
            let item = try decoder.decode(Download.self, from: row.data(0))
            try item.validate()
            if include(item) && (search.isEmpty || item.title.localizedCaseInsensitiveContains(search) ||
                item.site.label.localizedCaseInsensitiveContains(search)) { result.append(item) }
            return result.count < min(limit, 128)
        }
        return result
    }

    static func delete(_ id: UUID) throws {
        let db = try HistoryDatabase(maintenanceOnly: true)
        try db.write(removing: true, retryWriter: true) {
            if try hasDownloads(db) {
                try db.sql.run("DELETE FROM imported_downloads WHERE id=?", [.text(id.uuidString)])
            }
        }
    }
}
