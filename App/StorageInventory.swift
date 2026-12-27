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

    // WebKit's public records identify the type of data but report no byte
    // count. Attribute only recognizable cache directories, for display only.
    // Clearing never removes a WebKit file or a sandbox directory by path.
    static func home(_ components: ArraySlice<String>) -> Self {
        guard let first = components.first else { return .unknown }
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
        case "Preferences", "Application Support", "Saved Application State": return .settings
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

struct DiskReport: Sendable {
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
