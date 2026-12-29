import Foundation

// Only this closed set can be submitted to the cleanup engine. A file
// appearing in the size report never grants permission to remove it.
enum CacheKind: String, CaseIterable, Identifiable, Sendable {
    case web, network, thumbnails, livePhotos, previews, exports, fragments, logs, stalePhotoIndex
    var id: Self { self }

    static let standard = Set(allCases).subtracting([.stalePhotoIndex])

    static func scratch(_ root: String) -> Self? {
        switch root {
        case "TideMovies", "TidePictures": return .previews
        case "TideExports": return .exports
        case StorageMaintenance.queuedRecords: return .fragments
        default: return nil
        }
    }
}

enum StorageArea: Hashable, Sendable {
    case cache(CacheKind)
    case bundle, downloads, history, details, legacy
    case taskRecords, checkpoints, photoIndex, busyThumbnails, busyFiles
    case websiteData, settings, managedCaches, systemTransfers, temporary, unknown
    case documents, backups, legacyLogs, legacyPreviews

    // WebKit's public records identify the type of data but report no byte
    // count. Attribute only recognizable cache directories, for display only.
    // Clearing never removes a WebKit file or a sandbox directory by path.
    static func home(_ components: ArraySlice<String>) -> Self {
        guard let first = components.first else { return .unknown }
        if first == "Documents" {
            return components.dropFirst().first == "记录备份" ? .backups : .documents
        }
        if first == "tmp" {
            if components.dropFirst().first == "Tide-Result-Previews" { return .busyThumbnails }
            if components.last?.hasPrefix("CFNetworkDownload_") == true { return .systemTransfers }
            return .temporary
        }
        guard first == "Library" else { return .unknown }
        let parts = components.dropFirst()
        let inCaches = parts.first == "Caches"
        if parts.contains("com.apple.nsurlsessiond") || parts.contains("com.apple.nsurlsessiond.shared") {
            return .systemTransfers
        }
        if parts.contains(where: { $0 == "WebKit" || $0 == "WebKitCache" || $0 == "com.apple.WebKit" ||
                                   $0.hasPrefix("WebKit.") || $0.hasPrefix("com.apple.WebKit.") }) {
            if parts.contains(where: { ["Cookies", "LocalStorage", "SessionStorage", "IndexedDB", "Databases",
                                         "ServiceWorkers", "ResourceLoadStatistics"].contains($0) }) {
                return .websiteData
            }
            if parts.contains(where: { ["NetworkCache", "CacheStorage", "FetchCache", "WebKitCache",
                                         "Cache.db", "fsCachedData"].contains($0) }) {
                return .cache(.web)
            }
            return inCaches ? .managedCaches : .websiteData
        }
        if inCaches { return .managedCaches }
        switch parts.first {
        case "Cookies", "HTTPStorages": return .websiteData
        case "Preferences", "Application Support", "Saved Application State", "SplashBoard",
             "Application State", "Keyboard", "Accessibility": return .settings
        default: return .unknown
        }
    }

    static func transfer(_ file: String, nested: Bool, active: Bool,
                         unfinished: Bool, disposable: Bool = false) -> Self {
        if !nested && StorageMaintenance.Thumbnail.owns(file) {
            return active ? .busyThumbnails : .cache(.thumbnails)
        }
        if !nested && (file == "task.json" || (file.hasPrefix("interrupted.") && file.hasSuffix(".json"))) {
            return .taskRecords
        }
        if disposable && !active && !unfinished &&
            ((!nested && (StorageMaintenance.isWorkFile(file) || StorageMaintenance.Publication.video.owns(file))) ||
                (nested && StorageMaintenance.Publication.stream.owns(file))) { return .cache(.fragments) }
        if !nested && StorageMaintenance.isWorkFile(file) { return .busyFiles }
        if file == "plan.json" || file == "stream-parts" || file.hasPrefix("part-") ||
            file.hasSuffix(".resume") || file.hasSuffix(".resumeData") { return .checkpoints }
        if unfinished { return .checkpoints }
        return .downloads
    }

    static func rootFile(_ name: String) -> Self {
        switch name {
        case "history.sqlite", "history.sqlite-wal", "history.sqlite-shm",
             "history.sqlite-journal", "history.ready": return .history
        case "history.json": return .legacy
        case ".quiet-results.json": return .taskRecords
        default: return .unknown
        }
    }
}

/// DirectoryEnumerator reports levels relative to its root. Resolving aliases
/// such as /private/var can change an absolute component count mid-enumeration.
struct RelativeFileRoute {
    private var names = [String]()
    mutating func visit(_ name: String, level: Int) -> ArraySlice<String>? {
        guard level > 0, level <= 128, level <= names.count + 1, !name.isEmpty,
              name != ".", name != "..", !name.contains("/") else { return nil }
        names.removeLast(names.count - level + 1)
        names.append(name)
        return names[...]
    }
}

