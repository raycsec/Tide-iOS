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

    func prepareShare() async throws -> QueueExport {
        let products = items.map { item -> ShareProduct in
            if item.asset.kind == .live {
                return .live(PreviewPair(still: item.resultURL, clip: item.file("paired.mov")))
            }
            return .file(item.resultURL)
        }
        return try await QueueExport.prepare(products)
    }
}
