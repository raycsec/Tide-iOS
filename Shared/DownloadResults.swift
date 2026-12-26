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

        static func batchID(for identifier: String) -> UUID? {
            guard identifier.hasPrefix(prefix) else { return nil }
            let suffix = identifier.dropFirst(prefix.count)
            guard suffix.utf8.count == 36 else { return nil }
            return UUID(uuidString: String(suffix))
        }
    }

    private struct Batch {
        var activity: UUID?
        var pending = Set<UUID>()
        var results = [UUID: Outcome]()
    }

    private var batches = [UUID: Batch]()
    private var openByActivity = [UUID: UUID]()
    var isEmpty: Bool { batches.isEmpty && openByActivity.isEmpty }

    /// Only the still-open result is shared. A second session can keep the
    /// same Live Activity visible after this session has already finished.
    mutating func prepare(_ id: UUID, activity: UUID, replacing previous: UUID? = nil) -> UUID {
        let batch = openByActivity[activity] ?? UUID()
        begin(id, in: batch, replacing: previous, activity: activity)
        return batch
    }

    mutating func begin(_ id: UUID, in batch: UUID, replacing previous: UUID? = nil, activity: UUID? = nil) {
        // A failed/paused share task may rejoin the main app's active batch.
        // Its earlier result no longer belongs to the still-running siblings.
        if let previous, previous != batch { batches[previous]?.results[id] = nil }
        batches[batch, default: Batch()].pending.insert(id)
        if let activity {
            batches[batch]?.activity = activity
            openByActivity[activity] = batch
        }
        // A manual retry can rejoin a batch that still has active siblings.
        batches[batch]?.results[id] = nil
    }

    /// Call after registering active rows. Old, fully settled history is inert.
    mutating func restore(_ id: UUID, in batch: UUID, as outcome: Outcome) {
        batches[batch]?.results[id] = outcome
    }

    /// Deleting a completed file must not decrement a still-active batch.
    /// Rows still on disk take precedence, including migrations and retries.
    mutating func retainRemoved(from previous: Self, exists: (UUID) -> Bool) {
        for (batch, old) in previous.batches where batches[batch] != nil {
            for (id, outcome) in old.results where !exists(id) {
                batches[batch]?.results[id] = outcome
            }
        }
    }

    mutating func finish(_ id: UUID, in batch: UUID, as outcome: Outcome) -> Notice? {
        guard batches[batch]?.pending.remove(id) != nil else {
            // An explicit Photos retry can change a completed sibling's status.
            if batches[batch]?.results[id] != nil { batches[batch]?.results[id] = outcome }
            return nil
        }
        batches[batch]?.results[id] = outcome
        guard batches[batch]?.pending.isEmpty == true,
              let closed = batches.removeValue(forKey: batch) else { return nil }
        if let activity = closed.activity, openByActivity[activity] == batch {
            openByActivity[activity] = nil
        }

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
        // A user's stop is silent, but it must not hide an earlier download
        // or Photos error that was waiting for the rest of this batch.
        if outcome == .paused || outcome == .cancelled {
            guard totals.failed > 0 || totals.missing > 0 else { return nil }
        }
        let state = totals.snapshot(at: Date(), minutes: 0)
        var body = state.detail
        if state.phase == .partial, let misses = state.albumMisses, misses > 0 {
            body += " · " + fmt("%ld 项未存入相册", misses)
        }
        return Notice(batch: batch, title: state.phase.label, body: body)
    }
}
