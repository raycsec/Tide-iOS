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
            StorageMaintenance.trimScratch(in: root) { $0.path == busy.path }
            precondition(exists(busy) && !exists(stale) && exists(unknown))
            StorageMaintenance.trimScratch(in: root) { _ in false }
            precondition(!exists(busy) && exists(unknown))
        }
        let root = try folder(Space.folder, "TideExports")
        let current = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let owner = try StorageMaintenance.ExportLease(current)
        let output = try file(current, "share.mov", age: 5 * 86400)
        let abandoned = try folder(root)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            StorageMaintenance.trimScratch(in: root) { _ in false }
        }
        precondition(exists(output) && !exists(abandoned))
        DispatchQueue.concurrentPerform(iterations: 8) { _ in owner.discard() }
        precondition(!exists(current))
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
        precondition(exists(original) && !StorageMaintenance.directory(child))
        precondition(StorageMaintenance.read(named.appendingPathComponent("thumbnail.png"), limit: 100) == nil)
        let rootLink = tasks.appendingPathComponent("TideMovies")
        let target = try folder(outside)
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: outside)
        StorageMaintenance.trimScratch(in: rootLink) { _ in false }
        precondition(exists(target))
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
        precondition(!exists(giant) && !exists(expired) && !exists(malformed) && names.count <= 128)
        let cleared = await DiagnosticLog.clear()
        precondition(cleared)
        for number in 1...6 {
            DiagnosticLog.record(.systemDiagnostic, count: number, systemReport: Data(repeating: 55, count: 3_050_000))
            await DiagnosticLog.maintain()
        }
        let packages = await DiagnosticLog.packages()
        precondition(packages.count >= 2 && packages.reduce(0) { $0 + $1.bytes } <= DiagnosticLog.maximumBytes)
        let rows = await DiagnosticLog.entries()
        precondition(rows.first?.count == 6 && rows.count < 6)
        _ = try file(root, ".incomplete")
        let finalClear = await DiagnosticLog.clear()
        let after = try fm.contentsOfDirectory(atPath: root.path)
        precondition(finalClear && after.isEmpty)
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
