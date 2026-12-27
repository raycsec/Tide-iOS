import Foundation

/// Single foreground maintenance pass. An explicit clear cancels any
/// speculative pass and waits for it to relinquish the directories first.
actor StorageSchedule {
    static let shared = StorageSchedule()
    private var automatic: Task<Void, Never>?
    private var requested: Task<Void, Never>?
    private var lastPass: ContinuousClock.Instant?
    #if TIDE_SCHEDULE_TEST
    var cancellingMaintenance: Bool { automatic?.isCancelled == true && requested != nil }
    #endif

    func followForeground(initialDelay: Duration = .seconds(3), interval: Duration = .seconds(21_600),
                          perform: @escaping @Sendable () async -> Void) async {
        do {
            try await Task.sleep(for: initialDelay)
            while !Task.isCancelled {
                if let lastPass {
                    let delay = interval - lastPass.duration(to: .now)
                    if delay > .zero { try await Task.sleep(for: delay); continue }
                }
                if let requested {
                    await requested.value
                    if self.requested == requested { self.requested = nil; lastPass = .now }
                    continue
                }
                if let automatic {
                    await automatic.value
                    if self.automatic == automatic {
                        self.automatic = nil
                        if !automatic.isCancelled { lastPass = .now }
                    }
                    continue
                }
                let job = Task.detached(priority: .background) { await perform() }
                automatic = job
                await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                if automatic == job {
                    automatic = nil
                    if !job.isCancelled { lastPass = .now }
                }
                try Task.checkCancellation()
                if job.isCancelled { try await Task.sleep(for: initialDelay) }
            }
        } catch { return }
    }

    func clear(_ perform: @escaping @Sendable () async -> Void) async {
        if let requested { await requested.value; return }
        await clearSelected(perform)
    }

    // Different windows can select different categories. Serialize requests
    // without acknowledging a choice that was never executed.
    func clearSelected<Result: Sendable>(_ perform: @escaping @Sendable () async -> Result) async -> Result {
        let pending = automatic
        let earlier = requested
        pending?.cancel()
        let job = Task.detached(priority: .utility) {
            await earlier?.value
            await pending?.value
            return await perform()
        }
        let completion = Task { _ = await job.value }
        requested = completion
        let result = await job.value
        if requested == completion { requested = nil; lastPass = .now }
        return result
    }
}
