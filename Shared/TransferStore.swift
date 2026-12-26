import Foundation

/// One ordered collection owns the transfer state. Indexes contain positions
/// only, so a callback never sees an obsolete copy of a track or its progress.
struct TransferStore {
    struct Change {
        let id: UUID?
        let active: Bool
        let sections: Bool
        let records: Bool
        let finished: Bool

        static let reset = Change(id: nil, active: true, sections: true, records: true, finished: true)
    }

    private(set) var rows = [Transfer]()
    private(set) var activeCount = 0
    private var positions = [UUID: Int]()
    private var callbacks = [UUID: Int]()

    init(_ input: [Transfer] = []) {
        positions.reserveCapacity(input.count)
        rows.reserveCapacity(input.count)
        // Keep the first (newest) record if a restored directory was duplicated.
        for row in input where positions[row.id] == nil {
            let index = rows.count
            positions[row.id] = index
            rows.append(row)
            register(row, at: index)
        }
    }

    func transfer(_ id: UUID) -> Transfer? {
        positions[id].map { rows[$0] }
    }

    func transfers(matching ids: Set<UUID>) -> [Transfer] {
        ids.compactMap { positions[$0] }.sorted().map { rows[$0] }
    }

    func callback(generation: UUID) -> Transfer? {
        callbacks[generation].map { rows[$0] }
    }

    private mutating func register(_ item: Transfer, at index: Int) {
        guard item.active else { return }
        activeCount += 1
        if item.phase == .running { callbacks[item.generation] = index }
        if let track = item.companion, track.pending { callbacks[track.generation] = index }
    }

    private mutating func unregister(_ item: Transfer, at index: Int) {
        guard item.active else { return }
        activeCount -= 1
        if callbacks[item.generation] == index { callbacks[item.generation] = nil }
        if let track = item.companion, callbacks[track.generation] == index {
            callbacks[track.generation] = nil
        }
    }

    mutating func prepend(_ items: [Transfer]) {
        guard !items.isEmpty else { return }
        self = TransferStore(items + rows)
    }

    mutating func remove(_ id: UUID) {
        guard let index = positions[id] else { return }
        let removed = rows.remove(at: index)
        positions[id] = nil
        unregister(removed, at: index)
        for offset in index..<rows.count {
            let item = rows[offset]
            positions[item.id] = offset
            if item.phase == .running { callbacks[item.generation] = offset }
            if item.active, let track = item.companion, track.pending { callbacks[track.generation] = offset }
        }
    }

    mutating func put(_ item: Transfer) -> Change {
        guard let index = positions[item.id] else {
            prepend([item])
            return .reset
        }
        let old = rows[index]
        if old.phase != item.phase || old.generation != item.generation ||
            old.companion?.generation != item.companion?.generation ||
            old.companion?.pending != item.companion?.pending {
            // A companion may become the primary with the exact same tag.
            unregister(old, at: index)
            register(item, at: index)
        }
        rows[index] = item
        return Change(id: item.id, active: old.active != item.active,
                      sections: old.phase != item.phase || !item.active,
                      records: (!old.active && old.phase != .paused) || (!item.active && item.phase != .paused),
                      finished: old.phase == .finished || item.phase == .finished)
    }
}