struct DiskReport: Sendable {
    struct Unclassified: Identifiable, Sendable {
        let id: Int
        let path: String
        let bytes: Int64
    }
    private(set) var largest = [Unclassified]()
    private(set) var unknownFiles = 0
    mutating func noteUnknown(_ names: ArraySlice<String>, under parent: String, bytes: Int64) {
        guard bytes > 0 else { return }
        unknownFiles += 1
        guard largest.count < 32 || bytes > (largest.last?.bytes ?? 0) else { return }
        let parts = names.suffix(5).map { part -> String in
            let clean = part.prefix { $0 != "?" && $0 != "#" && !$0.isNewline }
            if clean.count > 64 { return String(clean.prefix(24)) + "…" + String(clean.suffix(24)) }
            return String(clean)
        }
        let path = ([parent] + parts).filter { !$0.isEmpty }.joined(separator: "/")
        let slot = largest.firstIndex { $0.bytes < bytes } ?? largest.count
        largest.insert(Unclassified(id: unknownFiles, path: path, bytes: bytes), at: slot)
        if largest.count > 32 { largest.removeLast() }
    }
    private var amounts: [StorageArea: Int64] = [:]
    var deviceFree: Int64 = 0
    var incomplete = false
    var networkInMemory = false

    subscript(_ area: StorageArea) -> Int64 { amounts[area] ?? 0 }

    mutating func add(_ area: StorageArea, _ n: Int64) {
        guard n > 0 else { return }
        amounts[area] = Self.plus(self[area], n)
    }

    // Both URLCache and the photo-reference survey describe existing files.
    // Transfer bytes between buckets instead of adding those bytes twice.
    mutating func assign(_ n: Int64, from source: StorageArea, to kind: CacheKind) {
        guard n > 0 else { return }
        let allocated = min(n, self[source])
        amounts[source] = self[source] - allocated
        add(.cache(kind), allocated)
    }

    private static func plus(_ a: Int64, _ b: Int64) -> Int64 {
        a + min(Int64.max - a, b)
    }

    var total: Int64 { amounts.values.reduce(0, Self.plus) }
    var cache: Int64 { bytes(in: Set(CacheKind.allCases)) }
    func bytes(in selection: Set<CacheKind>) -> Int64 {
        selection.reduce(0) { Self.plus($0, self[.cache($1)]) }
    }
    var available: Set<CacheKind> {
        Set(CacheKind.allCases.filter { kind in
            // WebKit can have purgeable data the app cannot measure.
            kind == .web || self[.cache(kind)] > 0 || (kind == .network && networkInMemory)
        })
    }
    func decrease(from old: DiskReport, selected: Set<CacheKind>) -> Int64 {
        max(0, old.bytes(in: selected) - bytes(in: selected))
    }
    static func bytes(_ value: Int64) -> String {
        value > 0 ? ByteCountFormatter.string(fromByteCount: value, countStyle: .file) : "0 KB"
    }
}

enum StorageWalker {
    private static let fm = FileManager.default
    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey, .fileSizeKey
    ]

    // The owner roots are normalized once. Resolve system aliases above
    // them, never follow links inside the trees or count a nested root twice.
    static func scan(_ dir: URL, skipping: Set<String> = [], report: inout DiskReport,
                             classify: (URL, ArraySlice<String>) -> StorageArea) {
        guard !Task.isCancelled else { return }
        guard StorageMaintenance.directory(dir) else {
            if fm.fileExists(atPath:dir.path) { report.incomplete = true }
            return
        }
        let canonical = dir.resolvingSymlinksInPath()
        var route = RelativeFileRoute()
        let label = dir.lastPathComponent
        let owner = UUID(uuidString:label) == nil ? label : ""
        var hadError = false
        defer { if hadError { report.incomplete = true } }
        // Don't rely on skipDescendants() advancing to a sibling. Some
        // enumerators also skip the following directory. Walk the ancestors
        // of separately counted roots one level at a time, then stream each
        // independent subtree with a single recursive enumerator.
        let ancestors = Set(skipping.flatMap { path -> [String] in
            var parent = URL(fileURLWithPath: path, isDirectory: true)
            var found = [String]()
            while parent.path.hasPrefix(canonical.path + "/") && found.count < 128 {
                parent.deleteLastPathComponent()
                found.append(parent.path)
            }
            return found
        })
        func visit(_ root: URL, depth: Int) {
            let shallow = ancestors.contains(root.path)
            let options: FileManager.DirectoryEnumerationOptions = shallow ? [.skipsSubdirectoryDescendants] : []
            guard let files = fm.enumerator(at:root,includingPropertiesForKeys:Array(keys),
                options:options, errorHandler:{ _,_ in hadError = true; return !Task.isCancelled }) else {
                hadError = true
                return
            }
            for case let url as URL in files {
                if Task.isCancelled { return }
                let level = depth + (shallow ? 1 : files.level)
                guard let parts = route.visit(url.lastPathComponent, level:level),
                      let info = try? url.resourceValues(forKeys:keys) else {
                    hadError = true
                    continue
                }
                guard info.isSymbolicLink != true else { continue }
                if info.isDirectory == true {
                    if shallow {
                        let path = url.resolvingSymlinksInPath()
                        if !skipping.contains(path.path) { visit(path, depth:level) }
                    }
                    continue
                }
                guard info.isRegularFile == true else { continue }
                let size = Int64(info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0)
                let area = classify(url, parts)
                if area == .unknown { report.noteUnknown(parts, under:owner, bytes:size) }
                report.add(area,size)
            }
        }
        visit(canonical, depth:0)
    }
}
