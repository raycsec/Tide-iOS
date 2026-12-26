import Foundation
#if canImport(Compression) && canImport(CryptoKit)
import Compression
import CryptoKit
#endif

/// Only per-work details are archived. SQLite keeps the searchable index.
/// v1: 8-byte magic/version, two big-endian UInt32 lengths, LZFSE bytes,
/// then SHA-256 of the header and payload. The digest detects storage damage.
enum HistoryArchive {
    private static let limit = 32 * 1024 * 1024
    private static let minimum = 8 * 1024
    private static let magic: [UInt8] = [0x89, 0, 0x54, 0x49, 0x44, 0x45, 0x48, 1]
    private static let header = 16
    private static let digest = 32

    /// Encoding is optional. Callers must still enforce the snapshot size
    /// limit before writing. An oversized input cannot shrink past that check.
    static func store(_ json: Data) -> Data {
        #if canImport(Compression) && canImport(CryptoKit)
        guard json.count >= minimum, json.count <= limit else { return json }
        // Reserve the whole header and checksum inside a 7/8 size budget.
        let capacity = json.count * 7 / 8
        var archive = Data(count: capacity)
        let written = archive.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) -> Int in
            json.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
                guard let dst = target.bindMemory(to: UInt8.self).baseAddress,
                      let src = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                let n = compression_encode_buffer(dst + header, capacity - header - digest,
                                                  src, source.count, nil, COMPRESSION_LZFSE)
                guard n > 0, n <= capacity - header - digest else { return 0 }
                // Publish only formats this reader understands.
                let block = UnsafeRawBufferPointer(start: dst + header, count: n)
                guard exactFrame(block, decoded: source.count) else { return 0 }
                target.copyBytes(from: magic)
                target.storeBytes(of: UInt32(source.count).bigEndian, toByteOffset: 8, as: UInt32.self)
                target.storeBytes(of: UInt32(n).bigEndian, toByteOffset: 12, as: UInt32.self)
                return n
            }
        }
        guard written > 0 else { return json }
        let end = header + written
        let check = SHA256.hash(data: archive.prefix(end))
        archive.replaceSubrange(end..<(end + digest), with: Data(check))
        archive.count = end + digest
        return archive
        #else
        return json
        #endif
    }

    static func load(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= limit else { return nil }
        // Existing snapshots were UTF-8 JSON objects. Keep the ordinary path
        // allocation-free and don't pass damaged binary headers to JSONDecoder.
        if !data.starts(with: magic) {
            guard data.first != magic[0], !data.prefix(8).contains(0) else { return nil }
            return data
        }
        #if canImport(Compression) && canImport(CryptoKit)
        guard data.count > header + digest else { return nil }
        let bounds = data.withUnsafeBytes { bytes in
            (UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
             UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
        }
        let payload = data.count - header - digest
        guard let length = Int(exactly: bounds.0), length >= minimum, length <= limit,
              data.count <= length * 7 / 8, bounds.1 == UInt32(payload),
              SHA256.hash(data: data.dropLast(digest)).elementsEqual(data.suffix(digest)) else { return nil }
        let validFrame = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            exactFrame(UnsafeRawBufferPointer(rebasing: bytes[header..<(header + payload)]), decoded: length)
        }
        guard validFrame else { return nil }
        var output = Data(count: length)
        let valid = output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Bool in
                guard let dst = target.bindMemory(to: UInt8.self).baseAddress,
                      let src = source.bindMemory(to: UInt8.self).baseAddress else { return false }
                return unpack(src + header, payload, into: dst, length: length)
            }
        }
        return valid ? output : nil
        #else
        return nil
        #endif
    }

    #if canImport(Compression) && canImport(CryptoKit)
    /// A system decoder can buffer bytes past the first end marker. Walk only
    /// the LZFSE block headers, never compressed literals, before allocating.
    /// Layout: https://github.com/lzfse/lzfse/blob/master/src/lzfse_internal.h
    private static func exactFrame(_ bytes: UnsafeRawBufferPointer, decoded: Int) -> Bool {
        var offset = 0, left = decoded
        func word(_ index: Int) -> Int {
            Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + index, as: UInt32.self)))
        }
        while bytes.count - offset >= 4 {
            let remaining = bytes.count - offset
            let tag = word(0)
            if tag == 0x24787662 { return remaining == 4 && left == 0 } // bvx$
            guard remaining >= 8 else { return false }
            let raw = word(4)
            guard raw <= left else { return false }
            let size: Int
            switch tag {
            case 0x2d787662: // bvx-: stored bytes
                size = 8 + raw
            case 0x6e787662: // bvxn: LZVN
                guard remaining >= 12 else { return false }
                size = 12 + word(8)
            case 0x31787662: // bvx1: fixed frequency tables, aligned to 4 bytes
                guard remaining >= 772, word(8) == word(20) + word(24) else { return false }
                size = 772 + word(8)
            case 0x32787662: // bvx2: packed header and two 20-bit stream lengths
                guard remaining >= 32 else { return false }
                let prefix = word(24)
                guard (32...752).contains(prefix) else { return false }
                let literals = (word(10) >> 4) & 0xfffff
                let matches = word(21) & 0xfffff
                size = prefix + literals + matches
            default:
                return false
            }
            guard size <= remaining else { return false }
            left -= raw
            offset += size
        }
        return false
    }

    /// A full destination alone does not prove that a stream ended. Require
    /// both exact byte counts and an end marker. A stack byte lets the decoder
    /// consume the final marker without growing the destination allocation.
    private static func unpack(_ source: UnsafePointer<UInt8>, _ size: Int,
                               into target: UnsafeMutablePointer<UInt8>, length: Int) -> Bool {
        var stream = compression_stream(dst_ptr: target, dst_size: length, src_ptr: source,
                                        src_size: size, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE)
                == COMPRESSION_STATUS_OK else { return false }
        defer { _ = compression_stream_destroy(&stream) }
        stream.src_ptr = source
        stream.src_size = size
        stream.dst_ptr = target
        stream.dst_size = length
        let final = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
        while true {
            let input = stream.src_size, output = stream.dst_size
            let status = compression_stream_process(&stream, final)
            if status == COMPRESSION_STATUS_END {
                return stream.src_size == 0 && stream.dst_size == 0
            }
            guard status == COMPRESSION_STATUS_OK,
                  stream.src_size < input || stream.dst_size < output else { return false }
            if stream.dst_size == 0 {
                var extra: UInt8 = 0
                return withUnsafeMutablePointer(to: &extra) { byte in
                    defer { stream.dst_ptr = target }
                    stream.dst_ptr = byte
                    stream.dst_size = 1
                    return compression_stream_process(&stream, final) == COMPRESSION_STATUS_END
                        && stream.src_size == 0 && stream.dst_size == 1
                }
            }
        }
    }
    #endif
}
