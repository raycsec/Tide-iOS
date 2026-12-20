import Foundation

/// Snapshot the user's selection before awaiting PhotoKit or a confirmation.
/// One decision covers the full batch, including all parts of a Live Photo.
struct DownloadBatch {
    let items:[Resource]
    let duplicates:Set<UUID>
    var duplicateCount:Int {items.lazy.filter{duplicates.contains($0.id)}.count}
    var newCount:Int {items.count-duplicateCount}

    static func checked(_ items:[Resource],post:Post)async->Self {
        let ids=await AlbumDuplicates.matchingIDs(in:items,post:post)
        return Self(items:items,duplicates:ids)
    }
    func selected(keepDuplicates:Bool)->[Resource] {
        keepDuplicates ? items : items.filter{!duplicates.contains($0.id)}
    }
}
