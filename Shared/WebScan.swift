import Foundation

enum WebConcurrency {
    static let maximum=12
    static var workers:Int {
        #if canImport(UIKit)
        let configured=Space.defaults.object(forKey:"web.workers") as? Int ?? 4
        return min(maximum,max(1,configured))
        #else
        return 4
        #endif
    }
    static var documentBytes:Int {
        #if MAIN_APP || !canImport(UIKit)
        return 12*1024*1024
        #else
        return 4*1024*1024
        #endif
    }
    static var documentWorkers: Int {
        #if MAIN_APP || !canImport(UIKit)
        return min(4, workers)
        #else
        return 1
        #endif
    }
    /// Only create a task when a slot opens. Results retain their source order.
    static func ordered<Input:Sendable,Output:Sendable>(_ input:[Input],workers:Int,
        operation:@escaping @Sendable (Input)async throws->Output)async throws->[Output] {
        guard !input.isEmpty else{return []}
        return try await withThrowingTaskGroup(of:(Int,Output).self){group in
            var next=0
            func submit(_ i:Int) {
                group.addTask {
                    try Task.checkCancellation()
                    return (i,try await operation(input[i]))
                }
            }
            while next<min(input.count,maximum,max(1,workers)) {submit(next);next+=1}
            var results=[(Int,Output)]()
            while let pair=try await group.next() {
                try Task.checkCancellation()
                results.append(pair)
                if next<input.count {submit(next);next+=1}
            }
            return results.sorted{$0.0<$1.0}.map{$0.1}
        }
    }
}

enum ExpandedWeb {
    typealias PreviewUpdate = @Sendable (Post) async ->Void
    static func extract(_ page:Resolver.Page,site:Site)->Post {
        var catalog=WebCatalog(url:page.url)
        catalog.scan(page)
        var p=catalog.result();p.site=site
        return p
    }

