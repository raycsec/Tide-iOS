import Foundation

/// One running operation and one replacement. A SQLite read or network
/// delegate may take time to stop after cancellation. Do not queue a task
/// for every intermediate pasteboard change while it winds down.
@MainActor private final class ClipboardLane {
    typealias Work = @MainActor () async -> Void
    private var running: Task<Void, Never>?
    private var replacement: Work?

    func cancel() {
        replacement = nil
        running?.cancel()
    }

    var active: Bool { running != nil && running?.isCancelled == false }
    var hasWork: Bool { active || replacement != nil }

    func submit(_ work: @escaping Work) {
        if running != nil {
            replacement = work
            return
        }
        running = Task { @MainActor [weak self] in
            if !Task.isCancelled { await work() }
            self?.completed()
        }
    }

    private func completed() {
        running = nil
        guard let next = replacement else { return }
        replacement = nil
        submit(next)
    }
}

/// Lookup closures only start asynchronous work. Database access, parsing
/// and network I/O remain on the executors owned by HistoryItem and Resolver.
@MainActor final class ClipboardPreview<Value> {
    typealias Load = @MainActor () async -> Value?
    enum Source { case history, network }

    private let history = ClipboardLane()
    private let network = ClipboardLane()
    private var hasMedia = false
    var isLoading: Bool { history.hasWork || network.hasWork }
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?

    func cancel() {
        history.cancel()
        network.cancel()
        resume()
    }

    func start(cached: @escaping Load, remote: Load?,
               containsMedia: @escaping @MainActor (Value) -> Bool,
               display: @escaping @MainActor (Value, Source) -> Void) {
        cancel()
        hasMedia = false
        history.submit { [weak self] in
            guard let value = await cached(), !Task.isCancelled, let self, !self.hasMedia,
                  containsMedia(value) else { return }
            self.hasMedia = true
            self.resume()
            display(value, .history)
        }
        guard let remote else { return }
        network.submit { [weak self] in
            let result = await remote()
            guard !Task.isCancelled, let self else { return }
            self.resume()
            guard let result else { return }
            if containsMedia(result) {
                self.hasMedia = true
                self.history.cancel()
            } else if self.hasMedia { return }
            display(result, .network)
        }
    }

    /// A tap can join a running request. Never hold a manual open behind a
    /// database migration, a cancelled request or an ineligible web preview.
    func waitForCandidate() async {
        guard !Task.isCancelled, !hasMedia, network.active else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                resume()
                waiter = (id, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.waiter?.id == id { self?.resume() }
            }
        }
    }

    private func resume() {
        let pending = waiter
        waiter = nil
        pending?.continuation.resume()
    }
}
