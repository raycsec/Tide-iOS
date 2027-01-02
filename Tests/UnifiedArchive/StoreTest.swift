import Foundation
@main enum StoreTest {
    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", n))! }
    static func archive(_ number: Int, title: String, downloads: [Int]) throws -> RecordArchive.Verified {
        var writer = RecordArchive.Writer()
        let h = HistoryItem(Post(source: URL(string: "https://example.org/\(number)")!, site: .web, title: title))
        try writer.append(.history(.init(h, favorite: true)))
        for i in downloads { try writer.append(.download(.init(Transfer(id: id(i))))) }
        return try RecordArchive.Verified(writer.finish())
    }
    static func main() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: HistoryDatabase.root) }
        let a = try archive(1, title: "initial", downloads: [1,2,3])
        let added = try RecordStore.merge(a, localIDs: [id(1)])
        precondition(added == .init(history: 1, favorites: 1, downloads: 2))
        let again = try RecordStore.merge(a, localIDs: [id(1)])
        precondition(again == .init())
        let same = try archive(1, title: "old title from backup", downloads: [2,3])
        let preserved = try RecordStore.merge(same, localIDs: [])
        precondition(preserved == .init())
        let db = try HistoryDatabase(maintenanceOnly: true)
        let title = try db.item("https://example.org/1")?.title
        precondition(title == "initial")
        let head = try RecordStore.page(before: nil, search: "", limit: 1)
        let rest = try RecordStore.page(before: head.last, search: "", limit: 4)
        precondition(head.map(\.id) == [id(3)] && rest.map(\.id) == [id(2)])
        let filtered = try RecordStore.page(before: nil, search: "synthetic", limit: 1, matching: { $0.id == id(2) })
        let empty = try RecordStore.page(before: nil, search: "no-match")
        precondition(filtered.map(\.id) == [id(2)] && empty.isEmpty)
        let (bytes, totals) = try RecordStore.export([])
        let reimport = try RecordArchive.Verified(bytes)
        precondition(totals == added && reimport.totals == added)
        // An actual failing SQLite statement after history/favorite and one
        // download insertion rolls back the whole records transaction.
        try db.sql.execute("CREATE TRIGGER fail_selected BEFORE INSERT ON imported_downloads WHEN NEW.id = '\(id(5).uuidString)' BEGIN SELECT RAISE(ABORT, 'fixture-write-failed'); END")
        let second = try archive(2, title: "this transaction must roll back", downloads: [4,5])
        do { _ = try RecordStore.merge(second, localIDs: []); fatalError("expected write failure") } catch {}
        let rows = try RecordStore.count(), h = try db.item("https://example.org/2"), fav = try db.favorites()
        precondition(rows == 2 && h == nil && fav == ["https://example.org/1"])
        try db.sql.execute("DROP TRIGGER fail_selected")
        let retry = try RecordStore.merge(second, localIDs: [])
        precondition(retry == .init(history: 1, favorites: 1, downloads: 2))
        try RecordStore.delete(id(5))
        let remaining = try RecordStore.count()
        precondition(remaining == 3)
        print("PASS real SQLite RecordStore: unified import, local UUID precedence, preserved titles, favorites, repeat, keyset, filter, re-export, injected mid-transaction rollback, successful retry and metadata-only deletion")
    }
}
