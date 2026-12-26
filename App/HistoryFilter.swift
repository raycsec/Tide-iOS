import Foundation

struct HistoryFilter: Equatable, Sendable {
    enum Status: String, CaseIterable, Sendable {
        case all = "全部状态"
        case downloaded = "已下载"
        case partial = "已部分下载"
        case undownloaded = "未下载"
    }
    var favoritesOnly = false
    var status: Status = .all
    var active: Bool { favoritesOnly || status != .all }

    func matches(_ coverage: DownloadCoverage, favorite: Bool) -> Bool {
        guard !favoritesOnly || favorite else { return false }
        switch status {
        case .all: return true
        case .downloaded: return coverage.completed > 0 && !coverage.partial
        case .partial: return coverage.partial
        case .undownloaded: return coverage.completed == 0
        }
    }
}

/// Build once on a background task. Searches, filters and redraws never stat files.
struct HistoryListing: Identifiable, Sendable {
    let id: String
    let entry: HistoryEntry
    var favoriteKey: String { id }
    let coverage: DownloadCoverage
    let sortDate: Date

    init(record: HistoryItem) {
        let entry = HistoryEntry(record: record, files: [])
        self.init(entry: entry, coverage: entry.coverage(), sortDate: record.date)
    }

    private init(entry: HistoryEntry, coverage: DownloadCoverage, sortDate: Date) {
        id = entry.id
        self.entry = entry
        self.coverage = coverage
        self.sortDate = sortDate
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.sortDate == rhs.sortDate ? lhs.id > rhs.id : lhs.sortDate > rhs.sortDate
    }

    static func readable(_ file: Transfer) -> Bool {
        guard file.phase == .finished,
              FileManager.default.isReadableFile(atPath: file.resultURL.path) else { return false }
        return file.asset.kind != .live || FileManager.default.isReadableFile(atPath: file.file("paired.mov").path)
    }

    static func build(records: [HistoryItem], transfers: [Transfer],
                      hiddenDates: [String: Date]? = nil) -> [HistoryListing] {
        var local = [Transfer](), missing = [Transfer]()
        for file in transfers where file.phase == .finished {
            if Task.isCancelled { return [] }
            if readable(file) { local.append(file) } else { missing.append(file) }
        }
        // Prefer a readable duplicate, but keep a history card when its last
        // local file disappeared. Such a card must not claim offline playback.
        let absent = Set(missing.map(\.id))
        let joined = HistoryEntry.joined(records: records, transfers: local + missing, hiddenDates: hiddenDates)
        var result = [HistoryListing]()
        for var entry in joined {
            if Task.isCancelled { return [] }
            let sortDate = entry.date
            entry.files.removeAll { absent.contains($0.id) }
            var keys = entry.record.mediaKeys
            if keys == nil, !entry.files.isEmpty, let post = entry.record.readSnapshot() {
                keys = post.historyKeys
            }
            result.append(HistoryListing(entry: entry, coverage: entry.coverage(keys: keys), sortDate: sortDate))
        }
        return result
    }
}
