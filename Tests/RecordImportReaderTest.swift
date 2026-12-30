import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main enum RecordImportReaderTest {
    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        func checkReject(_ url: URL, _ limit: Int) {
            do { _ = try RecordImportReader.bytes(at: url, limit: limit); fatalError("unexpected successful read") }
            catch { }
        }
        let picked = folder.appendingPathComponent("拾流记录.TIDEBACKUP")
        precondition(RecordImportReader.accepts(picked))
        precondition(!RecordImportReader.accepts(folder.appendingPathComponent("file.tidebackup.zip")))
        precondition(!RecordImportReader.accepts(URL(string: "https://example.invalid/sample.tidebackup")!))
        precondition(!RecordImportReader.accepts(folder.appendingPathComponent("folder.tidebackup", isDirectory: true)))
        let staged = folder.appendingPathComponent("provider-staged-UUID")
        let bytes = Data((0..<(384*1024)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: staged)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: staged.path)
        let imported = try RecordImportReader.bytes(at: staged, limit: bytes.count)
        precondition(imported == bytes)
        checkReject(staged, bytes.count - 1)
        let link = folder.appendingPathComponent("fake.tidebackup")
        try fm.createSymbolicLink(at: link, withDestinationURL: staged)
        checkReject(link, bytes.count)
        let empty = folder.appendingPathComponent("empty"); try Data().write(to: empty)
        checkReject(empty, 4096); checkReject(folder, 4096)
        let fifo = folder.appendingPathComponent("pipe")
        precondition(mkfifo(fifo.path, 0o600) == 0)
        checkReject(fifo, 4096)
        checkReject(folder.appendingPathComponent("absent"), 4096)
        print("PASS selection suffix, provider-renamed read-only source, exact cap, oversize, empty, directory, symlink, FIFO and missing file")
    }
}
