import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Only app-owned caches are candidates. A UUID elsewhere in the hierarchy
/// (for example inside a user download) does not confer ownership.
enum StorageMaintenance {
    static let snapshotLimit = 32 * 1024 * 1024
    static let referenceLimit = 64 * 1024
    private static var fm: FileManager { .default }
    static let queuedRecords = ".queued-records"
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

    /// Only disposable previews may spend this much of the space left after
    /// reserving the download floor and the bytes already promised to transfers.
    struct ThumbnailBudget: Sendable {
        private static let mib: Int64 = 1 << 20
        let bytes: Int64
        let count: Int
        let writable: Bool

        init(available: Int64?, reserve: Int64, promised: Int64) {
            guard let available, available >= 0, reserve >= 0, promised >= 0 else {
                // A failed capacity query is not evidence of an empty disk.
                bytes = 48 * Self.mib
                count = 1_024
                writable = false
                return
            }
            let room = max(0, max(0, available - reserve) - promised)
            // Leave a gap before resuming new writes after emergency eviction.
            writable = room >= 96 * Self.mib
            bytes = room < 64 * Self.mib ? 0 : min(48 * Self.mib, room / 32)
            count = Int(bytes / (48 * 1024))
        }
    }

    enum Thumbnail: String, CaseIterable, Sendable {
        case jpeg = "thumbnail.jpg", png = "thumbnail.png"
        static let limit = 1 << 20
        var alternate: Self { self == .jpeg ? .png : .jpeg }
    }

    /// A poster may outlive a retry of the same transfer. Only consult it
    /// while the local movie is readable and no newer than the poster.
    static func thumbnailSource(_ movies: [URL]) -> (URL, Stamp)? {
        for movie in movies {
            let folder = movie.deletingLastPathComponent()
            guard let stamp = Stamp(movie), stamp.bytes > 0,
                  directory(folder), directory(folder.deletingLastPathComponent()),
                  fm.isReadableFile(atPath: movie.path) else { continue }
            return (movie, stamp)
        }
        return nil
    }

