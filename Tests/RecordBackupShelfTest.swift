import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main enum RecordBackupShelfTest {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("记录备份", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let name = "拾流记录.tidebackup"
        let file = folder.appendingPathComponent(name)
        let bytes = Data((0..<(136_000)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        let other = folder.appendingPathComponent("备份副本.TIDEBACKUP")
        try bytes.prefix(13).write(to: other)
        try Data("ignored".utf8).write(to: folder.appendingPathComponent("note.txt"))
        try Data().write(to: folder.appendingPathComponent(".hidden.tidebackup"))
        let sub = folder.appendingPathComponent("nested.tidebackup", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: false)
        try bytes.write(to: sub.appendingPathComponent("child.tidebackup"))
        let link = folder.appendingPathComponent("alias.tidebackup")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        let pipe = folder.appendingPathComponent("pipe.tidebackup")
        precondition(mkfifo(pipe.path, 0o600) == 0)
        let rows = try RecordBackupShelf.rows(in: folder)
        precondition(Set(rows.map(\.name)) == Set([name, other.lastPathComponent]))
        precondition(rows.first(where: { $0.name == name })?.size == Int64(bytes.count))
        let got = try RecordBackupShelf.localBytes(named: name, in: folder, limit: bytes.count)
        precondition(got == bytes)
        func mustFail(_ task: () throws -> Void) {
            do { try task(); fatalError("unsafe or invalid item accepted") } catch {}
        }
        for bad in [".", "..", "../" + name, ".hidden.tidebackup", "note.txt", "nested.tidebackup", "pipe.tidebackup", "alias.tidebackup"] {
            mustFail { _ = try RecordBackupShelf.localBytes(named: bad, in: folder, limit: bytes.count) }
        }
        mustFail { _ = try RecordBackupShelf.localBytes(named: name, in: folder, limit: bytes.count - 1) }
        mustFail { _ = try RecordBackupShelf.rows(in: folder, maximumScanned: 2) }
        let folderLink = root.appendingPathComponent("linked-folder", isDirectory: true)
        try fm.createSymbolicLink(at: folderLink, withDestinationURL: folder)
        mustFail { _ = try RecordBackupShelf.rows(in: folderLink) }
        mustFail { _ = try RecordBackupShelf.localBytes(named: name, in: folderLink, limit: bytes.count) }
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let path = ["我的备份", "2027"]
        let shelf = docs.appendingPathComponent("我的备份/2027", isDirectory: true)
        try fm.createDirectory(at: shelf, withIntermediateDirectories: true)
        try bytes.write(to: shelf.appendingPathComponent(name))
        try Data([9]).write(to: docs.appendingPathComponent(name))
        for n in ["缓存", "日志", ".hidden"] { try fm.createDirectory(at: docs.appendingPathComponent(n), withIntermediateDirectories: false) }
        let otherFolder = root.appendingPathComponent("unrelated", isDirectory: true)
        try fm.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        try Data([99]).write(to: otherFolder.appendingPathComponent(name))
        try fm.createSymbolicLink(at: docs.appendingPathComponent("Escape"), withDestinationURL: otherFolder)
        let listing = try RecordBackupShelf.localContents(root: docs, path: [])
        precondition(listing.folders == ["我的备份"] && listing.files.map(\.name) == [name])
        let deepListing = try RecordBackupShelf.localContents(root: docs, path: path)
        precondition(deepListing.files.map(\.name) == [name])
        let rootRead = try RecordBackupShelf.localBytes(named: name, root: docs, path: [], limit: 1)
        let deepRead = try RecordBackupShelf.localBytes(named: name, root: docs, path: path, limit: bytes.count)
        precondition(rootRead == Data([9]) && deepRead == bytes)
        for invalid in [["."], [".."], [""], ["abc/../../unrelated"], ["Escape"], ["缓存"], ["日志"], [".hidden"],
                        Array(repeating: "foo", count: 33)] {
            mustFail { _ = try RecordBackupShelf.localContents(root: docs, path: invalid) }
            mustFail { _ = try RecordBackupShelf.localBytes(named: name, root: docs, path: invalid, limit: bytes.count) }
        }
        mustFail { _ = try RecordBackupShelf.localContents(root: docs, path: [], maximumScanned: 1) }
        // Neither an intermediate nor the final folder may be replaced by
        // a link between listing and tapping a file.
        let saved = shelf.deletingLastPathComponent().appendingPathComponent("old")
        try fm.moveItem(at: shelf, to: saved)
        try fm.createSymbolicLink(at: shelf, withDestinationURL: otherFolder)
        mustFail { _ = try RecordBackupShelf.localBytes(named: name, root: docs, path: path, limit: bytes.count) }
        let originalTop = docs.appendingPathComponent("我的备份")
        let moved = docs.appendingPathComponent("moved")
        try fm.moveItem(at: originalTop, to: moved)
        try fm.createSymbolicLink(at: originalTop, withDestinationURL: moved)
        mustFail { _ = try RecordBackupShelf.localBytes(named: name, root: docs, path: ["我的备份", "old"], limit: bytes.count) }
        let deepAfter = try Data(contentsOf: moved.appendingPathComponent("old").appendingPathComponent(name))
        let rootAfter = try Data(contentsOf: docs.appendingPathComponent(name))
        precondition(deepAfter == bytes && rootAfter == Data([9]))
        let original = try Data(contentsOf: file)
        precondition(original == bytes)
        print("PASS Chinese export filename, byte/time metadata, local verified read boundary, no recursion, links, FIFOs or oversized selection; source preserved")
    }
}
