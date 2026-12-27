import Foundation

/// Small, immutable evidence used by the storage report, recovery and the
/// live completion path. Never retain source URLs while walking the queue.
struct CompletedDownload: Sendable {
    let id: UUID
    let generation: UUID
    let names: Transfer.OutputNames
    let publication: StorageMaintenance.Publication

    init(_ row: Transfer) {
        id = row.id
        generation = row.generation
        names = row.outputNames
        publication = row.isStream ? .stream : (row.asset.kind == .video ? .video : .file)
    }

    func outputs(in folder: URL) -> [URL] {
        let main = folder.appendingPathComponent(names.result)
        return names.kind == .live ? [main,folder.appendingPathComponent("paired.mov")] : [main]
    }

    func reclaim(in root: URL, now: Date = Date()) {
        let folder = root.appendingPathComponent(id.uuidString,isDirectory:true)
        StorageMaintenance.trimCompleted(folder,outputs:outputs(in:folder),generation:generation,
            finishedPhase:Transfer.Phase.finished.rawValue,now:now,publication:publication)
    }
}

/// Reuse the existing finalization task. One actor owns file system work,
/// without an extra queue of detached tasks or a whole-container sweep.
actor DownloadCleanup {
    static let shared = DownloadCleanup()

    func finished(_ row: Transfer) async {
        guard row.phase == .finished, !row.pendingAdmission, row.plan == nil else { return }
        CompletedDownload(row).reclaim(in:Space.root)
        let asset = row.asset
        for url in asset.urls.prefix(12) { SizeHeader.invalidateRange(url) }
        // Older versions used the shared URL cache for platform pages. Drop
        // only a matching response, leaving unrelated network data alone.
        if let source = row.source, !source.isFileURL {
            URLCache.shared.removeCachedResponse(for:Resolver.request(source,site:row.site))
        }
        if asset.kind == .live { await PairCache.shared.finishedDownload(asset) }
    }
}