    static func thumbnailCandidates(for movie: URL, stamp: Stamp) -> [URL] {
        let folder = movie.deletingLastPathComponent()
        var files = [(URL, Date)]()
        for type in Thumbnail.allCases {
            let file = folder.appendingPathComponent(type.rawValue)
            guard let version = Stamp(file), version.bytes > 0, version.bytes <= Thumbnail.limit,
                  version.modified >= stamp.modified else { continue }
            files.append((file, version.modified))
        }
        return files.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Publish before retiring the other format. A replacement written by a
    /// concurrent worker must survive the cleanup of the previously seen file.
    static func writeThumbnail(_ data: Data, as type: Thumbnail, for movie: URL, stamp: Stamp) -> Bool {
        let folder = movie.deletingLastPathComponent()
        guard !Task.isCancelled, !data.isEmpty, data.count <= Thumbnail.limit, stamp.bytes > 0,
              Thumbnail(rawValue: movie.lastPathComponent) == nil,
              UUID(uuidString: folder.lastPathComponent) != nil, directory(folder),
              directory(folder.deletingLastPathComponent()), Stamp(movie) == stamp else { return false }
        let destination = folder.appendingPathComponent(type.rawValue)
        let other = folder.appendingPathComponent(type.alternate.rawValue)
        let previous = Stamp(other)
        guard !fm.fileExists(atPath: destination.path) || Stamp(destination) != nil else { return false }
        do {
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
        } catch { return false }
        guard Stamp(movie) == stamp, Stamp(destination)?.bytes == Int64(data.count) else { return false }
        if let previous { remove(other, ifUnchanged: previous) }
        return true
    }

    static func trimThumbnails(in root: URL, all: Bool, now: Date = Date(),
                               maxBytes: Int64 = 48 * 1024 * 1024, maxCount: Int = 1_024,
                               keeping protected: Set<UUID> = []) {
        guard directory(root),
              maxBytes >= 0, maxCount >= 0,
              let dirs = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                       options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        var candidates = [(URL, Stamp, Int64)]()
        var remaining = maxBytes
        var overBytes = false, overCount = false
        let countTarget = maxCount - maxCount / 4
        for case let folder as URL in dirs {
            if Task.isCancelled { return }
            guard let id = UUID(uuidString: folder.lastPathComponent), !protected.contains(id),
                  directory(folder) else { continue }
            for type in Thumbnail.allCases {
                let file = folder.appendingPathComponent(type.rawValue)
                guard let stamp = Stamp(file) else { continue }
                let age = now.timeIntervalSince(stamp.modified)
                if all || maxCount == 0 || stamp.bytes == 0 || stamp.bytes > min(maxBytes, Int64(Thumbnail.limit)) ||
                    age > 14 * 86400 || age < -86400 {
                    remove(file, ifUnchanged: stamp)
                    continue
                }
                let allocated = (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
                let cost = max(stamp.bytes, Int64(allocated))
                if cost > remaining { overBytes = true } else { remaining -= cost }
                candidates.append((file, stamp, cost))
                // Bound the sort buffer even when recovering a legacy cache with
                // many more files than the current limit. Keep the newest entries.
                if candidates.count > maxCount, candidates.count - maxCount >= max(maxCount, 128) {
                    overCount = true
                    candidates.sort { $0.1.modified > $1.1.modified }
                    for (old, version, _) in candidates.dropFirst(countTarget) {
                        if Task.isCancelled { return }
                        remove(old, ifUnchanged: version)
                    }
                    candidates.removeLast(candidates.count - countTarget)
                }
            }
        }
        overCount = overCount || candidates.count > maxCount
        guard overBytes || overCount else { return }
        remaining = overBytes ? maxBytes - maxBytes / 4 : maxBytes
        let limit = overCount ? countTarget : maxCount
        candidates.sort { $0.1.modified > $1.1.modified }
        var count = 0
        for (file, stamp, size) in candidates {
            if Task.isCancelled { return }
            if count < limit && size <= remaining {
                count += 1
                remaining -= size
            } else { remove(file, ifUnchanged: stamp) }
        }
    }

    /// Reap abandoned work files only for completed transfers whose final
    /// assets are still present. A paused or failed row is never supplied.
    static func trimCompleted(_ folder: URL, outputs: [URL], generation: UUID,
                              finishedPhase: String, now: Date = Date()) {
        struct Checkpoint: Decodable { let id: UUID; let generation: UUID; let phase: String }
        guard let id = UUID(uuidString: folder.lastPathComponent),
              directory(folder), !outputs.isEmpty,
              let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        func generated(_ name: String, prefix: String, suffix: String) -> Bool {
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
            let ext = name.dropFirst(prefix.count).dropLast(suffix.count).utf8
            return (1...12).contains(ext.count) && ext.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
        }
        let candidates = names.filter { name in
            if name == "assembled.tmp" || name == "merged.mov.building.mov" || name == "paired.mov.building.mov" { return true }
            if generated(name, prefix: "paired.", suffix: ".building.jpg") ||
                generated(name, prefix: "paired.", suffix: ".previous.jpg") { return true }
            guard name.hasSuffix(".incoming") else { return false }
            let base = String(name.dropLast(9))
            return base == "motion.mp4" || base == "audio.m4a" ||
                generated(name, prefix: "image.", suffix: ".incoming") ||
                generated(name, prefix: "video.", suffix: ".incoming") ||
                (0...8).contains(where: { base == "part-\($0)" })
        }
        let root = folder.deletingLastPathComponent()
        guard !candidates.isEmpty, directory(root),
              outputs.allSatisfy({ $0.deletingLastPathComponent().path == folder.path }) else { return }
        // MediaAssembly.Pair.prepare() needs both the previous still and
        // the staged movie to recognize and roll back a partial publication.
        let rollback = outputs.count == 2 && candidates.contains("paired.mov.building.mov") &&
            candidates.contains { $0.hasSuffix(".previous.jpg") }
        let metadata = folder.appendingPathComponent("task.json")
        guard let record = Stamp(metadata),
              let data = read(metadata, limit: 4 * 1024 * 1024),
              let current = try? JSONDecoder().decode(Checkpoint.self, from: data),
              current.id == id, current.generation == generation, current.phase == finishedPhase else { return }
        let originals = outputs.compactMap { Stamp($0) }
        guard originals.count == outputs.count, originals.allSatisfy({ $0.bytes > 0 }) else { return }
        for name in candidates {
            if rollback && name.hasPrefix("paired.") { continue }
            let candidate = folder.appendingPathComponent(name)
            guard !outputs.contains(candidate), let stamp = Stamp(candidate),
                  now.timeIntervalSince(stamp.modified) > 86400 else { continue }
            guard !Task.isCancelled, directory(root), Stamp(metadata) == record,
                  zip(outputs, originals).allSatisfy({ Stamp($0.0) == $0.1 }) else { return }
            remove(candidate, ifUnchanged: stamp)
        }
    }

    struct SnapshotCandidate {
        let file: URL
        let name: String
        let stamp: Stamp
        let pending: Bool
    }

    /// Only pass bounded groups of old app-owned files to the caller. It
    /// must recheck index ownership and the original stamp before removal.
    static func inspectSnapshots(in folder: URL, now: Date = Date(),
                                 inspect: ([SnapshotCandidate]) throws -> Void) rethrows {
        guard directory(folder),
              let files = fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                                        options: [.skipsSubdirectoryDescendants]) else { return }
        var candidates = [SnapshotCandidate]()
        let cutoff = now.addingTimeInterval(-86400)
        for case let file as URL in files {
            if Task.isCancelled { return }
            let name = file.deletingPathExtension().lastPathComponent
            let pending = file.pathExtension == "pending" && UUID(uuidString: name)?.uuidString == name
            guard pending || (file.pathExtension == "json" && digest(name)),
                  let stamp = Stamp(file), stamp.modified < cutoff else { continue }
            candidates.append(SnapshotCandidate(file: file, name: name, stamp: stamp, pending: pending))
            if candidates.count == 240 {
                try inspect(candidates)
                candidates.removeAll(keepingCapacity: true)
            }
        }
        if !candidates.isEmpty && !Task.isCancelled { try inspect(candidates) }
    }

    /// Movie and image players reserve their unique working directory before
    /// creating it. Once unreserved there is no reusable content in these dirs.
    static func trimScratch(in root: URL, onError: ((URL, Error) -> Void)? = nil, active: (URL) -> Bool) {
        guard scratchRoots.contains(root.lastPathComponent) || root.lastPathComponent == queuedRecords,
              directory(root), let names = try? fm.contentsOfDirectory(atPath: root.path)
        else { return }
        for name in names {
            if Task.isCancelled { return }
            guard UUID(uuidString: name) != nil else { continue }
            // Foundation may enumerate /var as /private/var or return a
            // relative URL. Preserve the root handed to the active check.
            let child = root.appendingPathComponent(name, isDirectory: true)
            guard !active(child), directory(child) else { continue }
            // A second process may still own the folder even when it isn't
            // registered by the local preview player or share sheet.
            do {
                let lease = try ExportLease(child, create: false)
                try lease.remove()
            } catch { onError?(child, error) }
        }
    }

    /// A preview or export can outlive the originating view. Kernel locks
    /// on the private staging directory expire automatically on a crash.
    final class ExportLease: @unchecked Sendable {
        private let releaseLock = NSLock()
        // The stable identity is the private scratch namespace plus the UUID.
        // Path spellings can change between launch, enumeration and release.
        private struct Key: Hashable {
            let namespace: String
            let id: UUID
            init?(_ url: URL) {
                let name = url.deletingLastPathComponent().lastPathComponent
                guard url.isFileURL, scratchRoots.contains(name) || name == queuedRecords,
                      let id = UUID(uuidString: url.lastPathComponent) else { return nil }
                namespace = name
                self.id = id
            }
        }
        private final class Registry: @unchecked Sendable {
            private let lock = NSLock()
            private var held = Set<Key>()
            func claim(_ key: Key) -> Bool { lock.withLock { held.insert(key).inserted } }
            func release(_ key: Key) { lock.withLock { _ = held.remove(key) } }
            func active(_ key: Key) -> Bool { lock.withLock { held.contains(key) } }
        }
        private static let registry = Registry()
        private let folder: URL
        private let key: Key
        private var released = true
        #if canImport(Darwin)
        private var descriptor: Int32 = -1
        #endif

        init(_ folder: URL, create: Bool = true) throws {
            guard let key = Key(folder) else { throw CocoaError(.fileWriteInvalidFileName) }
            self.folder = folder
            self.key = key
            let root = folder.deletingLastPathComponent()
            // Reserve without holding the registry lock across filesystem
            // calls. A failed second claimant must not release the first.
            guard Self.registry.claim(key) else {
                throw CocoaError(.fileWriteFileExists)
            }
            #if canImport(Darwin)
            var created = false
            #endif
            defer {
                if released {
                    #if canImport(Darwin)
                    if descriptor >= 0 { close(descriptor) }
                    // Never recursively remove a directory another process
                    // claimed. rmdir succeeds only while still empty.
                    if created { _ = rmdir(folder.path) }
                    #endif
                    Self.registry.release(key)
                }
            }
            if create {
                try ensureDirectory(root)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                #if canImport(Darwin)
                created = true
                #endif
            }
            guard directory(root), directory(folder) else { throw CocoaError(.fileWriteNoPermission) }
            #if canImport(Darwin)
            let file = folder.appendingPathComponent(".lease", isDirectory: false)
            descriptor = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var info = stat(), named = stat()
            guard fstat(descriptor, &info) == 0, lstat(file.path, &named) == 0,
                  info.st_dev == named.st_dev, info.st_ino == named.st_ino,
                  (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw CocoaError(.fileWriteNoPermission) }
            #endif
            released = false
        }

        static func active(_ folder: URL) -> Bool {
            guard let key = Key(folder) else { return false }
            return registry.active(key)
        }

        fileprivate func remove() throws {
            let shouldRemove = releaseLock.withLock {
                if released { return false }
                released = true
                return true
            }
            guard shouldRemove else { return }
            defer {
                #if canImport(Darwin)
                if descriptor >= 0 { close(descriptor) }
                #endif
                Self.registry.release(key)
            }
            guard directory(folder.deletingLastPathComponent()), directory(folder) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try fm.removeItem(at: folder)
        }

        func discard() { try? remove() }
        deinit { discard() }
    }
}

/// Only explicitly discarded stream fragments enter this directory. An
/// immediate retry owns the original path, even if cleanup is still running.
enum StreamRetirement {
    private static let bin = ".retired-streams"
    private static let prefix = "stream-parts-"
    private static let worker = DispatchQueue(label: "app.raysec.tide.retired-streams", qos: .utility)

