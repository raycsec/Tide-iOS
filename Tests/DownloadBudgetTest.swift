import Foundation

@main
enum DownloadBudgetTest {
    typealias Limit = DownloadBudget
    typealias Body = Limit.Body

    static func rejects<T>(_ expected: Limit.Failure, _ check: () throws -> T) {
        do {
            _ = try check()
            preconditionFailure("Expected \(expected)")
        } catch {
            precondition(error as? Limit.Failure == expected, "Unexpected \(error)")
        }
    }

    static func main() throws {
        let maximum = Limit.maximumTransferBytes
        for kind in [Limit.Kind.image, .movie, .secondary, .stream, .errorBody] {
            let cap = kind.maximum(known: false)
            let body = Body(kind: kind)
            let allowed = try body.remaining(written: cap, final: true)
            precondition(allowed == 0)
            rejects(.tooLarge) { try body.remaining(written: cap + 1) }
            rejects(.tooLarge) { try body.remaining(written: .max) }
            rejects(.invalid) { try body.remaining(written: -1) }
            rejects(.invalid) { try body.remaining(written: 0, final: true) }
            let largest = kind.maximum(known: true)
            rejects(.tooLarge) { try Body(kind: kind, responseLength: largest + 1).remaining(written: 1) }
            let fixed = Body(kind: kind, responseLength: largest)
            let remaining = try fixed.remaining(written: 1)
            precondition(remaining == largest - 1)
            rejects(.invalid) { try fixed.remaining(written: largest - 1, final: true) }
        }
        rejects(.invalid) { try Body(kind: .movie, responseLength: 7).remaining(written: 8) }
        rejects(.invalid) { try Body(kind: .movie, responseLength: 0).remaining(written: 1) }
        rejects(.invalid) { try Body(kind: .movie, responseLength: 66, trackLength: 42).remaining(written: 1) }
        rejects(.tooLarge) { try Body(kind: .movie, responseLength: 2, trackLength: .max).remaining(written: 1) }
        let piece = Body(kind: .movie, responseLength: 16, trackLength: maximum - 32)
        let other = try piece.remaining(written: 4, sibling: 32)
        precondition(other == 12)
        rejects(.tooLarge) { try piece.remaining(written: 16, sibling: 33) }
        rejects(.tooLarge) { try piece.remaining(written: 1, sibling: .max) }

        let owner = NSObject(), partner = NSObject()
        let a = ObjectIdentifier(owner), b = ObjectIdentifier(partner)
        var meter = Limit.Monitor()
        var probes = 0
        var free = Limit.reserve + 1000
        func sample() -> Int64? { probes += 1; return free }
        try meter.check(a, written: 100, remaining: 700, now: 1, capacity: sample)
        for _ in 0..<10_000 {
            try meter.check(a, written: 100, remaining: 700, now: 1, capacity: sample)
        }
        precondition(probes == 1 && meter.reserved == 700)
        rejects(.space) { try meter.check(b, written: 1, remaining: 301, now: 1.2, capacity: sample) }
        precondition(meter.reserved == 700)
        try meter.check(b, written: 1, remaining: 299, now: 1.25, capacity: sample)
        try meter.check(a, written: 110, remaining: 690, now: 1.3, capacity: sample)
        precondition(meter.reserved == 989)
        try meter.check(a, written: 1, remaining: 799, now: 1.4) { nil }
        precondition(meter.reserved == 989)
        rejects(.invalid) { try meter.check(a, written: 109, remaining: 0, now: 1.4, final: true, capacity: sample) }
        meter.finish(b)
        meter.finish(b)
        precondition(meter.reserved == 690)
        free = Limit.reserve - 1
        rejects(.space) { try meter.check(a, written: 800, remaining: 0, now: 1.4, final: true, capacity: sample) }
        rejects(.space) { try meter.check(b, written: 0, remaining: 0, now: 1.5) { nil } }
        free = Limit.reserve
        try meter.check(a, written: 800, remaining: 0, now: 2, final: true, capacity: sample)
        precondition(meter.reserved == 0)
        rejects(.invalid) { try meter.check(a, written: .max, remaining: .max, now: 2, capacity: sample) }
        free = Limit.reserve + maximum
        try meter.check(a, written: 1, remaining: 0, now: 3.1, capacity: sample)
        free = 0
        rejects(.space) { try meter.check(a, written: 17 * Limit.mib, remaining: 0, now: 3.2, capacity: sample) }
        meter.finish(a)
        let temp = FileManager.default.temporaryDirectory
        precondition(Limit.freeBytes(at: temp) != nil)
        precondition(!Limit.permitsWrite(.max, at: temp))
        precondition(!Limit.permitsWrite(-1, at: temp))
        print("PASS: track and response limits, unknown lengths, truncation, overflow, concurrent reservations, 10000 duplicate progress samples, low storage and cancellation")
    }
}
