import Foundation

@main struct RecordPickerStartTest {
    static func main() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let backups = parent.appendingPathComponent("记录备份", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        let accessible: (URL) -> Bool = { url in
            let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return v?.isDirectory == true && v?.isSymbolicLink == false
        }
        func hint(_ url: URL, used: Bool = false) -> URL? {
            RecordPickerStart.initialDirectory(hasDelivered: used, ownBackups: url, accessible: accessible)
        }
        precondition(hint(backups) == nil, "Do not create a folder merely to open a picker")
        try fm.createDirectory(at: backups, withIntermediateDirectories: false)
        precondition(hint(backups) == backups)
        precondition(hint(backups, used: true) == nil, "Respect Files’ last location")
        let regular = backups.appendingPathComponent("test.tidebackup")
        try Data("sentinel".utf8).write(to: regular)
        precondition(hint(regular) == nil)
        let link = parent.appendingPathComponent("link", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: backups)
        precondition(hint(link) == nil)
        let unchanged = try Data(contentsOf: regular)
        precondition(unchanged == Data("sentinel".utf8))
        precondition(hint(URL(string: "https://example.org/files/")!) == nil)
        print("PASS optional first-use native backup-folder hint: valid, missing, previously selected, regular, symlink, unrelated scheme, unchanged file")
    }
}
