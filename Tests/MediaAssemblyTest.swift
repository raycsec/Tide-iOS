import Foundation

// This standalone executable links the real file publisher in Ranges.swift.
// It neither sends requests nor instantiates the parser or an Apple framework.
struct Problem: Error { init(_ message: String) {} }
enum SizeHeader { static func condition(for value: String) -> String? { nil } }

@main enum MediaAssemblyTest {
    typealias Failure = DownloadBudget.Failure

    private actor Barrier {
        private var waits = [Int: CheckedContinuation<Void, Never>]()
        func hold(_ ticket: Int) async {
            await withCheckedContinuation { waits[ticket] = $0 }
        }
        func blocked(_ ticket: Int) -> Bool { waits[ticket] != nil }
        func release(_ ticket: Int) { waits.removeValue(forKey: ticket)?.resume() }
    }

    private static func until(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            precondition(ContinuousClock.now < end, "media writer did not advance")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func scheduling(_ root: URL) async throws {
        let gate = MediaAssembly.Writers(), barrier = Barrier()
        func submit(_ id: Int, _ bytes: Int64, _ file: String) -> Task<Void, Error> {
            Task {
                try await gate.run(bytes: bytes, at: root.appendingPathComponent(file)) {
                    await barrier.hold(id)
                }
            }
        }
        let first = submit(1, 1, "one")
        try await until { await barrier.blocked(1) }
        let second = submit(2, 1, "two")
        try await until { await barrier.blocked(2) }
        let duplicate = submit(3, 1, "one")
        try await until { await gate.queued == 1 }
        duplicate.cancel()
        do { try await duplicate.value; preconditionFailure("cancelled work admitted") }
        catch is CancellationError {}
        let large = submit(4, MediaAssembly.Writers.large, "large")
        try await until { await gate.queued == 1 }
        let small = submit(5, 1, "small")
        try await until { await gate.queued == 2 }
        await barrier.release(1)
        await barrier.release(2)
        try await first.value
        try await second.value
        try await until { await barrier.blocked(4) }
        try await until { await barrier.blocked(5) }
        let pending = await gate.queued
        precondition(pending == 0)
        await barrier.release(4)
        try await large.value
        await barrier.release(5)
        try await small.value

        // A second large job waits while the spare slot serves an unrelated
        // small file. The bypass must respect both target and size limits.
        let bigA = submit(6, MediaAssembly.Writers.large, "A")
        try await until { await barrier.blocked(6) }
        let bigB = submit(7, MediaAssembly.Writers.large, "B")
        try await until { await gate.queued == 1 }
        let sameTarget = submit(8, 1, "A")
        try await until { await gate.queued == 2 }
        let quick = submit(9, 1, "C")
        try await until { await barrier.blocked(9) }
        let blocked = await gate.queued
        precondition(blocked == 2)
        sameTarget.cancel()
        do { try await sameTarget.value; preconditionFailure("duplicate writer admitted") }
        catch is CancellationError {}
        await barrier.release(6)
        try await bigA.value
        try await until { await barrier.blocked(7) }
        await barrier.release(7)
        await barrier.release(9)
        try await bigB.value
        try await quick.value
        let remaining = await gate.queued
        precondition(remaining == 0)
    }

    private static func publishing(_ root: URL) throws {
        let manager = FileManager.default
        let still = root.appendingPathComponent("still.jpg"), movie = root.appendingPathComponent("paired.mov")
        let old = Data([1,2,3]), new = Data([4,5,6])
        let pair = MediaAssembly.Pair(still: still, movie: movie)
        try old.write(to: still)
        try old.write(to: movie)
        try pair.prepare()
        try new.write(to: pair.stagedStill)
        try Data().write(to: pair.stagedMovie)
        do { try pair.publish(); preconditionFailure("published empty movie") }
        catch {}
        pair.discard()
        precondition((try? Data(contentsOf: still)) == old && (try? Data(contentsOf: movie)) == old)

        // A kill between publishing the still and publishing the movie must
        // restore the old matched pair on the next run.
        let previous = still.appendingPathExtension("previous.jpg")
        try manager.moveItem(at: still, to: previous)
        try new.write(to: still)
        try new.write(to: pair.stagedMovie)
        try pair.prepare()
        precondition((try? Data(contentsOf: still)) == old && (try? Data(contentsOf: movie)) == old)
        try new.write(to: pair.stagedStill)
        try new.write(to: pair.stagedMovie)
        try pair.publish()
        pair.discard()
        precondition((try? Data(contentsOf: still)) == new && (try? Data(contentsOf: movie)) == new)
        precondition(!manager.fileExists(atPath: previous.path))
        try MediaAssembly.validate([still,movie], maximum: 6)
        do { try MediaAssembly.validate([still,movie], maximum: 5); preconditionFailure("aggregate") }
        catch Failure.tooLarge {}

        // Reuse exactly the same URL without a run-loop turn. A former
        // nonzero length must never authorize an empty replacement either.
        try new.write(to: pair.stagedMovie)
        let valid = try StreamOutput.length(pair.stagedMovie)
        precondition(valid == 3)
        try Data().write(to: pair.stagedMovie)
        do {
            try StreamOutput.install(pair.stagedMovie, at: movie)
            preconditionFailure("stale size allowed empty replacement")
        } catch CocoaError.fileReadCorruptFile {}
        precondition((try? Data(contentsOf: movie)) == new)
        try Data([8,9]).write(to: pair.stagedMovie)
        let replacement = try StreamOutput.length(pair.stagedMovie)
        precondition(replacement == 2)
        pair.discard()
    }

    private static func writing(_ root: URL) async throws {
        let output = root.appendingPathComponent("writer.mov")
        let limit = MediaAssembly.OutputLimit(file: output, maximum: 10)
        try limit.check { $0 == 10 && $1.standardizedFileURL.path == root.standardizedFileURL.path }
        try Data(repeating: 0, count: 4).write(to: output)
        try limit.check { remaining, _ in remaining == 6 }
        do { try limit.check { _,_ in false }; preconditionFailure("ignored low storage") }
        catch Failure.space {}
        try await limit.observe { try Task.checkCancellation() }
        let packets = MediaAssembly.PacketBudget(bytes: 1000, output: output)
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in try! packets.consume(1) }
        do { try packets.consume(1); preconditionFailure("shared packet budget overrun") }
        catch Failure.tooLarge {}

        try Data(repeating: 0, count: 11).write(to: output)
        let empty = MediaAssembly.PacketBudget(bytes: 10, output: output)
        for _ in 0..<4095 { try empty.consume(0) }
        do { try empty.consume(0); preconditionFailure("container overhead ignored") }
        catch Failure.tooLarge {}
        do {
            try await limit.observe { try await Task.sleep(for: .seconds(10)) }
            preconditionFailure("oversized writer not interrupted")
        } catch Failure.tooLarge {}
    }

    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        precondition(MediaAssembly.completeDuration(9.94, expected: 10, fps: 30))
        precondition(MediaAssembly.completeDuration(9.8, expected: 10, fps: 6))
        precondition(!MediaAssembly.completeDuration(5, expected: 10))
        precondition(!MediaAssembly.completeDuration(.infinity, expected: 10))
        precondition(!MediaAssembly.completeDuration(3, expected: .nan))
        try await scheduling(root)
        try publishing(root)
        try await writing(root)
        print("PASS: media writer throttling, cancellation, packet and container budgets, per-track durations and pair rollback")
    }
}
