import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum RecordImportReader {
    enum Failure: Error { case wrongType, invalid, tooLarge }
    static func accepts(_ picked: URL) -> Bool {
        picked.isFileURL && !picked.hasDirectoryPath &&
        picked.pathExtension.caseInsensitiveCompare("tidebackup") == .orderedSame
    }

    // Called inside NSFileCoordinator on the URL supplied by the provider;
    // this staging URL is not required to retain the original extension.
    // Use the open descriptor rather than optional provider timestamps.
    static func bytes(at file: URL, limit: Int) throws -> Data {
        guard file.isFileURL, limit > 0, limit < Int.max else { throw Failure.invalid }
        let fd: Int32 = file.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        return try checkedBytes(owning: fd, limit: limit)
    }

    static func checkedBytes(owning fd: Int32, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard limit > 0, limit < Int.max else { throw Failure.invalid }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size >= 0 else { throw Failure.invalid }
        guard UInt64(info.st_size) <= UInt64(limit) else { throw Failure.tooLarge }
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), 256 * 1024))
        while true {
            try Task.checkCancellation()
            let request = min(256 * 1024, limit - data.count + 1)
            guard let next = try handle.read(upToCount: request), !next.isEmpty else { break }
            guard next.count <= limit - data.count else { throw Failure.tooLarge }
            data.append(next)
        }
        var end = stat()
        guard fstat(fd, &end) == 0, end.st_size == info.st_size,
              data.count == Int(end.st_size), !data.isEmpty else { throw Failure.invalid }
        return data
    }
}
