import Foundation

/// A snapshot of the finished rows selected by the user. A row can become
/// stale while a dialog is open, so saveExisting verifies its generation.
struct QueueBatch {
    let items: [Transfer]

    init(items: [Transfer]) {
        var seen = Set<UUID>()
        self.items = items.filter { $0.phase == .finished && seen.insert($0.id).inserted }
    }

    /// Never substitute a source URL, unmuxed stream or partial Live Photo.
    private static func product(_ item: Transfer) -> [URL] {
        let urls = item.asset.kind == .live ? [item.resultURL, item.file("paired.mov")] : [item.resultURL]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        for url in urls {
            guard url.deletingLastPathComponent().standardizedFileURL.path == item.folder.standardizedFileURL.path,
                  let info = try? url.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) > 0,
                  FileManager.default.isReadableFile(atPath: url.path) else { return [] }
        }
        return urls
    }

    /// Original file URLs for local use. For sharing use prepareShare(), since
    /// photos from different rows can all have the same filename.
    var files: [URL] { items.flatMap(Self.product) }

    func duplicates() async -> Set<UUID> {
        await AlbumDuplicates.matchingTransfers(items)
    }

    @MainActor
    func save(to center: Transfers, skipping: Set<UUID>, onFailure: (UUID) -> Void = { _ in }, progress: (Int, Int) -> Void) async -> (saved: Int, failed: Int) {
        let pending = items.filter { !skipping.contains($0.id) }
        var saved = 0, failed = 0
        progress(0, pending.count)
        for item in pending {
            guard !Task.isCancelled else { break }
            do {
                try await center.saveExisting(item)
                saved += 1
            } catch {
                // A stale row also throws CancellationError. Only stop the
                // rest of the batch if the caller actually cancelled its task.
                if Task.isCancelled { break }
                failed += 1
                onFailure(item.id)
            }
            progress(saved + failed, pending.count)
        }
        return (saved, failed)
    }

    /// Materialize only on a share action. A copy on APFS can share storage
    /// with its source without letting a receiver edit the original in place.
    func prepareShare() async throws -> QueueExport {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { () throws -> QueueExport in
            let fm = FileManager.default
            let id = UUID()
            let root = URL.temporaryDirectory.appendingPathComponent("TideExports", isDirectory: true)
            let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                var files = [URL]()
                guard !items.isEmpty else { throw Problem("本机文件不完整，请重新下载。") }
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    let originals = Self.product(item)
                    guard !originals.isEmpty else { throw Problem("本机文件不完整，请重新下载。") }
                    // One stem per selected row keeps both Live Photo resources together.
                    let stem = String(format: "Tide-%04ld-", index + 1) + String(id.uuidString.prefix(8))
                    for original in originals {
                        try Task.checkCancellation()
                        let file = folder.appendingPathComponent(stem).appendingPathExtension(original.pathExtension)
                        try fm.copyItem(at: original, to: file)
                        files.append(file)
                    }
                }
                try Task.checkCancellation()
                return QueueExport(id: id, folder: folder, files: files)
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }
}

/// Retain until the system share sheet finishes or is dismissed.
final class QueueExport: Identifiable, Sendable {
    private static let disposal = DispatchQueue(label: "app.raysec.tide.export-cleanup", qos: .utility)
    let id: UUID
    let files: [URL]
    private let folder: URL
    fileprivate init(id: UUID, folder: URL, files: [URL]) {
        self.id = id
        self.folder = folder
        self.files = files
    }
    func cleanup() {
        let directory = folder
        Self.disposal.async {
            try? FileManager.default.removeItem(at: directory)
        }
    }
    deinit { cleanup() }
}
