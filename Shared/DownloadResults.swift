import Foundation

/// A batch produces at most one result, even if the transport switches tracks
/// or repeats a delegate callback. No media URLs or titles enter this ledger.
struct DownloadResults {
    enum Outcome {
        case saved, local, albumFailed, failed, paused, cancelled

        // The last callback may belong to an unrelated success or stop.
        // Describe an item that actually needs attention first.
        var priority: Int {
            switch self {
            case .failed: return 3
            case .albumFailed: return 2
            case .saved, .local: return 1
            case .paused, .cancelled: return 0
            }
        }
    }

    struct Notice {
        private static let prefix = "app.raysec.tide.result."
        let batch: UUID
        let focus: UUID
        let title: String
        let subtitle: String
        let body: String
        let isSuccess: Bool
        var identifier: String { Self.prefix + batch.uuidString }

        static func batchID(for identifier: String) -> UUID? {
            guard identifier.hasPrefix(prefix) else { return nil }
            let suffix = identifier.dropFirst(prefix.count)
            guard suffix.utf8.count == 36 else { return nil }
            return UUID(uuidString: String(suffix))
        }
    }

    // A restored Island can display an extension and main-app task together.
    // Their separate processes cannot close one another's result ledger.
    private struct Owner: Hashable {
        let activity: UUID
        let session: String
    }

    private struct Batch {
        var owner: Owner?
        var pending = Set<UUID>()
        var results = [UUID: Outcome]()
    }

    private var batches = [UUID: Batch]()
    private var openByActivity = [Owner: UUID]()
    var isEmpty: Bool { batches.isEmpty && openByActivity.isEmpty }

    /// Only the still-open result is shared. A second session can keep the
    /// same Live Activity visible after this session has already finished.
    mutating func prepare(_ id: UUID, activity: UUID, replacing previous: UUID? = nil, session: String = "") -> UUID {
        let batch = openByActivity[Owner(activity: activity, session: session)] ?? UUID()
        begin(id, in: batch, replacing: previous, activity: activity, session: session)
        return batch
    }

    mutating func begin(_ id: UUID, in batch: UUID, replacing previous: UUID? = nil,
                        activity: UUID? = nil, session: String = "") {
        // A failed/paused share task may rejoin the main app's active batch.
        // Its earlier result no longer belongs to the still-running siblings.
        if let previous, previous != batch { batches[previous]?.results[id] = nil }
        batches[batch, default: Batch()].pending.insert(id)
        if let activity, batches[batch]?.owner == nil {
            let owner = Owner(activity: activity, session: session)
            batches[batch]?.owner = owner
            openByActivity[owner] = batch
        }
        // A manual retry can rejoin a batch that still has active siblings.
        batches[batch]?.results[id] = nil
    }

    /// Call after registering active rows. Old, fully settled history is inert.
    mutating func restore(_ id: UUID, in batch: UUID, as outcome: Outcome) {
        batches[batch]?.results[id] = outcome
    }

    // Keep successful counts for this live batch. An explicitly removed stop
    // or failure must not supply a title, recovery action or later error.
    mutating func discardProblem(_ id: UUID, in batch: UUID) -> Bool {
        guard let outcome = batches[batch]?.results[id], outcome != .saved, outcome != .local else { return false }
        batches[batch]?.results[id] = nil
        return true
    }

    func closes(_ id: UUID, in batch: UUID) -> Bool {
        batches[batch]?.pending.count == 1 && batches[batch]?.pending.contains(id) == true
    }

    mutating func discardMissingErrors(in batch: UUID, exists: (UUID) -> Bool) {
        guard let prior = batches[batch] else { return }
        for (id, value) in prior.results where value.priority > 1 && !exists(id) {
            batches[batch]?.results[id] = nil
        }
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

    /// Look up a name only at settlement. Keeping metadata out of the ledger
    /// avoids copying titles or transfer records for large or restored batches.
    mutating func finish(_ id: UUID, in batch: UUID, as outcome: Outcome, silenceSuccess: Bool = false,
                         metadata: (UUID) -> (title: String, issueCode: Int?)? = { _ in nil }) -> Notice? {
        guard batches[batch]?.pending.remove(id) != nil else {
            // An explicit Photos retry can change a completed sibling's status.
            if batches[batch]?.results[id] != nil { batches[batch]?.results[id] = outcome }
            return nil
        }
        batches[batch]?.results[id] = outcome
        guard batches[batch]?.pending.isEmpty == true,
              let closed = batches.removeValue(forKey: batch) else { return nil }
        if let owner = closed.owner, openByActivity[owner] == batch {
            openByActivity[owner] = nil
        }

        var totals = ActivityTotals()
        var focus = id, priority = outcome.priority
        let single = closed.results.count == 1 ? metadata(id) : nil
        for (key, result) in closed.results {
            if result.priority > priority || (result.priority == priority && key < focus) {
                focus = key
                priority = result.priority
            }
            switch result {
            case .saved:       totals.include(.complete, album: true, savedToPhotos: true)
            case .local:       totals.include(.complete)
            case .albumFailed: totals.include(.complete, album: true)
            case .failed:      totals.include(.failed, issueCode: single?.issueCode)
            case .paused:      totals.include(.paused)
            case .cancelled:   totals.include(.cancelled)
            }
        }
        // Order-independent: stopping any part is silent unless a transfer
        // or Photos error still needs attention.
        guard (!silenceSuccess && totals.done == totals.total) || totals.failed > 0 || totals.missing > 0 else { return nil }
        let state = totals.snapshot(at: Date(), minutes: 0)
        // A just-deleted sibling may count towards the totals without a
        // remaining title. Never label a failure with a successful file.
        var source = single
        if totals.total > 1 {
            source = metadata(focus)
            if source == nil, focus != id, priority == outcome.priority { source = metadata(id); focus = id }
        }
        let name = TransferAttributes.short(source?.title ?? "", maxBytes: 96)
        let count = totals.total > 1 ? fmt("%ld 项", totals.total) : ""
        let subtitle = [count, String(name.prefix(36))].filter { !$0.isEmpty }.joined(separator: " · ")
        let body = [state.detail, state.resultAction].compactMap { $0 }.joined(separator: " · ")
        return Notice(batch: batch, focus: focus, title: state.resultTitle, subtitle: subtitle, body: body,
                      isSuccess: totals.done == totals.total && totals.missing == 0)
    }
}