    static func park(_ transfer: URL, id: UUID) throws -> URL? {
        let root = transfer.deletingLastPathComponent()
        let parts = transfer.appendingPathComponent("stream-parts", isDirectory: true)
        let fm = FileManager.default
        guard transfer.lastPathComponent == id.uuidString, StorageMaintenance.directory(root),
              StorageMaintenance.directory(transfer) else { throw CocoaError(.fileWriteNoPermission) }
        guard fm.fileExists(atPath: parts.path) else { return nil }
        guard StorageMaintenance.directory(parts) else { throw CocoaError(.fileWriteNoPermission) }
        let trash = root.appendingPathComponent(bin, isDirectory: true)
        try StorageMaintenance.ensureDirectory(trash)
        let target = trash.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try fm.moveItem(at: parts, to: target)
        return target
    }

    private static func erase(_ target: URL) {
        let trash = target.deletingLastPathComponent()
        let name = target.lastPathComponent
        guard trash.lastPathComponent == bin, name.hasPrefix(prefix),
              let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
              name == prefix + id.uuidString,
              StorageMaintenance.directory(trash.deletingLastPathComponent()),
              StorageMaintenance.directory(trash), StorageMaintenance.directory(target) else { return }
        try? FileManager.default.removeItem(at: target)
    }

    static func discard(_ transfer: URL, id: UUID) throws {
        guard let target = try park(transfer, id: id) else { return }
        worker.async { erase(target) }
    }

    /// A killed worker can leave a retired directory behind. Never enumerate
    /// live transfer folders or infer that interrupted downloads are stale.
    static func sweep(in root: URL) {
        let trash = root.appendingPathComponent(bin, isDirectory: true)
        guard StorageMaintenance.directory(root), StorageMaintenance.directory(trash),
              let files = FileManager.default.enumerator(at: trash, includingPropertiesForKeys: nil,
                                                         options: [.skipsSubdirectoryDescendants]) else { return }
        for case let target as URL in files {
            if Task.isCancelled { return }
            erase(target)
        }
    }
}
