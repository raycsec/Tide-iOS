import Foundation

/// A batch produces at most one result, even if the transport switches tracks
/// or repeats a delegate callback. No media URLs or titles enter this ledger.
struct DownloadResults {
    enum Outcome {
        case saved, local, albumFailed, failed, paused, cancelled
    }

    struct Notice {
        private static let prefix = "app.raysec.tide.result."
        let batch: UUID
        let title: String
        let body: String
        var identifier: String { Self.prefix + batch.uuidString }

        static func recognizes(_ identifier: String) -> Bool {
            guard identifier.hasPrefix(prefix) else { return false }
            return UUID(uuidString: String(identifier.dropFirst(prefix.count))) != nil
        }
    }

    private struct Batch {
        var pending = Set<UUID>()
        var results = [UUID: Outcome]()
    }

    private var batches = [UUID: Batch]()
    var isEmpty: Bool { batches.isEmpty }

    mutating func begin(_ id: UUID, in batch: UUID) {
        batches[batch, default: Batch()].pending.insert(id)
        // A manual retry can rejoin a batch that still has active siblings.
        batches[batch]?.results[id] = nil
    }

    /// Call after registering active rows. Old, fully settled history is inert.
    mutating func restore(_ id: UUID, in batch: UUID, as outcome: Outcome) {
        batches[batch]?.results[id] = outcome
    }

    mutating func finish(_ id: UUID, in batch: UUID, as outcome: Outcome) -> Notice? {
        guard batches[batch]?.pending.remove(id) != nil else {
            // An explicit Photos retry can change a completed sibling's status.
            if batches[batch]?.results[id] != nil { batches[batch]?.results[id] = outcome }
            return nil
        }
        batches[batch]?.results[id] = outcome
        guard batches[batch]?.pending.isEmpty == true,
              let closed = batches.removeValue(forKey: batch),
              outcome != .paused, outcome != .cancelled else { return nil }

        var totals = ActivityTotals()
        for result in closed.results.values {
            switch result {
            case .saved:       totals.include(.complete, album: true, savedToPhotos: true)
            case .local:       totals.include(.complete)
            case .albumFailed: totals.include(.complete, album: true)
            case .failed:      totals.include(.failed)
            case .paused:      totals.include(.paused)
            case .cancelled:   totals.include(.cancelled)
            }
        }
        let state = totals.snapshot(at: Date(), minutes: 0)
        var body = state.detail
        if state.phase == .partial, let misses = state.albumMisses, misses > 0 {
            body += " · " + fmt("%ld 项未存入相册", misses)
        }
        return Notice(batch: batch, title: state.phase.label, body: body)
    }
}
