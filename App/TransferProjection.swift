import Foundation

/// One instance per visible list. A burst of completions can invalidate a
/// pending rebuild, but cannot keep moving its earliest start into the future.
@MainActor final class TransferProjection {
    private var nextStart: ContinuousClock.Instant?

    func build<Output: Sendable>(from center: Transfers,
                                 including include: (Transfer) -> Bool,
                                 using project: @escaping @Sendable ([Transfer]) -> Output) async -> Output? {
        if let nextStart, ContinuousClock.now < nextStart {
            do { try await Task.sleep(until: nextStart, clock: .continuous) }
            catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        nextStart = ContinuousClock.now.advanced(by: .milliseconds(150))
        // Isolate the worker from live progress. Retaining the store's own
        // array across an await would force a copy on the next byte callback.
        let snapshot = center.rows.filter(include)
        let worker = Task.detached(priority: .userInitiated) { project(snapshot) }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        return Task.isCancelled ? nil : result
    }
}
