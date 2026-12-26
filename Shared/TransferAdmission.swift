import Foundation

/// Limit the number of live file transfers, independently of HTTP host
/// limits. Each file may own a group of ranges and a companion request.
/// Waiting IDs are cheap to cancel and re-enqueue, even in a large gallery.
struct TransferAdmission {
    private struct Lane {
        private(set) var occupied = Set<UUID>()
        private var queue = [(id: UUID, ticket: UInt64)]()
        private var waiting = [UUID: UInt64]()
        private var head = 0
        private var serial: UInt64 = 0

        var hasWaiting: Bool { !waiting.isEmpty }

        mutating func deferStart(_ id: UUID) {
            occupied.remove(id)
            guard waiting[id] == nil else { return }
            serial &+= 1
            waiting[id] = serial
            queue.append((id, serial))
        }
        mutating func occupy(_ id: UUID) {
            waiting[id] = nil
            occupied.insert(id)
        }
        mutating func release(_ id: UUID) {
            occupied.remove(id)
            waiting[id] = nil
            trim()
        }
        private mutating func trim() {
            while head < queue.count && waiting[queue[head].id] != queue[head].ticket { head += 1 }
            if head == queue.count || (head >= 256 && head >= queue.count / 2) {
                queue.removeFirst(head)
                head = 0
            }
            // Drop cancelled tickets trapped behind a slow first item.
            if queue.count > 512 && queue.count / 2 > waiting.count {
                queue = queue.filter { waiting[$0.id] == $0.ticket }
                head = 0
            }
        }
        mutating func take() -> UUID? {
            trim()
            guard head < queue.count else { return nil }
            let next = queue[head].id
            occupy(next)
            head += 1
            trim()
            return next
        }
    }
    private var lanes = [String: Lane]()
    #if MAIN_APP
    static let limit = 8
    #else
    static let limit = 4
    #endif
    func occupied(in session: String) -> Int { lanes[session]?.occupied.count ?? 0 }
    func ready(in session: String) -> Bool {
        occupied(in: session) < Self.limit && lanes[session]?.hasWaiting == true
    }
    mutating func add(_ id: UUID, in session: String, waiting: Bool) {
        if waiting { lanes[session, default: Lane()].deferStart(id) }
        else { lanes[session, default: Lane()].occupy(id) }
    }
    mutating func release(_ id: UUID, in session: String) {
        lanes[session]?.release(id)
    }
    mutating func admit(_ id: UUID, in session: String) -> Bool {
        let start = occupied(in: session) < Self.limit && lanes[session]?.hasWaiting != true
        add(id, in: session, waiting: !start)
        return start
    }
    mutating func next(in session: String) -> UUID? {
        guard ready(in: session) else { return nil }
        return lanes[session]?.take()
    }
}
