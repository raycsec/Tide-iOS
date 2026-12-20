import Foundation

/// Snapshot the user's selection before awaiting PhotoKit or a confirmation.
/// One decision covers the full batch, including all parts of a Live Photo.
struct DownloadBatch {
    let items:[Resource]
    let duplicates:Set<UUID>
    var duplicateCount:Int {items.lazy.filter{duplicates.contains($0.id)}.count}
    var newCount:Int {items.count-duplicateCount}

    // Re-evaluate at commit too. A shortcut may add a task while an album
    // confirmation is open. A paused item must never start a second copy.
    static func available(_ items:[Resource],post:Post,queue:[Transfer])->[Resource] {
        var seen=Set(queue.lazy.filter{$0.active || $0.phase == .paused}.map(\.contentIdentity))
        return items.filter { item in
            let probe=Transfer(title:post.title,site:post.site,asset:item,album:false,retries:0,source:post.source)
            return seen.insert(probe.contentIdentity).inserted
        }
    }

    static func checked(_ items:[Resource],post:Post)async->Self {
        let ids=await AlbumDuplicates.matchingIDs(in:items,post:post)
        return Self(items:items,duplicates:ids)
    }
    func selected(keepDuplicates:Bool)->[Resource] {
        keepDuplicates ? items : items.filter{!duplicates.contains($0.id)}
    }
}
