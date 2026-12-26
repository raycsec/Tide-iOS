import Foundation

@MainActor private final class Gate {
    private var pending: CheckedContinuation<String?, Never>?
    private(set) var starts = 0
    private(set) var ends = 0

    func read() async -> String? {
        starts += 1
        defer { ends += 1 }
        // Deliberately ignore cancellation until the simulated I/O completes.
        return await withCheckedContinuation { pending = $0 }
    }

    func send(_ value: String?) {
        precondition(pending != nil)
        let listener = pending
        pending = nil
        listener?.resume(returning: value)
    }
}

@main @MainActor private enum ClipboardPreviewTest {
    static func wait(_ condition: () -> Bool) async {
        let until = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(ContinuousClock.now < until, "Preview stalled")
            await Task.yield()
        }
    }

    static func main() async {
        let loader = ClipboardPreview<String>()
        var cards = [String]()
        func begin(_ disk: Gate, _ remote: Gate?) {
            let web: ClipboardPreview<String>.Load?
            if let remote { web = { await remote.read() } } else { web = nil }
            loader.start(cached: { await disk.read() }, remote: web, containsMedia: { $0 != "text" }) { item, origin in
                cards.append((origin == .history ? "disk." : "net.") + item)
            }
        }
        let legacy = Gate(), fast = Gate()
        begin(legacy, fast)
        await wait { legacy.starts == 1 && fast.starts == 1 }
        var tap = 0
        let first = Task { @MainActor in await loader.waitForCandidate(); tap += 1 }
        await Task.yield()
        fast.send("fresh")
        await wait { tap == 1 && cards == ["net.fresh"] }
        await first.value
        precondition(legacy.ends == 0)
        legacy.send("old")
        await wait { legacy.ends == 1 }
        precondition(cards == ["net.fresh"])
        print("PASS fresh media and a manual tap do not wait for a locked history")

        cards.removeAll()
        let hit = Gate(), refresh = Gate()
        begin(hit, refresh)
        await wait { hit.starts == 1 && refresh.starts == 1 }
        let second = Task { @MainActor in await loader.waitForCandidate(); tap += 1 }
        await Task.yield()
        hit.send("saved")
        await wait { tap == 2 && cards == ["disk.saved"] }
        await second.value
        refresh.send("better")
        await wait { cards == ["disk.saved", "net.better"] }
        print("PASS cached media releases a tap before a fresh response")

        for cacheFirst in [true, false] {
            cards.removeAll()
            let stored = Gate(), title = Gate()
            begin(stored, title)
            await wait { stored.starts == 1 && title.starts == 1 }
            if cacheFirst {
                stored.send("photo")
                await wait { !cards.isEmpty }
                title.send("text")
            } else {
                title.send("text")
                await wait { !cards.isEmpty }
                stored.send("photo")
            }
            await wait { stored.ends == 1 && title.ends == 1 }
            precondition(cards.last == "disk.photo")
        }
        print("PASS text-only network results cannot erase cached media in either order")

        cards.removeAll()
        let blockedCache = Gate(), blockedNetwork = Gate(), skipped = Gate()
        begin(blockedCache, blockedNetwork)
        await wait { blockedCache.starts == 1 && blockedNetwork.starts == 1 }
        for _ in 0..<1_000 { begin(skipped, skipped) }
        let latest = Gate(), latestNet = Gate()
        begin(latest, latestNet)
        await loader.waitForCandidate()
        precondition(latest.starts == 0 && latestNet.starts == 0 && skipped.starts == 0)
        blockedCache.send("obsolete")
        blockedNetwork.send("stale")
        await wait { latest.starts == 1 && latestNet.starts == 1 }
        precondition(cards.isEmpty && skipped.starts == 0)
        latestNet.send(nil)
        await wait { latestNet.ends == 1 }
        await loader.waitForCandidate()
        latest.send("latest")
        await wait { cards == ["disk.latest"] }
        print("PASS 1,000 superseded previews discarded, one latest replacement per lane")

        cards.removeAll()
        let web = Gate()
        begin(web, nil)
        await wait { web.starts == 1 }
        await loader.waitForCandidate()
        loader.cancel()
        web.send("late")
        await wait { web.ends == 1 }
        precondition(cards.isEmpty)
        let a = Gate(), b = Gate()
        begin(a, b)
        await wait { a.starts == 1 && b.starts == 1 }
        let cancelled = Task { @MainActor in await loader.waitForCandidate(); tap += 1 }
        await Task.yield()
        cancelled.cancel()
        await wait { tap == 3 }
        let pending = Task { @MainActor in await loader.waitForCandidate(); tap += 1 }
        await Task.yield()
        loader.cancel()
        await wait { tap == 4 }
        await pending.value
        a.send("late")
        b.send("late")
        await wait { a.ends == 1 && b.ends == 1 }
        precondition(cards.isEmpty)
        print("PASS no web prefetch without eligibility, cancelled waiters released, no late card")
    }
}
