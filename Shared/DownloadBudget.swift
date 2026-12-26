import Foundation

/// Limits apply to original downloads. URLSession's scheduling hints and a
/// platform's suggested file size are deliberately not evidence of length.
enum DownloadBudget {
    static let mib: Int64 = 1 << 20
    static let maximumTransferBytes: Int64 = 128 << 30
    static let reserve: Int64 = 256 * mib
    static let maximumRecordBytes = 4 * 1024 * 1024

    enum Failure: Error, Equatable { case tooLarge, space, invalid }
    enum Kind {
        case image, movie, secondary, stream, errorBody

        func maximum(known: Bool) -> Int64 {
            switch self {
            case .image: return (known ? 512 : 256) * mib
            case .movie: return known ? maximumTransferBytes : 4096 * mib
            case .secondary: return (known ? 8192 : 1024) * mib
            case .stream: return known ? maximumTransferBytes : 1024 * mib
            case .errorBody: return mib
            }
        }
    }

    /// responseLength describes this response, trackLength the full object
    /// behind a byte range. Never count an entire track once per segment.
    struct Body {
        let kind: Kind
        var responseLength: Int64?
        var trackLength: Int64?

        func remaining(written: Int64, sibling: Int64 = 0, final: Bool = false) throws -> Int64 {
            guard written >= 0, sibling >= 0, !final || written > 0 else { throw Failure.invalid }
            if let n = responseLength, n <= 0 { throw Failure.invalid }
            if let n = trackLength, n <= 0 { throw Failure.invalid }
            let total = max(written, max(responseLength ?? 0, trackLength ?? 0))
            guard total <= kind.maximum(known: responseLength != nil || trackLength != nil),
                  sibling <= maximumTransferBytes - total else { throw Failure.tooLarge }
            if let n = trackLength, (responseLength ?? written) > n { throw Failure.invalid }
            if let n = responseLength {
                guard written <= n, !final || written == n else { throw Failure.invalid }
                return n - written
            }
            if let n = trackLength, written > n { throw Failure.invalid }
            return 0
        }
    }

    static func freeBytes(at url: URL) -> Int64? {
        guard url.isFileURL else { return nil }
        // Use currently free bytes, not "important usage" (purgeable bytes).
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let number = attrs[.systemFreeSize] as? NSNumber, number.int64Value >= 0 {
            return number.int64Value
        }
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let available = values.volumeAvailableCapacity, available >= 0 { return Int64(available) }
        #endif
        return nil
    }

    static func permitsWrite(_ bytes: Int64, at url: URL) -> Bool {
        guard bytes >= 0, bytes <= maximumTransferBytes,
              let free = freeBytes(at: url), free >= reserve else { return false }
        return bytes <= free - reserve
    }

    /// Main-actor owned by Transfers. Absolute byte offsets make duplicate
    /// callbacks and repeated system snapshots idempotent. Keep a reservation
    /// only for the portion of known responses still to arrive.
    struct Monitor {
        private struct Entry {
            let written: Int64
            let promised: Int64
        }
        private var entries = [ObjectIdentifier: Entry]()
        private(set) var reserved: Int64 = 0
        private var available: Int64 = 0
        private var sampled: TimeInterval?
        private var debited: Int64 = 0

        mutating func finish(_ id: ObjectIdentifier) {
            if let entry = entries.removeValue(forKey: id) { reserved -= entry.promised }
        }

        mutating func check(_ id: ObjectIdentifier, written: Int64, remaining: Int64,
                            now: TimeInterval, final: Bool = false, capacity: () -> Int64?) throws {
            guard written >= 0, written <= maximumTransferBytes, remaining >= 0,
                  remaining <= maximumTransferBytes - written, now.isFinite else { throw Failure.invalid }
            let previous = entries[id]
            let prior = previous?.written ?? 0
            // Ignore late system samples before they can reserve old bytes.
            if written < prior {
                if final { throw Failure.invalid }
                return
            }
            let delta = max(0, written - prior)
            let other = reserved - (previous?.promised ?? 0)
            let elapsed = sampled.map { now - $0 } ?? .infinity
            let refresh = final || elapsed >= 1 || elapsed < 0 || delta + debited >= 16 * mib
                || available - delta < other || available - delta - other < remaining
            if refresh {
                guard let free = capacity(), free >= reserve else {
                    sampled = nil
                    throw Failure.space
                }
                available = free - reserve
                sampled = now
                debited = 0
            } else {
                available -= delta
                debited += delta
            }
            guard other <= available, remaining <= available - other else { throw Failure.space }
            if final { finish(id); return }
            entries[id] = Entry(written: written, promised: remaining)
            reserved = other + remaining
        }
    }
}
