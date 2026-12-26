import Foundation

// Standalone test fixture. Compile with Shared/TransferStore.swift only.
// The index needs task identity and lifecycle, independent of the iOS SDK.
struct Transfer {
    enum Phase: CaseIterable { case waiting, running, processing, paused, finished, failed, cancelled }
    struct Track {
        let generation = UUID()
        var pending = true
    }
    let id = UUID()
    var generation = UUID()
    var phase: Phase = .running
    var companion: Track?
    var bytes = 0
    var active: Bool { phase == .waiting || phase == .running || phase == .processing }
}

@main enum TransferStoreTest {
    static func main() {
        var first = Transfer()
        var second = Transfer(phase: .waiting)
        let track = Transfer.Track()
        first.companion = track
        var store = TransferStore([first, second, first])
        precondition(store.rows.count == 2 && store.activeCount == 2)
        precondition(store.callback(generation: first.generation)?.id == first.id)
        precondition(store.callback(generation: second.generation) == nil)
        precondition(store.callback(generation: track.generation)?.id == first.id)

        let old = store.rows
        first.bytes = 512
        let progress = store.put(first)
        precondition(progress.id == first.id && !progress.sections && !progress.records)
        precondition(!progress.finished && !progress.active)
        precondition(old[0].bytes == 0 && store.transfer(first.id)?.bytes == 512)

        first.phase = .processing
        let processing = store.put(first)
        precondition(processing.sections && !processing.active && !processing.records)
        precondition(store.callback(generation: first.generation) == nil)
        precondition(store.callback(generation: track.generation)?.id == first.id)
        first.companion?.pending = false
        _ = store.put(first)
        precondition(store.callback(generation: track.generation) == nil)

        first.companion?.pending = true
        _ = store.put(first)
        first.companion = nil
        first.phase = .running
        first.generation = track.generation
        _ = store.put(first)
        precondition(store.callback(generation: track.generation)?.id == first.id)
        first.generation = UUID()
        _ = store.put(first)
        precondition(store.callback(generation: track.generation) == nil)
        precondition(store.callback(generation: first.generation)?.id == first.id)

        first.phase = .paused
        let paused = store.put(first)
        precondition(paused.active && paused.sections && !paused.records && store.activeCount == 1)
        precondition(store.callback(generation: first.generation) == nil)
        first.phase = .finished
        let finished = store.put(first)
        precondition(finished.records && finished.finished && !finished.active)
        second.phase = .failed
        let failed = store.put(second)
        precondition(failed.records && !failed.finished && failed.active && store.activeCount == 0)
        second.phase = .running
        let retry = store.put(second)
        precondition(retry.records && retry.active && store.activeCount == 1)

        let third = Transfer()
        let insertion = store.prepend([third])
        precondition(insertion.active && !insertion.records && !insertion.finished)
        let ids: Set<UUID> = [first.id, third.id, second.id, UUID()]
        precondition(store.transfers(matching: ids).map(\.id) == [third.id, first.id, second.id])
        let removal = store.remove([first.id])
        precondition(!removal.active && removal.records && removal.finished)
        _ = store.remove([first.id])
        precondition(store.transfer(first.id) == nil && store.callback(generation: second.generation)?.id == second.id)
        _ = store.remove([third.id])
        precondition(store.callback(generation: third.generation) == nil && store.activeCount == 1)
        precondition(store.rows.map(\.id) == [second.id])
        _ = store.prepend([first, third])
        let batch = store.remove([first.id, third.id, UUID()])
        precondition(batch.active && batch.finished && store.rows.map(\.id) == [second.id])
        print("PASS transfer lifecycle, companion promotion, invalidation scopes, duplicate IDs and queue order")
        stress()
    }

    static func stress() {
        var expected = (0..<128).map { _ in Transfer() }
        var store = TransferStore(expected)
        var stale = Set<UUID>()
        for i in 0..<4096 {
            let index = (i * 37) % expected.count
            var row = expected[index]
            if let track = row.companion { stale.insert(track.generation) }
            stale.insert(row.generation)
            row.generation = UUID()
            row.phase = Transfer.Phase.allCases[i % Transfer.Phase.allCases.count]
            row.companion = i.isMultiple(of: 3) ? .init() : nil
            row.bytes = i
            expected[index] = row
            _ = store.put(row)
            if i.isMultiple(of: 31) {
                let removed = expected.remove(at: index)
                _ = store.remove([removed.id])
                precondition(store.callback(generation: removed.generation) == nil)
                let new = Transfer()
                expected.insert(new, at: 0)
                _ = store.prepend([new])
            }
            if i.isMultiple(of: 101) { store = TransferStore(store.rows) }
            if i.isMultiple(of: 13) {
                precondition(store.activeCount == expected.filter(\.active).count)
                precondition(store.rows.map(\.id) == expected.map(\.id))
                for item in expected {
                    precondition(store.transfer(item.id)?.bytes == item.bytes)
                    let primary = store.callback(generation: item.generation)
                    precondition(primary?.id == (item.phase == .running ? item.id : nil))
                    if let track = item.companion {
                        precondition(store.callback(generation: track.generation)?.id == (item.active ? item.id : nil))
                    }
                }
            }
        }
        precondition(stale.allSatisfy { store.callback(generation: $0) == nil })
        print("PASS 4096 state transitions, removals, reloads and stale generation checks")
    }
}
