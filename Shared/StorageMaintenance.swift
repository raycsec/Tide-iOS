import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Only app-owned caches are candidates. A UUID elsewhere in the hierarchy
/// (for example inside a user download) does not confer ownership.
enum StorageMaintenance {
    static let snapshotLimit = 32 * 1024 * 1024
    static let referenceLimit = 64 * 1024
    private static let fm = FileManager.default
    static let scratchRoots = ["TideMovies", "TidePictures", "TideExports"]

    struct Stamp: Equatable {
        let modified: Date
        let bytes: Int64
        let fileNumber: UInt64?

        init?(_ url: URL, type: FileAttributeType = .typeRegular) {
            guard url.isFileURL, let attributes = try? fm.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == type,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber, size.int64Value >= 0 else { return nil }
            self.modified = modified
            bytes = size.int64Value
            fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }

    static func directory(_ url: URL) -> Bool {
        url.isFileURL && (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    static func ensureDirectory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        guard directory(url) else { throw CocoaError(.fileWriteNoPermission) }
    }

    static func read(_ url: URL, limit: Int) -> Data? {
        guard directory(url.deletingLastPathComponent()),
              let before = Stamp(url), before.bytes > 0, before.bytes <= limit,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count == before.bytes, Stamp(url) == before else { return nil }
        return data
    }

    static func digest(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Do not remove a replacement written after a maintenance scan.
    @discardableResult
    static func remove(_ url: URL, ifUnchanged stamp: Stamp) -> Bool {
        guard directory(url.deletingLastPathComponent()), Stamp(url) == stamp else { return false }
        do { try fm.removeItem(at: url); return true } catch { return false }
    }

    static func trimThumbnails(in root: URL, all: Bool, now: Date = Date(),
                               maxBytes: Int64 = 48 * 1024 * 1024, maxCount: Int = 1_024) {
        guard directory(root),
              let dirs = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                       options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        var candidates = [(URL, Stamp, Int64)]()
        for case let folder as URL in dirs {
            if Task.isCancelled { return }
            guard UUID(uuidString: folder.lastPathComponent) != nil, directory(folder) else { continue }
            let file = folder.appendingPathComponent("thumbnail.png")
            guard let stamp = Stamp(file) else { continue }
            let age = now.timeIntervalSince(stamp.modified)
            if all || stamp.bytes == 0 || stamp.bytes > maxBytes || age > 14 * 86400 || age < -86400 {
                remove(file, ifUnchanged: stamp)
                continue
            }
            let allocated = (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
            candidates.append((file, stamp, max(stamp.bytes, Int64(allocated))))
        }
        var remaining = maxBytes, count = 0
        for (file, stamp, size) in candidates.sorted(by: { $0.1.modified > $1.1.modified }) {
            if Task.isCancelled { return }
            if count < maxCount && size <= remaining {
                count += 1
                remaining -= size
            } else { remove(file, ifUnchanged: stamp) }
        }
    }

    /// This pass must be supplied with a successfully decoded history index.
    /// The index and the candidate are checked again immediately before unlink.
    static func trimSnapshots(in folder: URL, keeping names: Set<String>, now: Date = Date(),
                              lock: NSLock? = nil, indexIsCurrent: () -> Bool) {
        guard directory(folder),
              let files = fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                                        options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        for case let file as URL in files {
            if Task.isCancelled { return }
            guard file.pathExtension == "json", !names.contains(file.lastPathComponent),
                  digest(file.deletingPathExtension().lastPathComponent),
                  let stamp = Stamp(file), now.timeIntervalSince(stamp.modified) > 86400 else { continue }
            // Readers and writers can run during enumeration. Fence only the
            // final index comparison and unlink against local index changes.
            lock?.lock()
            defer { lock?.unlock() }
            guard indexIsCurrent() else { return }
            remove(file, ifUnchanged: stamp)
        }
    }

    /// Movie and image players reserve their unique working directory before
    /// creating it. Once unreserved there is no reusable content in these dirs.
    static func trimScratch(in root: URL, active: (URL) -> Bool) {
        guard scratchRoots.contains(root.lastPathComponent),
              directory(root), let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return }
        for child in children {
            if Task.isCancelled { return }
            guard UUID(uuidString: child.lastPathComponent) != nil, !active(child), directory(child) else { continue }
            // A second process may still own the folder even when it isn't
            // registered by the local preview player or share sheet.
            guard let lease = try? ExportLease(child, create: false) else { continue }
            lease.discard()
        }
    }

    /// A preview or export can outlive the originating view. Kernel locks
    /// on the private staging directory expire automatically on a crash.
    final class ExportLease: @unchecked Sendable {
        private static let lock = NSLock()
        private static var held = Set<String>()
        private let folder: URL
        private let key: String
        private var released = true
        #if canImport(Darwin)
        private var descriptor: Int32 = -1
        #endif

        init(_ folder: URL, create: Bool = true) throws {
            self.folder = folder
            key = folder.standardizedFileURL.path
            let root = folder.deletingLastPathComponent()
            guard scratchRoots.contains(root.lastPathComponent), UUID(uuidString: folder.lastPathComponent) != nil
            else { throw CocoaError(.fileWriteInvalidFileName) }
            try Self.lock.withLock {
                guard !Self.held.contains(key) else { throw CocoaError(.fileWriteFileExists) }
                if create {
                    try ensureDirectory(root)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                }
                guard directory(root), directory(folder) else { throw CocoaError(.fileWriteNoPermission) }
                #if canImport(Darwin)
                let path = folder.appendingPathComponent(".lease").path
                descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK, mode_t(0o600))
                guard descriptor >= 0 else {
                    // Never recursively remove a directory which another
                    // process claimed. rmdir succeeds only while still empty.
                    if create { _ = rmdir(folder.path) }
                    throw CocoaError(.fileWriteNoPermission)
                }
                #endif
                Self.held.insert(key)
                released = false
            }
        }

        static func active(_ folder: URL) -> Bool {
            lock.withLock { held.contains(folder.standardizedFileURL.path) }
        }

        func discard() {
            let shouldRemove = Self.lock.withLock {
                if released { return false }
                released = true
                return true
            }
            guard shouldRemove else { return }
            if directory(folder.deletingLastPathComponent()), directory(folder) {
                try? fm.removeItem(at: folder)
            }
            #if canImport(Darwin)
            if descriptor >= 0 { close(descriptor) }
            #endif
            Self.lock.withLock { _ = Self.held.remove(key) }
        }

        deinit { discard() }
    }
}
