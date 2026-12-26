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

        static func membership(_ items: [Transfer]) -> Change {
            Change(id: nil, active: items.contains(where: \.active), sections: true,
                   records: items.contains { !$0.active && $0.phase != .paused },
                   finished: items.contains { $0.phase == .finished })
        }
    }

    private(set) var rows = [Transfer]()
    private(set) var activeCount = 0
    private var positions = [UUID: Int]()
    private var callbacks = [UUID: Int]()

    init(_ input: [Transfer] = []) {
        rows = input
        rebuild()
    }

    /// Reindex once per structural edit. Keep the newest row if a restored
    /// directory was duplicated, without copying a valid input array.
    private mutating func rebuild() {
        positions.removeAll(keepingCapacity: true)
        positions.reserveCapacity(rows.count)
        callbacks.removeAll(keepingCapacity: true)
        activeCount = 0
        var index = 0
        for source in rows.indices {
            let row = rows[source]
            guard positions[row.id] == nil else { continue }
            if index != source { rows[index] = row }
            positions[row.id] = index
            register(row, at: index)
            index += 1
        }
        if index < rows.count { rows.removeLast(rows.count - index) }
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

    mutating func prepend(_ items: [Transfer]) -> Change {
        let replacing = items.contains { positions[$0.id] != nil }
        rows.insert(contentsOf: items, at: 0)
        rebuild()
        return replacing ? .reset : .membership(items)
    }

    mutating func remove(_ ids: Set<UUID>) -> Change {
        let change = Change.membership(ids.compactMap { transfer($0) })
        rows.removeAll { ids.contains($0.id) }
        rebuild()
        return change
    }

    mutating func put(_ item: Transfer) -> Change {
        guard let index = positions[item.id] else {
            return prepend([item])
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
