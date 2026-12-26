import Foundation

@main
enum TransferAdmissionTest {
    static func main() {
        var queue = TransferAdmission()
        let limit = TransferAdmission.limit
        let rows = (0..<16_384).map { _ in UUID() }
        let a = "app", b = "share"
        for (index, id) in rows.enumerated() {
            let admitted = queue.admit(id, in: a)
            precondition(admitted == (index < limit))
        }
        precondition(queue.occupied(in: a) == limit && queue.next(in: a) == nil)
        let share = UUID()
        precondition(queue.admit(share, in: b))
        for index in stride(from: limit + 1, to: rows.count, by: 3) {
            queue.release(rows[index], in: a)
        }
        // A retried cancellation gets a new position, even with the same UUID.
        let retried = rows[limit + 1]
        precondition(!queue.admit(retried, in: a))
        let original = rows[limit...].enumerated().compactMap { $0.offset % 3 == 1 ? nil : $0.element }
        var held = Array(rows.prefix(limit))
        for id in original + [retried] {
            let old = held.removeFirst()
            queue.release(old, in: a)
            queue.release(old, in: a)
            precondition(queue.ready(in: a))
            guard let actual = queue.next(in: a), actual == id else { fatalError("FIFO violation") }
            held.append(actual)
            precondition(queue.occupied(in: a) == limit)
        }
        for id in held { queue.release(id, in: a) }
        precondition(!queue.ready(in: a) && queue.occupied(in: a) == 0 && queue.occupied(in: b) == 1)
        var restored = TransferAdmission()
        for id in rows.prefix(50) { restored.add(id, in: a, waiting: true) }
        for _ in 0..<10_000 {
            restored.add(retried, in: a, waiting: true)
            restored.release(retried, in: a)
        }
        for id in rows.prefix(50) where id != retried {
            precondition(restored.next(in: a) == id)
            restored.release(id, in: a)
        }
        precondition(restored.occupied(in: a) == 0 && restored.next(in: a) == nil)
        print("PASS: \(limit) simultaneous files per session, 16384 ordered items, cancellations, retry fairness and restoration")
    }
}
