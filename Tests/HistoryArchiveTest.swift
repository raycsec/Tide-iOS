import Foundation
#if canImport(Compression) && canImport(CryptoKit)
import CryptoKit
#endif

@main enum HistoryArchiveTest {
    private static let maximum = 32 * 1024 * 1024

    private static func document(_ count: Int) -> Data {
        var output = Data(#"{"p":""#.utf8)
        output.append(Data(repeating: 0x61, count: count - 8))
        output.append(contentsOf: "\"}".utf8)
        precondition(output.count == count)
        return output
    }

    private static func legacy() {
        for data in [Data("{}".utf8), Data("\n {\"作品\":\"山间日落\"}".utf8),
                     document(8 * 1024 - 1)] {
            precondition(HistoryArchive.store(data) == data)
            precondition(HistoryArchive.load(data) == data)
        }
        precondition(HistoryArchive.load(Data()) == nil)
        let oversized = Data(repeating: 0x61, count: maximum + 1)
        precondition(HistoryArchive.store(oversized) == oversized)
        precondition(HistoryArchive.load(oversized) == nil)
        print("PASS history legacy JSON, small snapshots, empty and oversized inputs")
    }

    private static func roundTrip(_ size: Int) {
        let original = document(size)
        let packed = HistoryArchive.store(original)
        #if canImport(Compression) && canImport(CryptoKit)
        precondition(packed.count <= size * 7 / 8)
        #else
        precondition(packed == original)
        #endif
        precondition(HistoryArchive.load(packed) == original)
        print("PASS history round trip \(size) -> \(packed.count) bytes")
    }

    #if canImport(Compression) && canImport(CryptoKit)
    /// Valid checksums let these cases exercise the decoder's own bounds.
    private static func frame(_ source: Data, length: UInt32, payload: Data) -> Data {
        var value = Data(source.prefix(8))
        withUnsafeBytes(of: length.bigEndian) { value.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { value.append(contentsOf: $0) }
        value.append(payload)
        let checksum = SHA256.hash(data: value)
        value.append(contentsOf: checksum)
        return value
    }

    private static func corruption() {
        let text = String(repeating: "拾流 · 下载记录 🏞️ ", count: 3_000)
        let json = try! JSONEncoder().encode(["title": text])
        let archive = HistoryArchive.store(json)
        precondition(archive.count < json.count && HistoryArchive.load(archive) == json)
        // A Data slice may have a non-zero and unaligned start index.
        var wrapped = Data([0x41])
        wrapped.append(archive)
        precondition(HistoryArchive.load(wrapped.dropFirst()) == json)
        for i in Array(0..<17) + [archive.count / 2, archive.count - 33, archive.count - 1] {
            var changed = archive
            changed[i] ^= 1
            precondition(HistoryArchive.load(changed) == nil)
        }
        for cut in [1, 7, 8, 16, 47, 48, archive.count - 1] {
            precondition(HistoryArchive.load(archive.prefix(cut)) == nil)
        }
        let payload = Data(archive.dropFirst(16).dropLast(32))
        let n = UInt32(json.count)
        for length in [0, 1, n - 1, n + 1, UInt32(maximum + 1), UInt32.max] {
            precondition(HistoryArchive.load(frame(archive, length: length, payload: payload)) == nil)
        }
        let trailing = payload + Data([0x01])
        precondition(HistoryArchive.load(frame(archive, length: n, payload: trailing)) == nil)
        precondition(HistoryArchive.load(frame(archive, length: n, payload: payload.dropLast())) == nil)
        let marker = Data("bvx$".utf8)
        for invalid in [payload + marker, payload + marker + marker, payload + payload,
                        payload + Data([0x01, 0x02, 0x03]) + marker] {
            precondition(HistoryArchive.load(frame(archive, length: n, payload: invalid)) == nil)
        }
        precondition(HistoryArchive.load(frame(archive, length: n * 2, payload: payload + payload)) == nil)
        // The bytes "bvx$" inside a raw block are data, not a terminator.
        let raw = Data("bvx-".utf8) + Data([4, 0, 0, 0]) + marker
        let mixed = frame(archive, length: n + 4, payload: payload.dropLast(4) + raw + marker)
        precondition(HistoryArchive.load(mixed) == json + marker)
        print("PASS history corruption, exact lengths, truncation, extra bytes and concatenated streams")
    }

    private static func poorSavings() {
        var state: UInt64 = 17
        var noisy = Data(repeating: 0x41, count: 64 * 1024)
        for i in 8..<noisy.count {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            noisy[i] = UInt8(truncatingIfNeeded: state >> 40)
        }
        precondition(HistoryArchive.store(noisy) == noisy)
        print("PASS history storage skips low savings")
    }
    #endif

    static func main() {
        legacy()
        roundTrip(8 * 1024)
        roundTrip(256 * 1024)
        roundTrip(maximum)
        #if canImport(Compression) && canImport(CryptoKit)
        corruption()
        poorSavings()
        #else
        print("PASS history plain-data fallback without Apple's compression APIs")
        #endif
    }
}
