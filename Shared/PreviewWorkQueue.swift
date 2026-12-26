import Foundation

/// Coalesce requests for one version of a preview. Jobs and their readers
/// are separate so a disappearing cell cannot cancel another view's image.
actor PreviewWorkQueue<Key: Hashable & Sendable, Value: Sendable> {
    private typealias Reader = CheckedContinuation<Value?, Never>
    private struct Job {
        let ticket = UUID()
        let load: @Sendable () async -> Value?
        var readers: [UUID: Reader]
        var urgent: Bool
        var worker: Task<Void, Never>?
    }

    private let limit: Int
    private let backlog: Int
    private var jobs = [Key: Job]()
    private var waiting = [Key]()
    private var active = 0

    init(limit: Int, backlog: Int = 64) {
        precondition(limit > 0 && backlog > 0)
        self.limit = limit
        self.backlog = backlog
    }

    func value(for key: Key, urgent: Bool = false, load: @escaping @Sendable () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        let result: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else { reply.resume(returning: nil); return }
                if jobs[key] != nil {
                    jobs[key]?.readers[id] = reply
                    if urgent { jobs[key]?.urgent = true }
                    return
                }
                // A burst of off-screen requests cannot retain a whole
                // library. Preserve slots for the viewer or Live Activity.
                if waiting.count >= backlog {
                    guard urgent, let displaced = waiting.first(where: { jobs[$0]?.urgent == false }) else {
                        reply.resume(returning: nil)
                        return
                    }
                    discard(displaced)
                }
                jobs[key] = Job(load: load, readers: [id: reply], urgent: urgent)
                waiting.append(key)
                startAvailable()
            }
        } onCancel: {
            Task { await self.leave(key, id: id) }
        }
        return Task.isCancelled ? nil : result
    }

    #if TIDE_PREVIEW_WORK_TEST
    func readerCount(for key: Key) -> Int { jobs[key]?.readers.count ?? 0 }
    var occupied: Int { active }
    #endif

    func cancelAll() {
        for key in Array(jobs.keys) { discard(key) }
    }

    private func leave(_ key: Key, id: UUID) {
        guard let reader = jobs[key]?.readers.removeValue(forKey: id) else { return }
        if jobs[key]?.readers.isEmpty == true { discard(key) }
        reader.resume(returning: nil)
    }

    private func discard(_ key: Key) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        if let worker = job.worker {
            // Keep the slot occupied until cancellation actually finishes.
            worker.cancel()
        } else {
            waiting.removeAll { $0 == key }
        }
        for reply in job.readers.values { reply.resume(returning: nil) }
    }

    private func startAvailable() {
        while active < limit && !waiting.isEmpty {
            let index = waiting.firstIndex { jobs[$0]?.urgent == true } ?? 0
            let key = waiting.remove(at: index)
            guard let job = jobs[key], job.worker == nil else { continue }
            active += 1
            let ticket = job.ticket, load = job.load
            jobs[key]?.worker = Task.detached(priority: job.urgent ? .userInitiated : .utility) {
                let result = Task.isCancelled ? nil : await load()
                await self.complete(key, ticket: ticket, result: result)
            }
        }
    }

    private func complete(_ key: Key, ticket: UUID, result: Value?) {
        active -= 1
        defer { startAvailable() }
        guard jobs[key]?.ticket == ticket, let job = jobs.removeValue(forKey: key) else { return }
        for reader in job.readers.values { reader.resume(returning: result) }
    }
}
