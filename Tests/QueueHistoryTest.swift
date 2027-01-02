import Foundation

// Standalone fixture for the production queue projection. Neither type
// implements media I/O, retries, or a real task manifest. Compile with
// App/QueueHistory.swift only.
struct Transfer {
    enum Phase: CaseIterable { case waiting, running, processing, paused, finished, failed, cancelled }
    let id: UUID, created: Date, phase: Phase
    var album = true
    var saved = false
    var active: Bool { [.waiting, .running, .processing].contains(phase) }
    var canResume: Bool { phase == .paused }
}
enum RecordArchive {
    struct Download {
        let id: UUID, date: Date, status: Transfer.Phase
    }
}

@main enum QueueHistoryTest {
    typealias Snapshot = RecordArchive.Download
    static func id(_ i: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", i))!
    }
    static func date(_ n: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(n)) }
    static func chronological(_ left: (Date, UUID), _ right: (Date, UUID)) -> Bool {
        left.0 > right.0 || (left.0 == right.0 && left.1.uuidString > right.1.uuidString)
    }

    static func main() {
        // Many identical timestamps; some snapshots collide with real local
        // transfers of different dates/statuses. Others collide ONLY with
        // hidden content duplicates or a running task not in the history input.
        let local = QueueHistory.sortedLocal((0..<150).map {
            Transfer(id: id($0), created: date(($0 * 23) % 11),
                     phase: $0.isMultiple(of: 3) ? .failed : .finished)
        })
        let hidden = (180..<207).map(id)
        let owned = Set(local.map(\.id) + hidden)
        let phases = Transfer.Phase.allCases
        let archive = (85..<376).map { i in
            Snapshot(id: id(i), date: date((i * 5 + 2) % 14), status: phases[i % phases.count])
        }.sorted { chronological(($0.date, $0.id), ($1.date, $1.id)) }

        for filter in QueueFilter.allCases {
            let filtered = archive.filter { filter.matches($0) }
            let expected = (local.filter { filter.matches($0) }.map { ($0.created, $0.id) } +
                filtered.filter { !owned.contains($0.id) }.map { ($0.date, $0.id) })
                .sorted(by: chronological).map { $0.1 }

            // Drive the very same frontier/next-page decision used by QueueView.
            // The oracle knows all rows; a partial database window must never
            // publish an older item in front of a not-yet-read newer record.
            for limit in [1, 2, 15, 60, 120, 900] {
                var seen = 0
                while true {
                    let read = filtered.prefix(seen)
                    // The production reader drops payloads already owned at
                    // commit. Other live transfers can appear after a read.
                    let cached = read.filter { !hidden.contains($0.id) }
                    let page = QueueHistory.window(local: local, archive: cached, frontier: read.last,
                        archiveEnded: seen == filtered.count, limit: limit,
                        localMatches: { filter.matches($0) }, owns: owned.contains)
                    let ids = page.rows.map(\.id)
                    precondition(ids == Array(expected.prefix(ids.count)))
                    precondition(ids.count == Set(ids).count && ids.count <= limit)
                    for row in page.rows {
                        switch row {
                        case .local(let item): precondition(owned.contains(item.id))
                        case .snapshot(let item): precondition(!owned.contains(item.id))
                        }
                    }
                    if !page.needsArchive {
                        precondition(ids == Array(expected.prefix(limit)))
                        if seen == filtered.count { precondition(page.hasMore == (expected.count > limit)) }
                        break
                    }
                    precondition(seen < filtered.count && ids.count < limit && page.hasMore)
                    seen = min(filtered.count, seen + 7)
                }
            }
        }

        // Ghost active/paused records can match a historical status filter,
        // but stay snapshots, and missing saved != a known failed album write.
        for phase in Transfer.Phase.allCases {
            let item = Snapshot(id: id(900), date: date(0), status: phase)
            precondition(!QueueFilter.album.matches(item))
            precondition(QueueFilter.running.matches(item) == [.waiting, .running, .processing].contains(phase))
            precondition(QueueFilter.paused.matches(item) == (phase == .paused))
            let page = QueueHistory.window(local: [], archive: [item], frontier: item, archiveEnded: true,
                                           limit: 1, localMatches: { _ in true }, owns: { _ in false })
            guard case .snapshot? = page.rows.first else { preconditionFailure("Runnable ghost") }
        }
        print("PASS queue history: stable native chronology, tied dates, bounded prefixes, all status filters, local UUID precedence, inert snapshots")
    }
}