    static func resolve(_ page:Resolver.Page,preview:Bool=false)async throws->Post {
        if let ref=WebLink.stream(page.url,type:page.mime) ??
            (page.body.hasPrefix("#EXTM3U") ? StreamRef(kind:.hls):nil) {
            let asset=Resource(kind:.video,urls:[page.url],tag:ref.label,videoGroup:page.url.absoluteString,stream:ref)
            do {
                let rows=try variants(page,seed:asset)
                return Post(source:page.url,site:.web,title:page.url.lastPathComponent,videos:rows,generatedTitle:true)
            }catch let e as StreamIssue {
                return Post(source:page.url,site:.web,title:page.url.lastPathComponent,warning:tr(e.rawValue),generatedTitle:true)
            }
        }
        var catalog=WebCatalog(url:page.url)
        catalog.scan(page)
        if preview {
            var initial=catalog.result()
            // Do not send a playlist straight to the MP4 downloader. Resolve
            // potentially many playlists concurrently after the first screen.
            initial.webScan?.pending=catalog.dependencies
            let deferred=initial.videos.filter{$0.stream != nil}
            initial.webScan?.deferred=deferred
            initial.videos.removeAll{$0.stream != nil}
            return initial
        }
        return try await finish(catalog)
    }
    static func supplement(_ post:Post,update:PreviewUpdate?=nil)async throws->Post {
        guard let info=post.webScan,info.hasPending else{return post}
        var seeded=post
        seeded.videos.append(contentsOf:info.deferred)
        seeded.webScan?.deferred=[]
        return try await finish(WebCatalog(seeded),skipKnown:post,update:update)
    }
    /// A lone illustrated link in the same directory is a common landing-page
    /// gallery. Keep ordinary navigation, queries and further links opt-in.
    static func gallery(_ post:Post,enabled:Bool)async throws->Post {
        guard enabled,let info=post.webScan,!info.expanded,info.related.count==1,
              info.linkedGallery==info.related.first else{return post}
        return try await related(post)
    }
    static func restoreGallery(_ post:Post,previous:Post?)async throws->Post {
        guard let old=previous,let oldScan=old.webScan,post.webScan != nil else{return post}
        var updated=post
        if oldScan.expanded,post.webScan?.related.isEmpty==false {
            updated=try await related(post)
        }
        // Keep media that appeared only after rendering. A fresh silent pass
        // may add newer links, and the user can recheck expired addresses.
        if oldScan.dynamic {
            var catalog=WebCatalog(updated)
            for image in old.images where image.origin == .dynamic {
                catalog.image(image.urls,origin:.dynamic,w:image.w,h:image.h)
            }
            updated=catalog.result()
            var known=Set(updated.videos.map{($0.urls.first?.absoluteString ?? "")+"|"+($0.stream?.rendition ?? "")})
            for video in old.videos where video.origin == .dynamic {
                guard updated.images.count + updated.videos.count < WebLimits.media else { break }
                guard let url = video.urls.first, WebLink.accepts(url, as: .video) else { continue }
                let key=(video.urls.first?.absoluteString ?? "")+"|"+(video.stream?.rendition ?? "")
                if known.insert(key).inserted {updated.videos.append(video)}
            }
        }
        if !updated.images.isEmpty || !updated.videos.isEmpty {updated.warning=nil}
        return updated
    }
    static func related(_ post:Post)async throws->Post {
        var catalog=WebCatalog(post,scope:.related)
        catalog.seedRelated()
        return try await finish(catalog,skipKnown:post)
    }
    private static func variants(_ page:Resolver.Page,seed:Resource)throws->[Resource] {
        switch seed.stream?.kind {
        case .hls:return try HLS.variants(page,seed:seed)
        case .dash:return try DASH.variants(page,seed:seed)
        default:return [seed]
        }
    }
    private static func finish(_ initial:WebCatalog,skipKnown:Post?=nil,update:PreviewUpdate?=nil)async throws->Post {
        var catalog=initial
        let origin=catalog.post.source
        let existing=Set((skipKnown?.videos ?? []).map(\.id))
        let workers=WebConcurrency.documentWorkers
        let budget = WebReadBudget(consumed: catalog.info.supplementalBytes)
        var index=0,last=ContinuousClock.now
        while index<catalog.dependencies.count {
            try Task.checkCancellation()
            guard budget.remaining > 0 else {
                catalog.info.omitted += catalog.dependencies.count - index
                break
            }
            let jobs=Array(catalog.dependencies[index...].prefix(workers))
            index+=jobs.count
            for job in jobs { catalog.info.fetched.insert(job.url) }
            // Fetch and parse in the child tasks. Only the ordered merge is serial.
            let results:[WebCatalog?]=try await WebConcurrency.ordered(jobs,workers:workers){job in
                let limit = (job.mode == .script || job.mode == .css ? 2 : 4) * 1024 * 1024
                guard let page=try? await WebNetwork.read(job.url,limit:limit,timeout:6,localOnly:job.mode != .css,budget:budget) else{return nil}
                try Task.checkCancellation()
                var part=WebCatalog(url:origin)
                if page.mime.hasPrefix("image/") {part.image([page.url],origin:.embed)}
                else if page.mime.hasPrefix("video/") {part.video(page.url,origin:.embed)}
                else if (job.mode == .script || job.mode == .css) && page.mime.contains("html"){return nil}
                else {part.scan(page,mode:job.mode,depth:job.depth)}
                return part
            }
            catalog.info.supplementalBytes = budget.consumed
            for result in results {
                try Task.checkCancellation()
                if let result {catalog.merge(result)}else{catalog.info.omitted+=1}
            }
            if let update,ContinuousClock.now-last > .milliseconds(600) {
                var frame=catalog.result()
                frame.videos.removeAll{$0.stream != nil && !existing.contains($0.id)}
                frame.webScan?.pending=Array(catalog.dependencies.dropFirst(index))
                frame.webScan?.deferred=catalog.post.videos.filter{$0.stream != nil && !existing.contains($0.id)}
                await update(frame);last=ContinuousClock.now
            }
        }
        return try await expand(catalog.result(),skipKnown:skipKnown,update:update)
    }
    static func expand(_ input:Post,skipKnown:Post?=nil,update:PreviewUpdate?=nil)async throws->Post {
        var post=input
        var info=input.webScan ?? WebSummary()
        let old=Set((skipKnown?.videos ?? []).map(\.id))
        let budget = WebReadBudget(consumed: info.supplementalBytes)
        let requested = post.videos.filter{$0.stream != nil && !old.contains($0.id)}
        let candidates = Array(requested.prefix(max(0, WebLimits.manifests - info.manifestReads)))
        info.omitted += requested.count - candidates.count
        var available = max(0, WebLimits.media - post.images.count - (post.videos.count - requested.count))
        var expanded=[UUID:[Resource]]()
        // Do not resolve the same manifest once per duplicate DOM node.
        let workers=WebConcurrency.documentWorkers
        var last=ContinuousClock.now
        for start in stride(from:0,to:candidates.count,by:workers) {
            try Task.checkCancellation()
            guard budget.remaining > 0, available > 0 else {
                info.omitted += candidates.count - start
                break
            }
            let queue=Array(candidates[start...].prefix(workers))
            info.manifestReads += queue.count
            let results:[(UUID,[Resource],StreamIssue?)]=try await WebConcurrency.ordered(queue,workers:workers){video in
                guard let link=video.urls.first else{return (video.id,[],.invalid)}
                do {
                    let page=try await WebNetwork.read(link,limit:4*1024*1024,timeout:6,budget:budget)
                    return (video.id,try variants(page,seed:video),nil)
                } catch {
                    if !Task.isCancelled {
                        DiagnosticLog.record(.resolveWarning,code:(error as NSError).code,trace:input.id,
                            fields:TracePrivacy.endpoint(link).merging(RequestTrace.error(error)){$1}.merging([
                                "stage":"web.manifest","reason":(error as? StreamIssue)?.rawValue ?? "read_failed"
                            ]){$1})
                    }
                    return (video.id,[],(error as? StreamIssue) ?? .invalid)
                }
            }
            for (index,result) in results.enumerated() {
                let (id,choices,issue)=result
                if let issue,let url=queue[index].urls.first,info.rejected.insert(url).inserted {
                    if issue == .protected || issue == .unsupported {info.protectedStreams+=1}
                    else {info.unresolvedStreams+=1}
                }
                let accepted = min(choices.count, available)
                expanded[id] = Array(choices.prefix(accepted))
                available -= accepted
                info.omitted += choices.count - accepted
            }
            info.supplementalBytes = budget.consumed
            if let update,ContinuousClock.now-last > .milliseconds(700) {
                var frame=post
                frame.webScan=info
                frame.webScan?.deferred=Array(candidates.dropFirst(start+queue.count))
                frame.videos=post.videos.flatMap{v in
                    v.stream==nil || old.contains(v.id) ? [v]:(expanded[v.id] ?? [])
                }
                await update(frame);last=ContinuousClock.now
            }
        }
        try Task.checkCancellation()
        var known=Set<String>()
        post.videos=post.videos.flatMap{r -> [Resource] in
            if r.stream==nil || old.contains(r.id){return [r]}
            return expanded[r.id] ?? []
        }.filter{r in
            guard let u=r.urls.first else{return false}
            return known.insert(u.absoluteString+"|"+(r.stream?.rendition ?? "")).inserted
        }
        if post.images.isEmpty && post.videos.isEmpty && info.protectedStreams==0 && !post.hasCaption {
            post.warning=tr("页面没有静态媒体，可打开网页扫描动态内容。")
        }else if post.warning==tr("页面没有静态媒体，可打开网页扫描动态内容。"){post.warning=nil}
        post.webScan=info
        return post
    }

