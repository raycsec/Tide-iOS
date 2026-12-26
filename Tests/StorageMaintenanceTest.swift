// swiftc -parse-as-library -swift-version 5 Shared/StorageMaintenance.swift Shared/DiagnosticLog.swift Tests/StorageMaintenanceTest.swift -o check-storage
import Foundation

// The production log and cleanup code run against an isolated temporary tree.
// No iOS sandbox, account, permission or real download is used by this test.
enum Space {
    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("TideStorageTest-" + UUID().uuidString, isDirectory: true)
    static var shared: URL? { folder }
    static let defaults = UserDefaults(suiteName: folder.lastPathComponent)!
}
#if !canImport(Darwin)
extension URL { static var cachesDirectory: URL { Space.folder } }
#endif
enum RequestTrace {
    static var linkBatch: [String:String]? { nil }
    static var current: UUID? { nil }
    static func short(_ id: UUID) -> String { String(id.uuidString.prefix(16)) }
}
func tr(_ value: String) -> String { value }
func fmt(_ value: String, _ args: CVarArg...) -> String { String(format: value, arguments: args) }

@main enum StorageMaintenanceTest {
    static let fm = FileManager.default
    static let now = Date()

    static func folder(_ parent: URL, _ name: String = UUID().uuidString) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func file(_ parent: URL, _ name: String, size: Int = 12, age: Double = 0) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try Data(repeating: 117, count: size).write(to: url, options: .atomic)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }
    static func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    static func thumbnails() throws {
        let root = try folder(Space.folder, "Transfers")
        let task = try folder(root)
        let original = try file(task, "video.mp4")
        let state = try file(task, "task.json")
        let paused = try file(folder(task, "stream-parts"), "s0")
        let nested = try file(folder(task), "thumbnail.png")
        let unrelated = try file(folder(root, "account"), "thumbnail.png")
        let first = try file(task, "thumbnail.png", age: 1)
        let second = try file(folder(root), "thumbnail.png", age: 10)
        let third = try file(folder(root), "thumbnail.png", age: 20)
        let old = try file(folder(root), "thumbnail.png", age: 15 * 86400)
        let empty = try file(folder(root), "thumbnail.png", size: 0)
        let large = try file(folder(root), "thumbnail.png", size: 2_000_001)
        let future = try file(folder(root), "thumbnail.png", age: -172_800)
        StorageMaintenance.trimThumbnails(in: root, all: false, now: now, maxBytes: 2_000_000, maxCount: 2)
        precondition(exists(first) && exists(second) && !exists(third))
        precondition(![old, empty, large, future].contains(where: exists))
        precondition(StorageMaintenance.read(first, limit: 11) == nil)
        precondition(StorageMaintenance.read(first, limit: 12)?.count == 12)
        let stamp = StorageMaintenance.Stamp(first)!
        try Data(repeating: 4, count: 31).write(to: first, options: .atomic)
        precondition(!StorageMaintenance.remove(first, ifUnchanged: stamp) && exists(first))
        StorageMaintenance.trimThumbnails(in: root, all: true)
        precondition(!exists(first) && !exists(second))
        precondition([original, state, paused, nested, unrelated].allSatisfy(exists))
        let scratch = try file(task, "merged.mov.building.mov", age: 3 * 86400)
        let incoming = try file(task, "part-7.incoming", age: 3 * 86400)
        let recent = try file(task, "assembled.tmp", age: 600)
        let other = try file(task, "document.incoming", age: 3 * 86400)
        let unknown = try file(task, "video.user.mp4.incoming", age: 3 * 86400)
        let key = UUID()
        let data = try JSONEncoder().encode(["id": task.lastPathComponent, "generation": key.uuidString, "phase": "done"])
        try data.write(to: state, options:.atomic)
        StorageMaintenance.trimCompleted(task, outputs: [original], generation: UUID(), finishedPhase:"done", now:now)
        StorageMaintenance.trimCompleted(task, outputs: [original], generation: key, finishedPhase:"paused", now:now)
        precondition(exists(scratch) && exists(incoming))
        StorageMaintenance.trimCompleted(task, outputs: [original, task.appendingPathComponent("missing")], generation: key,
                                         finishedPhase:"done", now: now)
        precondition(exists(scratch) && exists(incoming))
        StorageMaintenance.trimCompleted(task, outputs: [original], generation: key, finishedPhase:"done", now: now)
        precondition(!exists(scratch) && !exists(incoming))
        precondition([original, state, paused, nested, unrelated, other, recent, unknown].allSatisfy(exists))
        print("PASS: completed outputs required before abandoned staging cleanup")
        print("PASS: thumbnail age, count, size, replacements, originals, paused parts and account isolation")
    }
    static func thumbnailFormats() throws {
        typealias Cache = StorageMaintenance
        let root = try folder(Space.folder, "Poster formats"), task = try folder(root)
        let video = try file(task, "video.mp4", age: 60)
        let legacy = try file(task, "thumbnail.png", age: 30)
        let unrelated = try file(task, "cover.jpg")
        let inside = try file(folder(task), "thumbnail.jpg")
        let state = try file(task, "task.json")
        let original = try Data(contentsOf: video)
        guard let (source, stamp) = Cache.thumbnailSource([task.appendingPathComponent("absent.mov"), video])
        else { preconditionFailure("Missing movie") }
        func candidates() -> [URL] { Cache.thumbnailCandidates(for: source, stamp: stamp) }
        precondition(candidates().isEmpty && source == video, "Legacy covers have no source identity")
        let jpg = task.appendingPathComponent(Cache.Thumbnail.jpeg.name(for: video, stamp: stamp))
        let png = task.appendingPathComponent(Cache.Thumbnail.png.name(for: video, stamp: stamp))
        let encoded = Data(repeating: 1, count: 192)
        precondition(!Cache.writeThumbnail(Data(), as: .jpeg, for: video, stamp: stamp))
        precondition(!Cache.writeThumbnail(Data(count: Cache.Thumbnail.limit + 1), as: .jpeg, for: video, stamp: stamp))
        try fm.createDirectory(at: jpg, withIntermediateDirectories: false)
        precondition(!Cache.writeThumbnail(encoded, as: .jpeg, for: video, stamp: stamp) && exists(legacy))
        try fm.removeItem(at: jpg)
        precondition(Cache.writeThumbnail(encoded, as: .jpeg, for: video, stamp: stamp))
        precondition(!exists(legacy) && candidates() == [jpg])
        _ = try file(task, png.lastPathComponent, age: 5)
        precondition(candidates() == [jpg, png])
        Cache.trimThumbnails(in: root, all: false, maxCount: 1)
        precondition(exists(jpg) && !exists(png), "Both formats must count toward the same limit")
        precondition(Cache.writeThumbnail(encoded, as: .png, for: video, stamp: stamp))
        precondition(!exists(jpg) && candidates() == [png])
        _ = try file(task, jpg.lastPathComponent, size: Cache.Thumbnail.limit + 1)
        precondition(candidates() == [png])
        Cache.trimThumbnails(in: root, all: false)
        precondition(!exists(jpg) && exists(png))
        _ = try file(task, jpg.lastPathComponent, age: 15 * 86400)
        precondition(candidates() == [png])
        Cache.trimThumbnails(in: root, all: false, now: now)
        precondition(!exists(jpg), "Expired JPEG was not reclaimed")
        _ = try file(task, jpg.lastPathComponent, age: 20)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(10)], ofItemAtPath: video.path)
        let newer = Cache.Stamp(video)!
        precondition(Cache.thumbnailCandidates(for: video, stamp: newer).isEmpty)
        precondition(!Cache.writeThumbnail(encoded, as: .jpeg, for: video, stamp: stamp))
        precondition(exists(jpg) && exists(png), "Obsolete writer must leave both files alone")
        Cache.trimThumbnails(in: root, all: true, keeping: [UUID(uuidString: task.lastPathComponent)!])
        precondition(exists(jpg) && exists(png))
        Cache.trimThumbnails(in: root, all: true)
        precondition(!exists(jpg) && !exists(png))
        let preserved = try Data(contentsOf: video)
        precondition(preserved == original && [inside, unrelated, state].allSatisfy(exists))
        print("PASS: JPEG and PNG publication, fallback, replacement, limits, expiry and protected cleanup")
    }

    static func stagedReplacement() throws {
        typealias Cache = StorageMaintenance
        let root = try folder(Space.folder, "Staged"), task = try folder(root)
        let incoming = try file(task, "video.mp4.incoming", age: 60)
        let video = try file(task, "video.mp4", age: 60)
        let initial = Cache.Stamp(video)!
        let data = Data([1, 2, 3])
        precondition(Cache.writeThumbnail(data, as: .jpeg, for: video, stamp: initial))
        let first = Cache.thumbnailCandidates(for: video, stamp: initial).first!
        try fm.removeItem(at: video)
        try fm.moveItem(at: incoming, to: video)
        let current = Cache.Stamp(video)!
        precondition(current.bytes == initial.bytes && current.fileNumber != initial.fileNumber)
        precondition(Cache.thumbnailCandidates(for: video, stamp: current).isEmpty)
        precondition(!Cache.writeThumbnail(data, as: .png, for: video, stamp: initial))
        precondition(exists(first), "A stale writer retired another version")
        let unknown = try file(task, first.lastPathComponent.replacingOccurrences(of: ".v1.", with: ".v2."))
        let document = try file(task, first.lastPathComponent.replacingOccurrences(of: "video.mp4", with: "notes.txt"))
        let invalid = try file(task, first.lastPathComponent.replacingOccurrences(of: initial.thumbnailKey, with: "123"))
        let nested = try file(folder(task, "parts"), first.lastPathComponent)
        precondition(Cache.writeThumbnail(data, as: .png, for: video, stamp: current))
        let latest = Cache.thumbnailCandidates(for: video, stamp: current).first!
        precondition(latest != first && !exists(first))
        // A late publication with a newer timestamp must not evict the only usable cover.
        _ = try file(task, first.lastPathComponent, age: -120)
        let legacy = try file(task, "thumbnail.jpg", age: -60)
        Cache.trimThumbnails(in: root, all: false, maxCount: 1)
        precondition(!exists(first) && !exists(legacy) && exists(latest))
        let merged = try file(task, "merged.mov", age: 30)
        let output = Cache.Stamp(merged)!
        precondition(Cache.writeThumbnail(data, as: .jpeg, for: merged, stamp: output))
        let completed = Cache.thumbnailCandidates(for: merged, stamp: output).first!
        precondition(!exists(latest) && exists(completed))
        precondition(Cache.writeThumbnail(data, as: .png, for: video, stamp: current))
        precondition(exists(completed), "A delayed primary frame removed the merged movie poster")
        Cache.trimThumbnails(in: root, all: true)
        precondition(!exists(latest) && !exists(completed))
        precondition([video, merged, unknown, document, invalid, nested].allSatisfy(exists))
        print("PASS: pre-staged same-size replacement, late obsolete poster, strict cache ownership")
    }

    static func adaptiveThumbnails() throws {
        typealias Budget = StorageMaintenance.ThumbnailBudget
        let mib: Int64 = 1 << 20
        let reserve = 256 * mib
        func budget(_ room: Int64) -> Budget {
            Budget(available: reserve + room, reserve: reserve, promised: 0)
        }
        let full = budget(8_192 * mib)
        precondition(full.bytes == 48 * mib && full.count == 1024 && full.writable)
        precondition(budget(256 * mib).bytes == 8 * mib && budget(256 * mib).count == 170)
        precondition(budget(64 * mib - 1).bytes == 0 && budget(64 * mib).bytes == 2 * mib)
        precondition(!budget(96 * mib - 1).writable && budget(96 * mib).writable)
        let busy = Budget(available: 16 * reserve, reserve: reserve, promised: .max)
        precondition(!busy.writable && busy.bytes == 0 && busy.count == 0)
        let unknown = Budget(available: nil, reserve: reserve, promised: 0)
        precondition(!unknown.writable && unknown.bytes == full.bytes)
        precondition(!Budget(available: .max, reserve: .max, promised: .max).writable)
        precondition(!Budget(available: -1, reserve: 0, promised: 0).writable)
        let root = try folder(Space.folder, "Adaptive")
        let pending = [UUID(), UUID()]
        let live = try pending.map { try file(folder(root, $0.uuidString), "thumbnail.png", age: 20 * 86400) }
        let videos = try live.map { try file($0.deletingLastPathComponent(), "video.mp4") }
        let photos = try (1...8).map { try file(folder(root), $0.isMultiple(of: 2) ? "thumbnail.jpg" : "thumbnail.png",
                                               size: 262144, age: Double($0)) }
        let allocated = try photos[0].resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
        let cap = Int64(max(262144, allocated ?? 0)) * 8
        func trim(_ bytes: Int64, count: Int = 256, all: Bool = false) {
            StorageMaintenance.trimThumbnails(in: root, all: all, now: now, maxBytes: bytes,
                                              maxCount: count, keeping: Set(pending))
        }
        trim(cap)
        precondition(photos.allSatisfy(exists), "No eviction at the byte ceiling")
        let newest = try file(folder(root), "thumbnail.png", size: 262144)
        trim(cap)
        precondition(exists(newest) && photos.prefix(5).allSatisfy(exists))
        precondition(!photos.suffix(3).contains(where: exists), "Expected low watermark after byte overflow")
        let next = try file(folder(root), "thumbnail.png", size: 262144)
        trim(cap)
        precondition(exists(next) && photos.prefix(5).allSatisfy(exists), "Unnecessary repeated eviction")
        trim(0, count: 0)
        precondition(!exists(next) && !exists(newest) && !photos.contains(where: exists))
        let many = try (1...170).map { try file(folder(root), $0.isMultiple(of: 2) ? "thumbnail.jpg" : "thumbnail.png",
                                                age: Double($0)) }
        trim(.max, count: 8)
        precondition(many.prefix(6).allSatisfy(exists) && !many.dropFirst(6).contains(where: exists))
        trim(0, count: 0, all: true)
        precondition(!many.contains(where: exists) && live.allSatisfy(exists) && videos.allSatisfy(exists))
        StorageMaintenance.trimThumbnails(in: root, all: true)
        precondition(!live.contains(where: exists) && videos.allSatisfy(exists))
        print("PASS: thumbnail reserve, unknown capacity, count and byte watermarks, protected rows and release")
    }
    static func publication() throws {
        let root = try folder(Space.folder, "Published")
        let task = try folder(root)
        let generation = UUID()
        let previous = try file(task, "paired.jpg.previous.jpg", age: 2 * 86400)
        let staged = try file(task, "paired.mov.building.mov", age: 2 * 86400)
        let still = try file(task, "paired.jpg")
        let movie = try file(task, "paired.mov", size: 0)
        let interrupted = try file(task, "assembled.tmp", age: 2 * 86400)
        let resumed = try file(task, "part-1")
        let keep = try ["image.图.incoming", "video.ＭＰ４.incoming", "image.a\u{301}.incoming",
                        "image.1234567890123.incoming", "video..incoming", "paired.x.y.previous.jpg"]
            .map { try file(task, $0, age: 2 * 86400) }
        let valid = try file(task, "video.ABC123xyz456.incoming", age: 2 * 86400)
        func checkpoint(_ phase: String) throws {
            let row = ["id": task.lastPathComponent, "generation": generation.uuidString, "phase": phase]
            try JSONEncoder().encode(row).write(to: task.appendingPathComponent("task.json"), options: .atomic)
        }
        func trim() {
            StorageMaintenance.trimCompleted(task, outputs: [still, movie], generation: generation,
                                             finishedPhase: "finished", now: now)
        }
        try checkpoint("finished")
        trim()
        precondition(exists(interrupted), "A zero-byte movie is not a finished pair")
        try fm.removeItem(at: movie)
        trim()
        precondition(exists(interrupted), "An incomplete pair lost its working files")
        _ = try file(task, "paired.mov")
        try checkpoint("paused")
        trim()
        precondition(exists(interrupted) && exists(valid), "Paused transfer was cleaned")
        try checkpoint("finished")
        let foreign = try file(root, "paired.mov")
        StorageMaintenance.trimCompleted(task, outputs: [still, foreign], generation: generation,
                                         finishedPhase: "finished", now: now)
        precondition(exists(interrupted), "A different folder authorized removal")
        trim()
        precondition(!exists(interrupted) && !exists(valid), "Generated leftovers not removed")
        precondition(exists(previous) && exists(staged), "Interrupted Live Photo rollback lost its signal")
        precondition(keep.allSatisfy(exists), "A non-generated extension matched a staging filename")
        try fm.removeItem(at: staged)
        trim()
        precondition(!exists(previous), "Completed publication retained a stale backup")
        _ = try file(task, "paired.mov.building.mov", age: 2 * 86400)
        trim()
        precondition(!exists(staged), "Unpaired abandoned movie staging file retained")
        precondition([still, movie, resumed, foreign].allSatisfy(exists), "An original or resume part was removed")
        print("PASS: foreign, empty and missing outputs, paused checkpoint, UTF-8 extensions and Live Photo rollback")
    }
    static func history() throws {
        let details = try folder(Space.folder, "Details")
        let keep = try file(details, String(repeating: "a", count: 64) + ".json", age: 30 * 86400)
        let stale = try file(details, String(repeating: "b", count: 64) + ".json", age: 2 * 86400)
        let recent = try file(details, String(repeating: "e", count: 64) + ".json", age: 10)
        let unknown = try file(details, "user.json", age: 3 * 86400)
        let pending = try file(details, UUID().uuidString + ".pending", age: 3 * 86400)
        for index in 1...241 {
            _ = try file(details, String(format: "%064x", index) + ".json", age: 2 * 86400)
        }
        var count = 0
        StorageMaintenance.inspectSnapshots(in: details) { batch in
            precondition(batch.count <= 240)
            for entry in batch where entry.file.lastPathComponent != keep.lastPathComponent {
                count += 1
                StorageMaintenance.remove(entry.file, ifUnchanged: entry.stamp)
            }
        }
        precondition(count == 243 && !exists(stale) && !exists(pending) &&
                     [keep, recent, unknown].allSatisfy(exists))
        print("PASS: bounded snapshot scans, orphan grace period and pending-file ownership")
    }
    static func scratch() throws {
        for name in ["TideMovies", "TidePictures"] {
            let root = try folder(Space.folder, name)
            let busy = try folder(root), stale = try folder(root), unknown = try folder(root, "private")
            let failure: (URL, Error) -> Void = { child, error in
                preconditionFailure("\(name): failed to claim or remove \(child.path), \(error as NSError)")
            }
            var visited = Set<String>()
            StorageMaintenance.trimScratch(in: root, onError: failure) { child in
                visited.insert(child.lastPathComponent)
                return child.lastPathComponent == busy.lastPathComponent
            }
            precondition(visited.contains(busy.lastPathComponent), "\(name): missing busy candidate under \(root.path)")
            precondition(exists(busy), "\(name): busy directory was removed")
            precondition(!exists(stale), "\(name): unclaimed directory retained, checked \(visited.count) candidates")
            precondition(exists(unknown), "\(name): unrelated directory was removed")
            StorageMaintenance.trimScratch(in: root, onError: failure) { _ in false }
            precondition(!exists(busy), "\(name): released directory retained")
            precondition(exists(unknown), "\(name): unrelated directory removed after release")
        }
        let root = try folder(Space.folder, "TideExports")
        let current = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let owner = try StorageMaintenance.ExportLease(current)
        let output = try file(current, "share.mov", age: 5 * 86400)
        let alias = current.resolvingSymlinksInPath()
        precondition(StorageMaintenance.ExportLease.active(alias), "Resolved path lost lease registration")
        let duplicate = try? StorageMaintenance.ExportLease(alias, create: false)
        precondition(duplicate == nil, "Second lease acquired on occupied directory")
        precondition(StorageMaintenance.ExportLease.active(current), "Failed second claim released the original lease")
        #if canImport(Darwin)
        precondition(exists(current.appendingPathComponent(".lease")), "Darwin lease file missing")
        #endif
        let abandoned = try folder(root)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            StorageMaintenance.trimScratch(in: root) { _ in false }
        }
        precondition(exists(output), "Concurrent cleanup removed an active export")
        precondition(!exists(abandoned), "Concurrent cleanup retained an abandoned export")
        DispatchQueue.concurrentPerform(iterations: 8) { _ in owner.discard() }
        precondition(!exists(current), "Releasing export failed to remove its directory")
        precondition(!StorageMaintenance.ExportLease.active(alias), "Released export still registered")
        let replacement = try StorageMaintenance.ExportLease(current)
        replacement.discard()
        precondition(!exists(current), "A reused UUID could not be released")
        print("PASS: active movie, image and share exports survive concurrent cleanup, then release once")
    }
    static func retiredStreams() throws {
        let root = try folder(Space.folder, "streams")
        let id = UUID(), task = try folder(root, id.uuidString)
        let original = try file(task, "video.mp4")
        let parts = try folder(task, "stream-parts")
        let first = try file(parts, "s0")
        let plan = try file(parts, "plan.json")
        do { try StreamRetirement.discard(task, id: UUID()); preconditionFailure("wrong owner") }
        catch CocoaError.fileWriteNoPermission {}
        StreamRetirement.sweep(in: root)
        precondition(exists(first) && exists(plan) && exists(original))

        // Simulate termination after the rename, then retry the same download
        // before the app gets a chance to perform startup cleanup.
        guard let retired = try StreamRetirement.park(task, id: id) else { preconditionFailure("no retired folder") }
        precondition(!exists(parts) && exists(retired.appendingPathComponent("s0")))
        let trash = retired.deletingLastPathComponent()
        let unrelated = try folder(trash, "stream-parts-invalid")
        let regular = try file(trash, "stream-parts-" + UUID().uuidString)
        let resumed = try folder(task, "stream-parts")
        let partial = try file(resumed, "s0", size: 31)
        let other = try folder(root, "stream-parts-" + UUID().uuidString)
        StreamRetirement.sweep(in: root)
        StreamRetirement.sweep(in: root)
        precondition(!exists(retired) && exists(regular) && exists(unrelated) && exists(other))
        precondition(exists(original) && (try? Data(contentsOf: partial).count) == 31)
        print("PASS: retired stream recovery preserves retry fragments, outputs and unrelated files")
    }
    static func links() throws {
        let outside = try folder(Space.folder, "protected")
        let original = try file(outside, "thumbnail.png")
        let tasks = try folder(Space.folder, "links")
        let child = tasks.appendingPathComponent(UUID().uuidString)
        do { try fm.createSymbolicLink(at: child, withDestinationURL: outside) }
        catch {
            #if os(Windows)
            print("SKIP: symbolic links unavailable to this Windows account")
            return
            #else
            throw error
            #endif
        }
        let named = try folder(tasks)
        let retired = try folder(tasks, ".retired-streams")
        try fm.createSymbolicLink(at: retired.appendingPathComponent("stream-parts-" + UUID().uuidString), withDestinationURL: outside)
        try fm.createSymbolicLink(at: named.appendingPathComponent("stream-parts"), withDestinationURL: outside)
        do {
            try StreamRetirement.discard(named, id: UUID(uuidString: named.lastPathComponent)!)
            preconditionFailure("linked stream directory")
        } catch CocoaError.fileWriteNoPermission {}
        StreamRetirement.sweep(in: tasks)
        precondition(exists(original))
        try fm.createSymbolicLink(at: named.appendingPathComponent("thumbnail.png"), withDestinationURL: original)
        StorageMaintenance.trimThumbnails(in: tasks, all: true)
        precondition(exists(original), "Cleanup followed a symlink to an original")
        precondition(!StorageMaintenance.directory(child), "Symlink accepted as physical directory")
        precondition(StorageMaintenance.read(named.appendingPathComponent("thumbnail.png"), limit: 100) == nil,
                     "Symlink accepted as regular file")
        let rootLink = tasks.appendingPathComponent("TideMovies")
        let target = try folder(outside)
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: outside)
        StorageMaintenance.trimScratch(in: rootLink) { _ in false }
        precondition(exists(target), "Cleanup traversed a linked scratch root")
        let key = UUID()
        let row = ["id": target.lastPathComponent, "generation": key.uuidString, "phase": "finished"]
        try JSONEncoder().encode(row).write(to: target.appendingPathComponent("task.json"))
        let scratch = try file(target, "assembled.tmp", age: 2 * 86400)
        _ = try file(target, "image.jpg")
        let linkedTask = rootLink.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        StorageMaintenance.trimCompleted(linkedTask, outputs: [linkedTask.appendingPathComponent("image.jpg")],
                                         generation: key, finishedPhase: "finished", now: now)
        precondition(exists(scratch), "Completed-transfer cleanup traversed a linked root")
        print("PASS: linked files, task directories and temporary roots are excluded")
    }
    static func logs() async throws {
        let root = try folder(DiagnosticLog.directory.deletingLastPathComponent(), "TideDiagnostics")
        let expired = try file(root, "app-\(UUID().uuidString).jsonl", age: 8 * 86400)
        let malformed = try file(root, "share-invalid.jsonl")
        let giant = try file(root, "app-\(UUID().uuidString).jsonl", size: 0)
        let handle = try FileHandle(forWritingTo: giant)
        try handle.truncate(atOffset: UInt64(DiagnosticLog.maximumBytes) + 1)
        try handle.close()
        for _ in 0..<135 { _ = try file(root, "share-\(UUID().uuidString).jsonl") }
        await DiagnosticLog.maintain()
        let names = try fm.contentsOfDirectory(atPath: root.path)
        precondition(!exists(giant), "Oversized log retained")
        precondition(!exists(expired), "Expired log retained")
        precondition(!exists(malformed), "Invalid log name retained")
        precondition(names.count <= 128, "Package limit exceeded, retained \(names.count)")
        let cleared = await DiagnosticLog.clear()
        precondition(cleared, "Initial log cleanup failed")
        for number in 1...6 {
            DiagnosticLog.record(.systemDiagnostic, count: number, systemReport: Data(repeating: 55, count: 3_050_000))
            await DiagnosticLog.maintain()
        }
        let packages = await DiagnosticLog.packages()
        precondition(packages.count >= 2, "Missing rotated logs, found \(packages.count)")
        let total = packages.reduce(0) { $0 + $1.bytes }
        precondition(total <= DiagnosticLog.maximumBytes, "Log budget exceeded, retained \(total) bytes")
        let rows = await DiagnosticLog.entries()
        precondition(rows.first?.count == 6, "Newest diagnostic missing, retained \(rows.count) entries")
        precondition(rows.count < 6, "Expired diagnostic rows visible, retained \(rows.count)")
        _ = try file(root, ".incomplete")
        let finalClear = await DiagnosticLog.clear()
        let after = try fm.contentsOfDirectory(atPath: root.path)
        precondition(finalClear, "Final log cleanup reported failure")
        precondition(after.isEmpty, "Final log cleanup left \(after.count) files")
        print("PASS: oversized and stale logs, package count, rotation, 20 MB total and incomplete-file cleanup")
    }
    static func adaptiveLogs() async throws {
        typealias Retention = DiagnosticLog.Retention
        let mib: Int64 = 1 << 20
        let normal = Retention(headroom: 256 * mib)
        let low = Retention(headroom: 64 * mib)
        let critical = Retention(headroom: 64 * mib - 1)
        let unknown = Retention(headroom: nil)
        precondition(normal.writable && normal.bytes == 20_000_000 && normal.days == 7)
        precondition(low.writable && low.bytes == 8_000_000 && low.days == 3)
        precondition(!critical.writable && critical.bytes == 2_000_000 && critical.days == 1)
        precondition(!unknown.writable && unknown.days == 7 && unknown.bytes == normal.bytes)
        let root = DiagnosticLog.directory
        let old = try file(root, "app-\(UUID().uuidString).jsonl", age: 4 * 86400)
        let recent = try file(root, "share-\(UUID().uuidString).jsonl", age: 2 * 86400)
        await DiagnosticLog.maintain(policy: normal)
        precondition(exists(old) && exists(recent))
        await DiagnosticLog.maintain(policy: low)
        precondition(!exists(old) && exists(recent))
        await DiagnosticLog.maintain(policy: critical)
        precondition(!exists(recent))
        let packages = try (1...9).map { i in
            try file(root, "share-\(UUID().uuidString).jsonl", size: 950000, age: Double(i))
        }
        await DiagnosticLog.maintain(policy: low)
        precondition(packages.prefix(6).allSatisfy(exists) && !packages.dropFirst(6).contains(where: exists))
        let next = try file(root, "app-\(UUID().uuidString).jsonl", size: 950000)
        await DiagnosticLog.maintain(policy: low)
        precondition(exists(next) && packages.prefix(6).allSatisfy(exists))
        await DiagnosticLog.maintain(policy: critical)
        precondition(exists(next) && !packages.contains(where: exists))
        let cleared = await DiagnosticLog.clear()
        precondition(cleared)
        print("PASS: adaptive log age, pressure floors, newest packages and 75 percent low watermark")
    }
    static func main() async throws {
        try fm.createDirectory(at: Space.folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: Space.folder) }
        try thumbnails()
        try thumbnailFormats()
        try stagedReplacement()
        try adaptiveThumbnails()
        try publication()
        try history()
        try scratch()
        try retiredStreams()
        try links()
        try await logs()
        try await adaptiveLogs()
    }
}
