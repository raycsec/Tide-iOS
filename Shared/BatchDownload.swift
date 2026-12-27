import Foundation

/// Build candidate transfers once. Query PhotoKit once for all sources. While
/// the confirmation sheet is open another window or a Shortcut may queue media.
struct BatchDownload {
    let tasks:[Transfer]
    let duplicates:Set<UUID>
    let needsPermission:Bool
    var newCount:Int {tasks.count-duplicates.count}
    var needsDecision:Bool {needsPermission || !duplicates.isEmpty}

    static func available(_ tasks:[Transfer],in queue:[Transfer])->[Transfer] {
        var occupied=Set(queue.lazy.filter{$0.active || $0.canResume}.map(\.submissionIdentity))
        return tasks.filter{occupied.insert($0.submissionIdentity).inserted}
    }
    func confirmed(keep:Bool,queue:[Transfer])->[Transfer] {
        let included=keep ? tasks:tasks.filter{!duplicates.contains($0.id)}
        return Self.available(included,in:queue)
    }
    static func prepare(_ rows:[BatchLink],media:BatchMedia,batch:String,
                        active:[Transfer],album:Bool,allowed:Bool,videoLimit:Int,format:String,retries:Int,
                        photoChoice:RedPhoto.Choice = .skip)async throws->Self {
        let begin=RequestTrace.now
        let useful=rows.filter{$0.selectable && ($0.result?.count(media) ?? 0)>0}
        // One allowance for optional format probes across the entire selection.
        // Never put an actual transfer or the album check on this deadline.
        let deadline=PhotoInspector.downloadDeadline()
        let prepared:[[Transfer]]=try await WebConcurrency.ordered(useful,workers:min(3,WebConcurrency.workers)){ row in
            guard let post=row.post else{return []}
            let choices=ShortcutMedia.select(post,kind:media.rawValue,videoLimit:videoLimit,photoChoice:photoChoice)
            let total=post.historyKeys.count
            let options=await RequestTrace.$current.withValue(post.id) {
                await PhotoInspector.prepared(choices,site:post.site,preference:format,until:deadline)
            }
            try Task.checkCancellation()
            let fields=["batch_id":batch,"batch_index":String(row.id+1),"media":media.rawValue,"photo_preference":format,"video_limit":String(videoLimit)]
            DiagnosticLog.record(.prepared,count:options.count,trace:post.id,fields:fields)
            return options.map{asset in
                Transfer(title:post.title,site:post.site,asset:asset,album:allowed,retries:RetryPolicy.count(retries),
                         source:post.source,expectedCount:total,traceID:post.id,linkBatch:batch,linkNumber:row.id+1)
            }
        }
        let combined=prepared.flatMap{$0}
        let candidates=available(combined,in:active)
        try Task.checkCancellation()
        let saved=await AlbumDuplicates.matchingTransfers(candidates)
        try Task.checkCancellation()
        DiagnosticLog.record(.operation,elapsedMS:RequestTrace.elapsed(begin),count:candidates.count,fields:[
            "operation":"batch.album_check","batch_id":batch,"duplicates":String(saved.count),
            "active_skipped":String(combined.count-candidates.count),"album_allowed":String(allowed)
        ])
        return BatchDownload(tasks:candidates,duplicates:saved,needsPermission:album && !allowed)
    }
}

extension Transfer {
    // Queue order is newest first. A later cancellation hides an older failure
    // for this shortcut. Never change which task was approved by the user.
    static func latestRetryCandidate(in queue:[Transfer],matching original:Transfer?=nil)->Transfer? {
        guard queue.contains(where:{$0.phase == .failed}) else{return nil}
        let requested=original?.submissionIdentity
        var seen=Set(queue.lazy.filter{$0.active || $0.canResume || $0.phase == .finished}.map(\.submissionIdentity))
        for row in queue where row.phase == .failed || row.phase == .cancelled {
            let key=row.submissionIdentity
            if let requested,requested != key {continue}
            guard seen.insert(key).inserted,row.phase == .failed else{continue}
            if let original {
                guard row.id==original.id,row.generation==original.generation,row.phase==original.phase else{return nil}
            }
            return row
        }
        return nil
    }

    /// A retry uses the exact original task generation, never an obsolete row
    /// or a second active copy. Bulk retry always excludes cancelled items.
    static func retryCandidates(_ selection:[Transfer],in queue:[Transfer],includeCancelled:Bool=false)->[Transfer] {
        guard !selection.isEmpty else{return []}
        let ids=Set(selection.map(\.id))
        var blockers=Set<String>()
        var eligible=[UUID:Transfer]()
        for row in queue {
            if row.active || row.canResume || row.phase == .finished {blockers.insert(row.submissionIdentity)}
            else if ids.contains(row.id) && (row.phase == .failed || (includeCancelled && row.phase == .cancelled)) {eligible[row.id]=row}
        }
        return selection.compactMap{item in
            guard let row=eligible[item.id],row.generation==item.generation,
                  row.phase==item.phase,blockers.insert(row.submissionIdentity).inserted else{return nil}
            return row
        }
    }
}
