import Foundation

/// Bounded passthrough, including a little room for a new MOV header and
/// indexes. No input or previously exported file is used for scratch space.
enum MediaAssembly {
    /// Local writers share a small, fair queue across previews, imports and
    /// downloads. One slot stays available for smaller files beside a large
    /// writer. No cross-process lock is held while waiting for PhotoKit or
    /// while an extension is suspended.
    actor Writers {
        static let large: Int64 = 64 * DownloadBudget.mib
        private struct Waiter {
            let target: URL
            let cost: Int
            let ready: CheckedContinuation<Void,Error>
        }
        private var used = 0
        private var targets = Set<URL>()
        private var pending = [UUID:Waiter]()
        private var order = [UUID]()
        private var head = 0
        private var heavy = false
        private var shortCursor = 0
        var queued: Int { pending.count }

        private func start(_ id: UUID, _ waiter: Waiter) {
            pending[id] = nil
            used += waiter.cost
            if waiter.cost == 3 { heavy = true }
            targets.insert(waiter.target)
            waiter.ready.resume()
        }

        private func wake() {
            while head < order.count {
                let id = order[head]
                guard let next = pending[id] else { head += 1; continue }
                if used + next.cost > 4 || targets.contains(next.target) {
                    // A queued large file cannot use the last slot. Skip
                    // ahead only while another large writer already runs.
                    guard heavy, used == 3 else { break }
                    shortCursor = max(shortCursor, head + 1)
                    while shortCursor < order.count {
                        let candidate = order[shortCursor]
                        shortCursor += 1
                        guard let quick = pending[candidate], quick.cost == 1, !targets.contains(quick.target) else { continue }
                        start(candidate, quick)
                        break
                    }
                    break
                }
                head += 1
                start(id, next)
            }
            if head == order.count || (head >= 128 && head > order.count/2) {
                order.removeFirst(head)
                shortCursor = max(0, shortCursor - head)
                head = 0
            }
        }

        private func cancel(_ id: UUID) {
            guard let waiter = pending.removeValue(forKey: id) else { return }
            waiter.ready.resume(throwing: CancellationError())
            wake()
        }

        func run<T: Sendable>(bytes: Int64, at destination: URL, operation: @Sendable () async throws -> T) async throws -> T {
            try Task.checkCancellation()
            let cost = bytes >= Self.large ? 3 : 1
            let id = UUID(), target = destination.standardizedFileURL
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void,Error>) in
                    guard !Task.isCancelled else { ready.resume(throwing: CancellationError()); return }
                    pending[id] = Waiter(target: target, cost: cost, ready: ready)
                    order.append(id)
                    wake()
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            defer {
                used -= cost
                if cost == 3 { heavy = false; shortCursor = head }
                targets.remove(target)
                wake()
            }
            try Task.checkCancellation()
            return try await operation()
        }
    }
    static let writers = Writers()

    static func perform(_ inputs: [URL], at destination: URL, prepare: @Sendable () throws -> Void = {},
                        operation: @Sendable (Int64) async throws -> Void) async throws {
        try Task.checkCancellation()
        var total: Int64 = 0
        for input in inputs {
            let amount = try StreamOutput.length(input)
            guard amount <= DownloadBudget.maximumTransferBytes - total else { throw DownloadBudget.Failure.tooLarge }
            total += amount
        }
        guard total > 0 else { throw DownloadBudget.Failure.invalid }
        let overhead = max(2 * DownloadBudget.mib, total / 8)
        let limit = min(DownloadBudget.maximumTransferBytes, total + overhead)
        try await writers.run(bytes: limit, at: destination) {
            try prepare()
            guard DownloadBudget.permitsWrite(limit, at: destination.deletingLastPathComponent()) else {
                throw DownloadBudget.Failure.space
            }
            try await operation(limit)
        }
    }

    static func validate(_ files: [URL], maximum: Int64) throws {
        var left = maximum
        for file in files {
            let n = try StreamOutput.length(file)
            guard n <= left else { throw DownloadBudget.Failure.tooLarge }
            left -= n
        }
    }

    /// Compare the media ranges of each track, not the offset of its first
    /// packet. Allow normal frame rounding and short AAC priming intervals.
    static func completeDuration(_ actual: Double, expected: Double, fps: Double = 0) -> Bool {
        guard actual.isFinite, expected.isFinite, expected > 0, actual > 0 else { return false }
        let tolerance = fps.isFinite && fps > 0 ? min(0.5, max(0.10, 2 / fps)) : 0.15
        return actual + min(expected * 0.25, tolerance) >= expected
    }

    /// AVFoundation writes its own container headers and indexes. A byte
    /// count from the reader alone cannot bound those or detect a competing
    /// writer in the other app-group process.
    struct OutputLimit: Sendable {
        let file: URL
        let maximum: Int64
        func check(capacity: (Int64,URL) -> Bool = DownloadBudget.permitsWrite) throws {
            try Task.checkCancellation()
            let manager = FileManager.default
            var length: Int64 = 0
            if manager.fileExists(atPath: file.path) {
                let info = try manager.attributesOfItem(atPath: file.path)
                guard info[.type] as? FileAttributeType == .typeRegular,
                      let number = info[.size] as? NSNumber, number.int64Value >= 0 else {
                    throw DownloadBudget.Failure.invalid
                }
                length = number.int64Value
            }
            guard length <= maximum else { throw DownloadBudget.Failure.tooLarge }
            guard capacity(maximum - length, file.deletingLastPathComponent()) else {
                throw DownloadBudget.Failure.space
            }
        }
        func watch() async throws {
            while true {
                try await Task.sleep(for: .milliseconds(500))
                try check()
            }
        }
        func observe(_ operation: @escaping @Sendable () async throws -> Void) async throws {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await operation() }
                group.addTask { try await watch() }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            try Task.checkCancellation()
        }
    }

    /// All readers of one asset share the same allowance. An overlapping or
    /// repeated sample table cannot multiply disk usage once per track.
    final class PacketBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int64
        private var packets = 0
        private var sinceCheck: Int64 = 0
        let outputLimit: OutputLimit

        init(bytes: Int64, output: URL) {
            remaining = bytes
            outputLimit = OutputLimit(file: output, maximum: bytes)
        }

        func consume(_ size: Int) throws {
            let inspect = try lock.withLock {
                guard size >= 0, remaining >= 0, Int64(size) <= remaining,
                      packets < 2_000_000 else { throw DownloadBudget.Failure.tooLarge }
                packets += 1
                remaining -= Int64(size)
                sinceCheck += Int64(size)
                if sinceCheck >= 16 * DownloadBudget.mib || packets % 4096 == 0 {
                    sinceCheck = 0
                    return true
                }
                return false
            }
            if inspect { try outputLimit.check() }
        }
    }

    /// The movie rename is the commit point. Before that rename, an old
    /// still image can be restored even if the process died mid-publication.
    struct Pair {
        let still: URL
        let movie: URL
        let stagedStill: URL
        let stagedMovie: URL
        private let previous: URL
        private let manager = FileManager.default

        init(still: URL, movie: URL) {
            self.still = still
            self.movie = movie
            stagedStill = still.appendingPathExtension("building.jpg")
            stagedMovie = movie.appendingPathExtension("building.mov")
            previous = still.appendingPathExtension("previous.jpg")
        }

        func prepare() throws {
            guard still != movie, still.deletingLastPathComponent() == movie.deletingLastPathComponent() else {
                throw DownloadBudget.Failure.invalid
            }
            if manager.fileExists(atPath: previous.path) {
                if manager.fileExists(atPath: stagedMovie.path) || !manager.fileExists(atPath: still.path) {
                    try StreamOutput.install(previous, at: still)
                } else {
                    try manager.removeItem(at: previous)
                }
            }
            for file in [stagedStill, stagedMovie] where manager.fileExists(atPath: file.path) {
                try manager.removeItem(at: file)
            }
        }

        func discard() {
            try? manager.removeItem(at: stagedStill)
            // Retain the recovery signal if rollback itself failed.
            if !manager.fileExists(atPath: previous.path) { try? manager.removeItem(at: stagedMovie) }
        }

        func publish() throws {
            let replacing = manager.fileExists(atPath: still.path)
            if replacing {
                _ = try StreamOutput.length(still)
                try manager.moveItem(at: still, to: previous)
            }
            var publishedStill = false
            do {
                try StreamOutput.install(stagedStill, at: still)
                publishedStill = true
                try StreamOutput.install(stagedMovie, at: movie)
            } catch {
                if replacing { try StreamOutput.install(previous, at: still) }
                else if publishedStill { try manager.removeItem(at: still) }
                throw error
            }
            if replacing { try? manager.removeItem(at: previous) }
        }
    }
}
