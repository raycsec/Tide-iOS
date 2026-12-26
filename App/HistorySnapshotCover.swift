import Foundation

extension HistoryCoverStore {
    /// The index and the cover can become visible before a large gallery
    /// finishes writing. Prefer the latest queued version over a stale file.
    func read(_ record: HistoryItem) -> HistoryCover? {
        guard !Task.isCancelled else { return nil }
        if let post = record.pendingSnapshot() {
            return HistoryCover(source: post.source, site: post.site, item: post.images.first ?? post.videos.first)
        }
        guard let cover = read(record.snapshotURL),
              record.matchesSnapshot(source: cover.source, site: cover.site) else { return nil }
        return cover
    }
}
