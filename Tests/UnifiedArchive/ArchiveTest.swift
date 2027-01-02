import Foundation
import CryptoKit
@main enum ArchiveTest {
    static func rejects(_ fn: () throws -> Void) {
        do { try fn(); fatalError("malformed archive accepted") } catch {}
    }
    static func digest(_ b: Data) -> Data { Data(SHA256.hash(data: b)) }
    static func resignChecksum(_ b: Data) -> Data { b + digest(b) } // damage-test checksum, not a signature
    static func main() throws {
        typealias A = RecordArchive
        let id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let row = A.Download(Transfer(id: id))
        let work = A.Work(HistoryItem(Post(source: URL(string: "https://example.org/item")!, site: .web, title: "fixture")), favorite: true)
        var writer = A.Writer()
        try writer.append(.history(work)); try writer.append(.download(row))
        let legacy = try writer.finish()
        let same = try RecordArchiveWire.finish(legacy, rowCount: 2, blob: nil)
        precondition(same == legacy && legacy.starts(with: Data("Tide-Records/1\n".utf8)))
        let old = try A.Verified(legacy)
        precondition(old.totals.history == 1 && old.totals.favorites == 1 && old.totals.downloads == 1 && old.totals.cookies == 0)
        precondition(old.cookieContext == nil && old.cookies == nil)
        precondition(!String(decoding: legacy, as: UTF8.self).contains("private-fixture"))
        // Synthetic opaque framing only; AEAD is exercised in RecordCookieBackupTest.
        let blob = RecordCookieBackup.Blob(version: 1, count: 1, sealed: Data(repeating: 19, count: 39))
        let signed = try RecordArchiveWire.finish(legacy, rowCount: 2, blob: blob)
        let current = try A.Verified(signed)
        precondition(current.totals.count == 2 && current.totals.cookies == 1 && current.cookies == blob)
        precondition(current.cookieContext == legacy.suffix(32))
        var rows = [String]()
        try current.visit {
            switch $0 {
            case .history(let value): rows.append(value.title)
            case .download(let item): precondition(item.id == id); rows.append(item.title)
            }
        }
        precondition(rows == ["fixture", "synthetic download"])
        for offset in [0, 4, 16, signed.count - 37, signed.count - 33, signed.count - 1] {
            var corrupted = signed; corrupted[offset] ^= 1
            rejects { _ = try A.Verified(corrupted) }
        }
        // Even after recomputing the public checksum, all framing limits apply.
        for n: UInt32 in [0, 1, UInt32(RecordArchiveWire.envelopeLimit + 1), UInt32.max] {
            var body = Data(signed.dropLast(36)), size = n.bigEndian
            withUnsafeBytes(of: &size) { body.append(contentsOf: $0) }
            rejects { _ = try A.Verified(resignChecksum(body)) }
        }
        for n in 0...48 { rejects { _ = try A.Verified(Data(repeating: 0, count: n)) } }
        var emptyWriter = A.Writer()
        rejects { _ = try emptyWriter.finish() }
        let empty = try emptyWriter.finish(allowEmpty: true)
        rejects { _ = try A.Verified(empty) }
        rejects { _ = try RecordArchiveWire.finish(empty, rowCount: 0, blob: nil) }
        let prefsOnly = try A.Verified(RecordArchiveWire.finish(empty, rowCount: 0, blob: blob))
        precondition(prefsOnly.totals.count == 0 && prefsOnly.totals.cookies == 1)
        var duplicateWriter = A.Writer()
        try duplicateWriter.append(.download(row)); try duplicateWriter.append(.download(row))
        let duplicate = try duplicateWriter.finish()
        rejects { _ = try A.Verified(duplicate) }
        rejects { _ = try A.Verified(RecordArchiveWire.finish(duplicate, rowCount: 2, blob: blob)) }
        // No trap for nonzero startIndex slices or a missing frame body.
        var padded = Data([1, 2]); padded.append(signed)
        let sliced = try A.Verified(padded.dropFirst(2))
        precondition(sliced.cookieContext == current.cookieContext)
        rejects { _ = try A.Verified(resignChecksum(RecordArchiveWire.v1 + Data([0, 0, 0, 16]))) }
        print("PASS v1/v2 immutable round trip, real record projection, UUID/URL fields, source binding, cookie-only, duplicate/length/damage/offset controls")
    }
}
