import Foundation

private actor SlowFrame {
    var order = [Int]()
    private var pending = [Int: CheckedContinuation<Void, Never>]()

    func render(_ id: Int) async -> Int {
        order.append(id)
        // A decoder can outlive the waiting cell and even ignore cancellation.
        await withCheckedContinuation { pending[id] = $0 }
        return id
    }

    func release(_ id: Int) {
        guard let reply = pending.removeValue(forKey: id) else { preconditionFailure("missing job") }
        reply.resume()
    }
}

@main enum PreviewWorkTest {
    static func until(_ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(15)
        while !(await condition()) {
            precondition(ContinuousClock.now < deadline, "preview worker stalled")
            await Task.yield()
        }
    }

    static func run() async {
        let queue = PreviewWorkQueue<String, Int>(limit: 1, backlog: 2)
        let service = SlowFrame()
        func request(_ key: String, _ id: Int, urgent: Bool = false) -> Task<Int?, Never> {
            Task {
                await queue.value(for: key, urgent: urgent) { await service.render(id) }
            }
        }
        let first = request("shared", 1)
        await until { await service.order == [1] }
        let second = request("shared", 2)
        await until { await queue.readerCount(for: "shared") == 2 }
        first.cancel()
        let cancelled = await first.value
        precondition(cancelled == nil)
        let stale = request("old", 3)
        await until { await queue.readerCount(for: "old") == 1 }
        let row = request("visible", 4)
        await until { await queue.readerCount(for: "visible") == 1 }
        let excess = await request("extra", 5).value
        precondition(excess == nil)
        let activity = request("activity", 6, urgent: true)
        await until { await queue.readerCount(for: "activity") == 1 }
        let evicted = await stale.value
        precondition(evicted == nil)
        await service.release(1)
        let image = await second.value
        precondition(image == 1)
        await until { await service.order == [1, 6] }
        await service.release(6)
        let chosen = await activity.value
        precondition(chosen == 6)
        await until { await service.order == [1, 6, 4] }
        await queue.cancelAll()
        let removed = await row.value
        precondition(removed == nil)
        let replacement = request("visible", 7)
        await until { await queue.readerCount(for: "visible") == 1 }
        let before = await service.order
        precondition(before == [1, 6, 4])
        await service.release(4)
        await until { await service.order == [1, 6, 4, 7] }
        let readers = await queue.readerCount(for: "visible")
        precondition(readers == 1)
        await service.release(7)
        let fresh = await replacement.value
        let active = await queue.occupied
        precondition(fresh == 7 && active == 0)
    }

    static func main() async {
        await run()
        print("PASS preview sharing, bounded backlog, foreground priority and late cancellation")
    }
}
