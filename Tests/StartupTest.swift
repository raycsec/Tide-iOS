import Foundation

// Foundation-only fixtures keep these checks runnable without an iOS runtime.
enum Space {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    static let own = "app"
}
enum DownloadBudget { static let maximumRecordBytes = 4096 }
struct Transfer: Codable, Sendable {
    enum Phase: String, Codable, Sendable { case running, finished, paused, failed }
    struct Track: Codable, Sendable { let generation: UUID; var pending: Bool }
    var id = UUID()
    var generation = UUID()
    var created = Date()
    var phase: Phase = .finished
    var session = Space.own
    var companion: Track?
    var active: Bool { phase == .running }
    var safeRecord: Bool { session == Space.own || session == "share" }
    static func recovered(_ folder: URL, id: UUID) -> Self? { nil }
    var folder: URL { Space.root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func write() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("task.json"), options: .atomic)
    }
}

private actor Gate {
    var calls = 0
    var open = false
    var waiting = [CheckedContinuation<Void, Never>]()
    func hold() async {
        calls += 1
        if !open { await withCheckedContinuation { waiting.append($0) } }
    }
    func started() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while calls == 0 {
            precondition(ContinuousClock.now < deadline, "worker did not reach gate")
            await Task.yield()
        }
    }
    func release() {
        open = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

@main enum StartupTest {
    @MainActor static func main() async throws {
        try FileManager.default.createDirectory(at: Space.root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Space.root) }
        try await disk()
        await race()
        await maintenance()
    }

    static func disk() async throws {
        // A share extension creates its task folder just before writing its record.
        let handoff = Transfer(session: "share")
        try FileManager.default.createDirectory(at: handoff.folder, withIntermediateDirectories: true)
        guard let early = await TransferDisk.read(known: [:]) else { fatalError("early scan") }
        precondition(early.fresh.rows.isEmpty && early.rootVersion == nil)
        try handoff.write()
        let changed = await TransferDisk.rootChanged(since: early.rootVersion)
        precondition(changed)
        let published = await TransferDisk.read(known: early.stamps)
        precondition(published?.fresh.transfer(handoff.id)?.generation == handoff.generation)
        try FileManager.default.removeItem(at: handoff.folder)
        let rows = (0..<128).map { _ in Transfer() }
        for row in rows { try row.write() }
        let running = Transfer(phase: .running, companion: .init(generation: UUID(), pending: true))
        try running.write()
        try Transfer(session: "unknown").write()
        let oversized = Transfer()
        try oversized.write()
        try Data(count: DownloadBudget.maximumRecordBytes+1).write(to: oversized.folder.appendingPathComponent("task.json"))
        guard let cold = await TransferDisk.read(known: [:]) else { fatalError("missing directory") }
        precondition(cold.fresh.rows.count == 129 && cold.kept.isEmpty)
        precondition(cold.fresh.callback(generation: running.companion!.generation)?.id == running.id)
        precondition(cold.stamps[running.id] == nil && cold.stamps[oversized.id] == nil)
        guard let warm = await TransferDisk.read(known: cold.stamps) else { fatalError("warm read") }
        precondition(warm.kept.count == cold.stamps.count && warm.fresh.rows.count + warm.kept.count == 129)
        precondition(warm.fresh.transfer(running.id) != nil)
        var edited = rows[0]
        edited.phase = .failed
        edited.generation = UUID()
        try edited.write()
        try FileManager.default.removeItem(at: rows[1].folder)
        let remote = Transfer(session: "share")
        try remote.write()
        guard let latest = await TransferDisk.read(known: warm.stamps),
              let restored = latest.applying(to: cold.fresh, changed: [], dirty: []) else { fatalError("refresh") }
        precondition(restored.transfer(edited.id)?.generation == edited.generation)
        precondition(restored.transfer(rows[1].id) == nil && restored.transfer(remote.id) != nil)
        precondition(restored.activeCount == 1 && restored.rows.count == 129)
        print("PASS cold and warm queue, file replacement, oversized record, deletion, new extension row and companion")
    }

    @MainActor private static func race() async {
        let reader = TransferInventory(), gate = Gate()
        var rows = (0..<6).map { _ in Transfer(phase:.running, session: "share") }
        let snapshot = TransferDisk.Snapshot(fresh: TransferStore(rows), kept: [], stamps: [:])
        var publications = 0
        var committed = TransferStore()
        let load: @Sendable (TransferDisk.Stamps) async -> TransferDisk.Snapshot? = { _ in
            await gate.hold()
            return snapshot
        }
        let group = (0..<32).map { _ in
            Task { @MainActor in
                await reader.read(initialOnly:true, load:load) { incoming, changed in
                    publications += 1
                    committed = incoming.applying(to:TransferStore(rows), changed:changed, dirty:[rows[3].id])!
                }
            }
        }
        await gate.started()
        rows[0].phase = .paused
        rows[1].phase = .finished
        rows[2].generation = UUID()
        rows[3].phase = .failed
        let removed = rows.removeLast()
        let added = Transfer()
        rows.append(added)
        for row in [rows[0], rows[1], rows[2], removed, added] { reader.changed(row.id) }
        group[0].cancel()
        await gate.release()
        for waiter in group { await waiter.value }
        let calls = await gate.calls
        precondition(calls == 1 && publications == 1 && reader.ready && reader.current)
        precondition(committed.transfer(removed.id) == nil && committed.transfer(added.id) != nil)
        precondition(committed.transfer(rows[0].id)?.phase == .paused && committed.transfer(rows[1].id)?.phase == .finished)
        precondition(committed.callback(generation: rows[2].generation)?.id == rows[2].id)
        precondition(committed.transfer(rows[3].id)?.phase == .failed)
        await reader.read(initialOnly:false, load:{ _ in nil }) { _,_ in preconditionFailure("failed scan published") }
        precondition(reader.ready && !reader.current)
        await reader.read(initialOnly:true, load:load) { _,_ in publications += 1 }
        precondition(publications == 2 && reader.current)
        print("PASS 32 cold readers share one scan, racing edits and removals win, failure keeps previous state and retries")
    }

    private static func maintenance() async {
        let scheduler = StorageSchedule(), active = Gate(), manual = Gate()
        let foreground = Task {
            await scheduler.followForeground(initialDelay:.milliseconds(2), interval:.seconds(30)) {
                await active.hold()
                precondition(Task.isCancelled)
            }
        }
        await active.started()
        let first = Task { await scheduler.clear { await manual.hold() } }
        // Hold the automatic worker until the explicit clear has cancelled it.
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !(await scheduler.cancellingMaintenance) {
            precondition(ContinuousClock.now < deadline, "manual cleanup did not preempt automatic maintenance")
            await Task.yield()
        }
        let count = await manual.calls
        precondition(count == 0)
        await active.release()
        await manual.started()
        let second = Task { await scheduler.clear { await manual.hold() } }
        await Task.yield()
        await manual.release()
        await first.value
        await second.value
        foreground.cancel()
        await foreground.value
        let before = await active.calls
        precondition(before == 1)
        let earlyExit = Task {
            await scheduler.followForeground(initialDelay:.seconds(5)) { preconditionFailure("speculation ran after exit") }
        }
        earlyExit.cancel()
        await earlyExit.value
        let web = Gate()
        let webJob = Task { await scheduler.clearSelected { await web.hold(); return "web" } }
        await web.started()
        let logsJob = Task {
            await scheduler.clearSelected {
                let released = await web.open
                precondition(released, "different selections must be serialized")
                return "logs"
            }
        }
        await Task.yield()
        await web.release()
        let a = await webJob.value
        let b = await logsJob.value
        precondition(a == "web" && b == "logs")
        print("PASS deferred maintenance, manual clear waits for cancellation, leaving foreground stops speculation")
        print("PASS independent cleanup selections return their own results")
    }
}
