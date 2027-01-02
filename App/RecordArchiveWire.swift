import Foundation
import CryptoKit

/// V1: header | record frames | SHA256. V2 keeps precisely the same frames
/// and appends a bounded authenticated local cookie envelope before the checksum:
/// header2 | record frames | JSON envelope | envelope length (UInt32 BE) | SHA256.
/// The portable records still belong to their owner if the device key is gone.
enum RecordArchiveWire {
    static let v1 = Data("Tide-Records/1\n".utf8)
    private static let v2 = Data("Tide-Records/2\n".utf8)
    static let digestSize = 32
    static let envelopeLimit = 128 * 1024
    struct Layout {
        let frames: Range<Data.Index>
        let blob: RecordCookieBackup.Blob?
        let context: Data?
    }

    static func inspect(_ bytes: Data) throws -> Layout {
        let start = bytes.startIndex, end = bytes.endIndex - digestSize
        guard bytes.count <= RecordArchive.limit else { throw RecordArchive.Failure.tooLarge }
        let legacy = bytes.starts(with: v1)
        guard bytes.count >= v1.count + digestSize, legacy || bytes.starts(with: v2),
              SHA256.hash(data: bytes[start..<end]).elementsEqual(bytes[end...]) else {
            throw RecordArchive.Failure.invalid
        }
        if legacy {
            return Layout(frames: (start + v1.count)..<end, blob: nil, context: nil)
        }
        guard end - start >= v2.count + 4 else { throw RecordArchive.Failure.invalid }
        let n = bytes[(end - 4)..<end].reduce(0) { ($0 << 8) | Int($1) }
        guard (1...envelopeLimit).contains(n), n <= end - start - v2.count - 4 else {
            throw RecordArchive.Failure.invalid
        }
        let first = end - 4 - n, frames = (start + v2.count)..<first
        let blob = try JSONDecoder().decode(RecordCookieBackup.Blob.self, from: bytes[first..<(end - 4)])
        try blob.validate()
        var sha = SHA256()
        sha.update(data: v1)
        sha.update(data: bytes[frames])
        return Layout(frames: frames, blob: blob, context: Data(sha.finalize()))
    }

    // The caller supplies the V1 buffer just built by Writer, never raw input.
    // If there are no eligible cookies, retain V1 byte for byte for older apps.
    static func finish(_ records: Data, rowCount: Int, blob: RecordCookieBackup.Blob?) throws -> Data {
        guard let blob else {
            guard rowCount > 0 else { throw RecordArchive.Failure.empty }
            return records
        }
        guard records.starts(with: v1), records.count >= v1.count + digestSize else { throw RecordArchive.Failure.invalid }
        try blob.validate()
        let metadata = try JSONEncoder().encode(blob)
        guard !metadata.isEmpty, metadata.count <= envelopeLimit,
              records.count <= RecordArchive.limit - 4 - metadata.count else { throw RecordArchive.Failure.tooLarge }
        var output = Data(capacity: records.count + metadata.count + 4)
        output.append(v2)
        output.append(records.dropFirst(v1.count).dropLast(digestSize))
        output.append(metadata)
        var size = UInt32(metadata.count).bigEndian
        withUnsafeBytes(of: &size) { output.append(contentsOf: $0) }
        let digest = SHA256.hash(data: output)
        output.append(contentsOf: digest)
        return output
    }
}
