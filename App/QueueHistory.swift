import Foundation

enum QueueFilter:String,CaseIterable,Identifiable {
    case all="全部状态",running="进行中",paused="已暂停",failed="失败",finished="已完成",album="存入相册失败",cancelled="已取消"
    var id:String {rawValue}
    var icon:String {
        switch self {
        case .all:return "tray.full"
        case .running:return "arrow.down.circle"
        case .paused:return "pause.circle"
        case .failed:return "exclamationmark.circle"
        case .finished:return "checkmark.circle"
        case .album:return "exclamationmark.triangle"
        case .cancelled:return "xmark.circle"
        }
    }
    func matches(_ item:Transfer)->Bool {
        switch self {
        case .all:return true
        case .running:return item.active
        case .paused:return item.canResume
        case .failed:return item.phase == .failed
        case .finished:return item.phase == .finished
        case .album:return item.phase == .finished && item.album && !item.saved
        case .cancelled:return item.phase == .cancelled
        }
    }

    /// Backup V1 records the historical phase, not whether an album write
    /// was requested. Never infer an album failure from saved == false.
    func matches(_ item: RecordArchive.Download) -> Bool {
        switch self {
        case .all: return true
        case .running: return [.waiting, .running, .processing].contains(item.status)
        case .paused: return item.status == .paused
        case .failed: return item.status == .failed
        case .finished: return item.status == .finished
        case .album: return false
        case .cancelled: return item.status == .cancelled
        }
    }
}

/// A restored snapshot has no task generation, local file or URLSession
/// identity. Callers must switch on its type before offering an action.
enum QueueHistoryRow: Identifiable {
    case local(Transfer)
    case snapshot(RecordArchive.Download)

    var id: UUID {
        switch self {
        case .local(let item): return item.id
        case .snapshot(let item): return item.id
        }
    }
}

enum QueueHistory {
    static let pageSize = 60
    struct Page {
        let rows: [QueueHistoryRow]
        let hasMore: Bool
        let needsArchive: Bool
    }

    /// Same order as SQLite's (created DESC, id DESC) keyset cursor.
    private static func newer(_ date: Date, _ id: UUID, than next: Date, _ other: UUID) -> Bool {
        date == next ? id.uuidString > other.uuidString : date > next
    }

    static func sortedLocal(_ items: [Transfer]) -> [Transfer] {
        items.sorted { newer($0.created, $0.id, than: $1.created, $1.id) }
    }

    /// Publish only a *known* prefix of the two ordered sources. Appending
    /// the next database page can extend this window, never insert rows
    /// ahead of already displayed older live records. Neither the input
    /// archive page nor a visible ID set can decide local ownership: a live
    /// copy may be paused, active, filtered or hidden by content dedup.
    static func window(local: [Transfer], archive: [RecordArchive.Download],
                       frontier: RecordArchive.Download?, archiveEnded: Bool, limit: Int,
                       localMatches: (Transfer) -> Bool,
                       owns: (UUID) -> Bool) -> Page {
        precondition(limit > 0)
        var i = 0, j = 0
        var result = [QueueHistoryRow]()
        while true {
            while i < local.count && !localMatches(local[i]) { i += 1 }
            while j < archive.count && owns(archive[j].id) { j += 1 }
            let next = j < archive.count ? archive[j] : nil
            // Even a suppressed UUID advances the raw database frontier.
            let boundary = next ?? (archiveEnded ? nil : frontier)
            let takeLocal = i < local.count && (boundary.map {
                newer(local[i].created, local[i].id, than: $0.date, $0.id)
                    || (local[i].id == $0.id && local[i].created == $0.date)
            } ?? archiveEnded)
            guard takeLocal || next != nil else { break }
            if result.count == limit { return Page(rows: result, hasMore: true, needsArchive: false) }
            if takeLocal {
                result.append(.local(local[i]))
                i += 1
            } else if let next {
                result.append(.snapshot(next))
                j += 1
            }
        }
        return Page(rows: result, hasMore: !archiveEnded,
                    needsArchive: !archiveEnded && result.count < limit)
    }
}
