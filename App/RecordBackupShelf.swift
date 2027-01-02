import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Direct children only. A file provider's document UTI is deliberately not
/// involved in this route. Names and metadata are displayed before any file
/// content is read. Reading/merging still requires a separate user action.
enum RecordBackupShelf {
    enum Failure: Error { case unavailable, tooManyEntries, fileChanged }
    struct Row: Identifiable, Sendable {
        let name: String
        let size: Int64
        let modified: Date
        var id: String { name }
    }

    struct Contents: Sendable {
        let folders: [String]
        let files: [Row]
    }
    private static func safeFolder(_ name: String, atRoot: Bool) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") &&
        !name.utf8.contains(0) && (!atRoot || !["缓存", "日志"].contains(name))
    }

    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") &&
        !name.utf8.contains(0) && (name as NSString).pathExtension.caseInsensitiveCompare("tidebackup") == .orderedSame
    }

    private static func directoryFD(_ url: URL) throws -> Int32 {
        guard url.isFileURL else { throw Failure.unavailable }
        let fd: Int32 = url.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        return fd
    }

    static func rows(in directory: URL, maximumScanned: Int = 10_000) throws -> [Row] {
        try contents(owning: directoryFD(directory), folders: false, atRoot: false, maximumScanned: maximumScanned).files
    }

    // User selects every component, starting from FileManager's sandbox Documents
    // root. No recursive search or polyfilled provider paths. An intermediate
    // symlink cannot redirect an open after a file is moved while the UI is up.
    private static func folderFD(_ root: URL, path: [String]) throws -> Int32 {
        guard path.count <= 32 else { throw Failure.unavailable }
        var fd = try directoryFD(root)
        for (i, part) in path.enumerated() {
            guard safeFolder(part, atRoot: i == 0) else { close(fd); throw Failure.unavailable }
            let child = openat(fd, part, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            close(fd)
            guard child >= 0 else { throw Failure.unavailable }
            fd = child
        }
        return fd
    }

    static func localContents(root: URL, path: [String], maximumScanned: Int = 10_000) throws -> Contents {
        try contents(owning: folderFD(root, path: path), folders: path.count < 32,
                     atRoot: path.isEmpty, maximumScanned: maximumScanned)
    }

    private static func contents(owning fd: Int32, folders: Bool, atRoot: Bool,
                                 maximumScanned: Int) throws -> Contents {
        guard let cursor = fdopendir(fd) else { close(fd); throw Failure.unavailable }
        defer { closedir(cursor) } // fdopendir owns fd
        var result = [Row](), directories = [String](), scanned = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(cursor) else {
                if errno != 0 { throw Failure.unavailable }
                break
            }
            scanned += 1
            guard scanned <= maximumScanned else { throw Failure.tooManyEntries }
            var raw = entry.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: raw)
            guard let name = withUnsafePointer(to: &raw, { p in
                p.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
            }) else { continue }
            let candidate = safeName(name)
            let folder = folders && safeFolder(name, atRoot: atRoot)
            guard candidate || folder else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = info.st_mode & mode_t(S_IFMT)
            if folder && kind == mode_t(S_IFDIR) { directories.append(name); continue }
            guard candidate && kind == mode_t(S_IFREG) && info.st_size >= 0 else { continue }
            #if canImport(Darwin)
            let mtime = info.st_mtimespec
            #else
            let mtime = info.st_mtim
            #endif
            let modified = Date(timeIntervalSince1970: Double(mtime.tv_sec) + Double(mtime.tv_nsec) * 1e-9)
            result.append(Row(name: name, size: Int64(info.st_size), modified: modified))
        }
        return Contents(folders: directories.sorted(), files: result.sorted {
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.name < $1.name
        })
    }

    /// Only used with Tide's own Documents/记录备份. Pin the directory while
    /// opening the selected regular file, independent of the Files provider.
    static func localBytes(named name: String, in directory: URL, limit: Int) throws -> Data {
        guard safeName(name) else { throw RecordImportReader.Failure.wrongType }
        return try read(name, owning: directoryFD(directory), limit: limit)
    }

    static func localBytes(named name: String, root: URL, path: [String], limit: Int) throws -> Data {
        guard safeName(name) else { throw RecordImportReader.Failure.wrongType }
        return try read(name, owning: folderFD(root, path: path), limit: limit)
    }

    private static func read(_ name: String, owning dir: Int32, limit: Int) throws -> Data {
        defer { close(dir) }
        let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.fileChanged }
        return try RecordImportReader.checkedBytes(owning: fd, limit: limit)
    }
}
