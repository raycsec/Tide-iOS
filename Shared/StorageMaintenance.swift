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
        let created: Date?
        let bytes: Int64
        let fileNumber: UInt64?

        func cacheKey(_ url: URL) -> String {
            url.absoluteString + "@\(fileNumber ?? 0):\(bytes):\(modified.timeIntervalSinceReferenceDate.bitPattern):\(created?.timeIntervalSinceReferenceDate.bitPattern ?? 0)"
        }

        func permitsThumbnail(now: Date = Date()) -> Bool {
            (fileNumber ?? 0) != 0 && modified <= now && (created ?? modified) <= now
        }

        // Exact metadata, with no path or container alias in the identifier.
        // A file prepared before the previous poster may have older dates.
        var thumbnailKey: String {
            [fileNumber ?? 0, UInt64(bytes), modified.timeIntervalSinceReferenceDate.bitPattern,
             created?.timeIntervalSinceReferenceDate.bitPattern ?? 0].map {
                let value = String($0, radix: 16)
                return String(repeating: "0", count: 16 - value.utf8.count) + value
            }.joined()
        }

        init?(_ url: URL, type: FileAttributeType = .typeRegular) {
            guard url.isFileURL, let attributes = try? fm.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == type,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber, size.int64Value >= 0 else { return nil }
            self.modified = modified
            created = attributes[.creationDate] as? Date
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

    /// Spend only a fraction of the space that is still free after preserving
    /// transfer headroom. Never use purgeable iCloud bytes as an allowance.
    static func cacheAllowance(free: Int64?, reserve: Int64, divisor: Int64) -> Int64 {
        guard let free, free > reserve, reserve >= 0, divisor > 0 else { return 0 }
        return min(256 << 20, (free - reserve) / divisor)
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

        func name(for movie: URL, stamp: Stamp) -> String {
            "thumbnail.v1.\(movie.lastPathComponent).\(stamp.thumbnailKey)." + (self == .jpeg ? "jpg" : "png")
        }

        // Only names for the app's own fixed movie outputs are disposable.
        static func source(_ name: String) -> String? {
            guard name.hasPrefix("thumbnail.v1.") else { return nil }
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 6, parts[5] == "jpg" || parts[5] == "png",
                  digest(String(parts[4])) else { return nil }
            let movie = String(parts[2]) + "." + parts[3]
            if movie == "motion.mp4" || movie == "merged.mov" { return movie }
            guard parts[2] == "video", (1...12).contains(parts[3].utf8.count),
                  parts[3].utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }) else { return nil }
            return movie
        }

        static func owns(_ name: String) -> Bool {
            Self(rawValue: name) != nil || source(name) != nil
        }
    }

    /// A poster may outlive a retry of the same transfer.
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
        guard stamp.permitsThumbnail() else { return [] }
        let folder = movie.deletingLastPathComponent()
        var files = [(URL, Date)]()
        for type in Thumbnail.allCases {
            let file = folder.appendingPathComponent(type.name(for: movie, stamp: stamp))
            guard let version = Stamp(file), version.bytes > 0, version.bytes <= Thumbnail.limit,
                  version.modified >= stamp.modified else { continue }
            files.append((file, version.modified))
        }
        return files.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Lookups use two direct paths. Only a cold publication and scheduled
    /// maintenance inspect siblings, never stream parts or nested downloads.
    private static func entries(in folder: URL) -> FileManager.DirectoryEnumerator? {
        fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                      options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles])
    }

    /// Publish before retiring legacy names, old versions and the other format.
    static func writeThumbnail(_ data: Data, as type: Thumbnail, for movie: URL, stamp: Stamp) -> Bool {
        let folder = movie.deletingLastPathComponent()
        let name = type.name(for: movie, stamp: stamp)
        guard !Task.isCancelled, !data.isEmpty, data.count <= Thumbnail.limit, stamp.bytes > 0, stamp.permitsThumbnail(),
              Thumbnail.source(name) == movie.lastPathComponent,
              UUID(uuidString: folder.lastPathComponent) != nil, directory(folder),
              directory(folder.deletingLastPathComponent()), Stamp(movie) == stamp else { return false }
        let destination = folder.appendingPathComponent(name)
        guard !fm.fileExists(atPath: destination.path) || Stamp(destination) != nil else { return false }
        var previous = [(URL, Stamp)]()
        if let files = entries(in: folder) {
            for case let file as URL in files {
                if Task.isCancelled { return false }
                let other = file.lastPathComponent
                guard other != name, Thumbnail.owns(other), let old = Stamp(file) else { continue }
                // A late primary-track frame must not retire a completed merge.
                if movie.lastPathComponent != "merged.mov", Thumbnail.source(other) == "merged.mov" { continue }
                previous.append((file, old))
                if previous.count == 8 { break } // Remaining debris is handled by the bounded sweep.
            }
        }
        guard !Task.isCancelled, Stamp(movie) == stamp else { return false }
        do {
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
        } catch { return false }
        guard Stamp(movie) == stamp, Stamp(destination)?.bytes == Int64(data.count) else { return false }
        for (file, old) in previous {
            guard !Task.isCancelled, Stamp(movie) == stamp else { break }
            remove(file, ifUnchanged: old)
        }
        return true
    }

    static func trimThumbnails(in root: URL, all: Bool, now: Date = Date(),
                               maxBytes: Int64 = 48 * 1024 * 1024, maxCount: Int = 1_024,
                               keeping protected: Set<UUID> = [], allowing eligible: Set<UUID>? = nil) {
        guard directory(root),
              maxBytes >= 0, maxCount >= 0,
              let dirs = entries(in: root) else { return }
        typealias Candidate = (url: URL, stamp: Stamp, cost: Int64, bound: Bool)
        func preferred(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
            if lhs.bound != rhs.bound { return lhs.bound }
            return lhs.stamp.modified > rhs.stamp.modified
        }
        var candidates = [Candidate]()
        var remaining = maxBytes
        var overBytes = false, overCount = false
        let countTarget = maxCount - maxCount / 4
        for case let folder as URL in dirs {
            if Task.isCancelled { return }
            guard let id = UUID(uuidString: folder.lastPathComponent), !protected.contains(id),
                  eligible?.contains(id) != false, directory(folder), let files = entries(in: folder) else { continue }
            for case let file as URL in files {
                if Task.isCancelled { return }
                let name = file.lastPathComponent
                let source = Thumbnail.source(name)
                guard source != nil || Thumbnail(rawValue: name) != nil, let stamp = Stamp(file) else { continue }
                if !all, let source {
                    let movie = folder.appendingPathComponent(source)
                    guard let current = Stamp(movie), current.bytes > 0,
                          Thumbnail.allCases.contains(where: { $0.name(for: movie, stamp: current) == name }) else {
                        remove(file, ifUnchanged: stamp)
                        continue
                    }
                }
                let age = now.timeIntervalSince(stamp.modified)
                if all || maxCount == 0 || stamp.bytes == 0 || stamp.bytes > min(maxBytes, Int64(Thumbnail.limit)) ||
                    age > 14 * 86400 || age < -86400 {
                    remove(file, ifUnchanged: stamp)
                    continue
                }
                let allocated = (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
                let cost = max(stamp.bytes, Int64(allocated))
                if cost > remaining { overBytes = true } else { remaining -= cost }
                candidates.append((file, stamp, cost, source != nil))
                // Bound the sort buffer even when recovering a legacy cache with
                // many more files than the current limit. Keep the newest entries.
                if candidates.count > maxCount, candidates.count - maxCount >= max(maxCount, 128) {
                    overCount = true
                    candidates.sort(by: preferred)
                    for (old, version, _, _) in candidates.dropFirst(countTarget) {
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
        candidates.sort(by: preferred)
        var count = 0
        for (file, stamp, size, _) in candidates {
            if Task.isCancelled { return }
            if count < limit && size <= remaining {
                count += 1
                remaining -= size
            } else { remove(file, ifUnchanged: stamp) }
        }
    }

    // The report and the sweeper must agree on exactly which names we own.
    static func isWorkFile(_ name: String) -> Bool {
        func generated(_ name: String, prefix: String, suffix: String) -> Bool {
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
            let ext = name.dropFirst(prefix.count).dropLast(suffix.count).utf8
            return (1...12).contains(ext.count) && ext.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
        }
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

    /// A committed output permits immediate removal of staging files that
    /// predate its checkpoint. Callers without that proof keep the grace period.
    enum Publication: Sendable {
        case file, video, stream

        func owns(_ name: String) -> Bool {
            switch self {
            case .file: return false
            case .video:
                guard name.utf8.count == 6, name.hasPrefix("part-"), let last = name.utf8.last else { return false }
                return (48...56).contains(last)
            case .stream: return name == "stream-parts"
            }
        }
    }

    static func trimCompleted(_ folder: URL, outputs: [URL], generation: UUID,
                              finishedPhase: String, now: Date = Date(), publication: Publication? = nil) {
        inspectCompleted(folder, outputs: outputs, generation: generation,
                         finishedPhase: finishedPhase, now: now, publication: publication) { url, stamp in
            if url.lastPathComponent == "stream-parts" {
                guard let id = UUID(uuidString: folder.lastPathComponent),
                      Stamp(url, type: .typeDirectory) == stamp else { return }
                try? StreamRetirement.discard(folder, id: id)
            } else {
                remove(url, ifUnchanged: stamp)
            }
        }
    }

    static func inspectCompleted(_ folder: URL, outputs: [URL], generation: UUID,
                                 finishedPhase: String, now: Date = Date(), publication: Publication? = nil,
                                 visit: (URL, Stamp) -> Void) {
        struct Checkpoint: Decodable {
            let id: UUID
            let generation: UUID
            let phase: String
            let hasPlan: Bool
            enum CodingKeys: String, CodingKey { case id, generation, phase, plan }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(UUID.self, forKey: .id)
                generation = try c.decode(UUID.self, forKey: .generation)
                phase = try c.decode(String.self, forKey: .phase)
                hasPlan = c.contains(.plan)
            }
        }
        guard !Task.isCancelled, let id = UUID(uuidString: folder.lastPathComponent),
              directory(folder), !outputs.isEmpty,
              let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        let candidates = names.filter { isWorkFile($0) || publication?.owns($0) == true }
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
              current.id == id, current.generation == generation, current.phase == finishedPhase,
              !current.hasPlan else { return }
        let originals = outputs.compactMap { Stamp($0) }
        guard originals.count == outputs.count, originals.allSatisfy({ $0.bytes > 0 }) else { return }
        for name in candidates {
            if rollback && name.hasPrefix("paired.") { continue }
            let stream = name == "stream-parts"
            let candidate = folder.appendingPathComponent(name, isDirectory: stream)
            guard !outputs.contains(candidate),
                  let stamp = Stamp(candidate, type: stream ? .typeDirectory : .typeRegular),
                  stamp.modified <= record.modified,
                  publication != nil || now.timeIntervalSince(stamp.modified) > 86400 else { continue }
            if stream && !StreamRetirement.recognized(candidate) { continue }
            guard !Task.isCancelled, directory(root), Stamp(metadata) == record,
                  zip(outputs, originals).allSatisfy({ Stamp($0.0) == $0.1 }) else { return }
            visit(candidate, stamp)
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
            #if MAIN_APP && os(iOS)
            if root.deletingLastPathComponent().lastPathComponent == "缓存",
               !LocalFiles.ownedPreview(child, paired: false) { continue }
            #endif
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
            #if MAIN_APP && os(iOS)
            if folder.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "缓存" {
                guard LocalFiles.ownedPreview(folder, paired: false) else { throw CocoaError(.fileWriteNoPermission) }
            }
            #endif
            try fm.removeItem(at: folder)
        }

        func discard() { try? remove() }
        deinit { discard() }
    }
}

/// Only explicitly discarded stream fragments enter this directory. An
/// immediate retry owns the original path, even if cleanup is still running.
enum StreamRetirement {
    static let bin = ".retired-streams"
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

    /// Only crash recovery needs a content check. The normal assembly path
    /// parks its own live workspace immediately after installing the output.
    static func recognized(_ folder: URL) -> Bool {
        var readable = true
        guard folder.lastPathComponent == "stream-parts", StorageMaintenance.directory(folder),
              let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                  options: [.skipsSubdirectoryDescendants], errorHandler: { _,_ in readable = false; return false })
              else { return false }
        for case let file as URL in entries {
            guard !Task.isCancelled else { return false }
            let name = file.lastPathComponent
            if name == "assembly" {
                let owned: Set<String> = ["primary.mp4", "remuxed.mp4", "audio.m4a", "remuxed.m4a",
                                           "audio.aac", "merged.mov", "merged.mov.building.mov"]
                guard StorageMaintenance.directory(file),
                      let names = try? FileManager.default.contentsOfDirectory(atPath: file.path),
                      names.allSatisfy({ owned.contains($0) &&
                          StorageMaintenance.Stamp(file.appendingPathComponent($0)) != nil }) else { return false }
                continue
            }
            guard StorageMaintenance.Stamp(file) != nil else { return false }
            if name == "plan.json" { continue }
            if name.hasPrefix("plan-"), name.hasSuffix(".tmp"),
               let id = UUID(uuidString: String(name.dropFirst(5).dropLast(4))), name == "plan-\(id.uuidString).tmp" { continue }
            let part = name.hasSuffix(".incoming") ? String(name.dropLast(9)) : name
            guard part.first == "s", let n = Int(part.dropFirst()), (0..<32_768).contains(n),
                  part == "s\(n)" else { return false }
        }
        return readable
    }

    static func owns(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return false }
        return name == prefix + id.uuidString
    }

    private static func erase(_ target: URL) {
        let trash = target.deletingLastPathComponent()
        let name = target.lastPathComponent
        guard trash.lastPathComponent == bin, owns(name),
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
