import Foundation

/// Only these categories belong in Files. The shared database, active
/// transfers and credentials never cross into the user-editable directory.
enum LocalFiles {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let caches = documents.appendingPathComponent("缓存", isDirectory: true)
    static let logs = documents.appendingPathComponent("日志", isDirectory: true)
    static let backups = documents.appendingPathComponent("记录备份", isDirectory: true)
    static let pairs = caches.appendingPathComponent("TidePaired", isDirectory: true)
    static func scratch(_ name: String) -> URL {
        let parent = name == "TidePictures" || name == "TideMovies" ? caches : FileManager.default.temporaryDirectory
        return parent.appendingPathComponent(name, isDirectory: true)
    }

    private static func child(_ url: URL, disposable: Bool) throws {
        let fm = FileManager.default
        if !StorageMaintenance.directory(url) {
            do { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
            catch { guard StorageMaintenance.directory(url) else { throw error } }
        }
        guard StorageMaintenance.directory(url) else { throw CocoaError(.fileWriteNoPermission) }
        #if os(iOS)
        if disposable {
            var path = url
            let values = try path.resourceValues(forKeys: [.isExcludedFromBackupKey])
            if values.isExcludedFromBackup != true {
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try path.setResourceValues(flags)
            }
        }
        #endif
    }

    static func prepare(_ root: URL) throws {
        guard StorageMaintenance.directory(documents) else { throw CocoaError(.fileWriteNoPermission) }
        switch root {
        case caches, logs, backups: try child(root, disposable: root != backups)
        case pairs, scratch("TideMovies"), scratch("TidePictures"):
            try child(caches, disposable: true)
            try child(root, disposable: true)
        default: throw CocoaError(.fileWriteNoPermission)
        }
    }

    /// A Files user can replace a folder while the app is suspended. Check
    /// each boundary again before reading from it or starting cleanup.
    static func accessible(_ root: URL) -> Bool {
        guard StorageMaintenance.directory(documents) else { return false }
        if root == logs || root == backups || root == caches { return StorageMaintenance.directory(root) }
        guard [pairs, scratch("TidePictures"), scratch("TideMovies")].contains(root) else { return false }
        return StorageMaintenance.directory(caches) && StorageMaintenance.directory(root)
    }

    static func isPreviewFile(_ name: String, paired: Bool) -> Bool {
        if name.hasSuffix(".partial"), UUID(uuidString: String(name.dropLast(8))) != nil { return true }
        if paired { return ["image", "video", "still.jpg", "paired.mov", "still.jpg.building.jpg", "paired.mov.building.mov"].contains(name) }
        if name.utf8.count == 2, name.first == "s", let digit = name.utf8.last, (48...57).contains(digit) { return true }
        return [".lease", "preview", "preview.mp4", "sound.m4a", "preview.mov", "preview.mov.building.mov",
                "clip.mp4", "clip.mov", "clip.ts"].contains(name)
    }

    static let assemblyFiles: Set<String> = ["primary.mp4", "remuxed.mp4", "audio.m4a", "remuxed.m4a",
                                              "audio.aac", "merged.mov", "merged.mov.building.mov"]
    static func ownsAssembly(_ folder: URL) -> Bool {
        guard folder.lastPathComponent == "assembly", StorageMaintenance.directory(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              names.count <= assemblyFiles.count else { return false }
        return names.allSatisfy { assemblyFiles.contains($0) &&
            StorageMaintenance.Stamp(folder.appendingPathComponent($0)) != nil }
    }

    /// A user-created subdirectory or an unrelated document is never part of
    /// a cache lease. Refuse recursive removal if any entry is unfamiliar.
    static func ownedPreview(_ folder: URL, paired: Bool) -> Bool {
        let root = folder.deletingLastPathComponent()
        guard accessible(root), StorageMaintenance.directory(folder),
              let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              files.count <= 24 else { return false }
        if paired {
            guard root.lastPathComponent == "TidePaired", StorageMaintenance.digest(folder.lastPathComponent) else { return false }
        } else {
            guard ["TideMovies","TidePictures"].contains(root.lastPathComponent),
                  UUID(uuidString:folder.lastPathComponent) != nil, files.contains(".lease") else { return false }
        }
        return files.allSatisfy { name in
            let file = folder.appendingPathComponent(name)
            if !paired, name == "assembly", root.lastPathComponent == "TideMovies" { return ownsAssembly(file) }
            return isPreviewFile(name, paired: paired) && StorageMaintenance.Stamp(file) != nil
        }
    }
}