    struct Verification {
        var post:Post
        var removed:Int
        var unknown:Int
    }
    static func verify(_ input:Post,progress:@escaping @Sendable(Int,Int)async->Void)async throws->Verification {
        var seen=Set<URL>()
        var entries = [(URL, Kind)]()
        for row in (input.images + input.videos).prefix(WebLimits.media) {
            for url in row.urls.prefix(WebLimits.alternatives) where seen.insert(url).inserted {
                entries.append((url, row.kind))
                if entries.count >= WebLimits.references { break }
            }
            if entries.count >= WebLimits.references { break }
        }
        var failed=Set<URL>(),unknown=0,done=0
        await progress(0,entries.count)
        let workers=WebConcurrency.workers
        for i in stride(from:0,to:entries.count,by:workers*2){
            let jobs=Array(entries[i...].prefix(workers*2))
            let results=try await WebConcurrency.ordered(jobs,workers:workers){entry in
                (entry.0,await WebNetwork.check(entry.0,kind:entry.1))
            }
            for (u,status) in results {
                if status==false {failed.insert(u)}
                else if status==nil {unknown+=1}
                done+=1
            }
            await progress(done,entries.count)
        }
        try Task.checkCancellation()
        func available(_ item:Resource)->Resource? {
            var copy=item
            copy.urls.removeAll{failed.contains($0)}
            if let url=copy.preview,failed.contains(url){copy.preview=nil}
            return copy.urls.isEmpty ? nil:copy
        }
        var updated=input
        updated.webScan?.rejected.formUnion(failed)
        updated.images=input.images.compactMap(available)
        updated.videos=input.videos.compactMap(available)
        return Verification(post:updated,removed:failed.count,unknown:unknown)
    }
}

enum StreamLoader {
    static func plan(_ asset:Resource)async throws->StreamPlan {
        guard let link=asset.urls.first,let ref=asset.stream else{throw StreamIssue.invalid}
        let page=try await WebNetwork.read(link)
        switch ref.kind {
        case .dash:return try DASH.plan(page,ref:ref)
        case .hls:
            let main=try HLS.media(page)
            var audio=[StreamSlice]()
            if let url=ref.audio {audio=try HLS.media(await WebNetwork.read(url,limit:WebConcurrency.documentBytes))}
            return try StreamPlan(video:main,sound:audio).validated()
        }
    }
}
