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
    static func history() throws {
        let details = try folder(Space.folder, "Details")
        let keep = try file(details, String(repeating: "a", count: 64) + ".json", age: 30 * 86400)
        let stale = try file(details, String(repeating: "b", count: 64) + ".json", age: 2 * 86400)
        let recent = try file(details, String(repeating: "e", count: 64) + ".json", age: 10)
        let unknown = try file(details, "user.json", age: 3 * 86400)
        let lock = NSLock()
        StorageMaintenance.trimSnapshots(in: details, keeping: [keep.lastPathComponent], lock: lock) { false }
        precondition(exists(stale))
        StorageMaintenance.trimSnapshots(in: details, keeping: [keep.lastPathComponent], lock: lock) { true }
        precondition(lock.try())
        lock.unlock()
        precondition(!exists(stale) && [keep, recent, unknown].allSatisfy(exists))
        print("PASS: index replacement, orphan grace period and retention of valid history")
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
    static func main() async throws {
        try fm.createDirectory(at: Space.folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: Space.folder) }
        try thumbnails()
        try history()
        try scratch()
        try links()
        try await logs()
    }
}
