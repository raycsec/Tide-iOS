import Foundation

enum ExpandedWeb {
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
                return Post(source:page.url,site:.web,title:page.url.lastPathComponent,videos:rows)
            }catch let e as StreamIssue {
                return Post(source:page.url,site:.web,title:page.url.lastPathComponent,warning:tr(e.rawValue))
            }
        }
        var catalog=WebCatalog(url:page.url)
        catalog.scan(page)
        if preview && !catalog.dependencies.isEmpty {
            // Do not block the first screen on external CSS, frame and script requests.
            // The originating HTML and its metadata are never downloaded twice.
            var initial=catalog.result()
            initial.webScan?.pending=catalog.dependencies
            initial=try await expand(initial)
            return initial
        }
        return try await finish(catalog)
    }
    static func supplement(_ post:Post)async throws->Post {
        guard post.webScan?.pending.isEmpty==false else{return post}
        return try await finish(WebCatalog(post),skipKnown:post)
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
    private static func finish(_ initial:WebCatalog,skipKnown:Post?=nil)async throws->Post {
        var catalog=initial
        var index=0,bytes=0
        let deadline=ContinuousClock.now.advanced(by:.seconds(11))
        // Bounded batches avoid spawning a task per URL on very large pages.
        while index<catalog.dependencies.count {
            try Task.checkCancellation()
            guard bytes<16*1024*1024,ContinuousClock.now<deadline else{catalog.info.clipped=true;break}
            let jobs=Array(catalog.dependencies[index...].prefix(5))
            index+=jobs.count
            let replies=await withTaskGroup(of:(Int,Resolver.Page?).self){group in
                for (idx,job) in jobs.enumerated() {
                    group.addTask {
                        let limit=job.mode == .script ? 786432:1_572_864
                        return (idx,try? await WebNetwork.read(job.url,limit:limit,timeout:4,localOnly:job.mode != .css))
                    }
                }
                var pages=[(Int,Resolver.Page?)]()
                for await page in group {pages.append(page)}
                return pages.sorted{$0.0<$1.0}
            }
            for (i,reply) in replies {
                try Task.checkCancellation()
                guard let page=reply else{catalog.info.omitted+=1;continue}
                let job=jobs[i]
                bytes+=page.body.utf8.count
                guard bytes<=16*1024*1024 else{catalog.info.clipped=true;break}
                if page.mime.hasPrefix("image/") {catalog.image([page.url],origin:.embed)}
                else if page.mime.hasPrefix("video/") {catalog.video(page.url,origin:.embed)}
                else if (job.mode == .script || job.mode == .css) && page.mime.contains("html"){catalog.info.omitted+=1;continue}
                else {catalog.scan(page,mode:job.mode,depth:job.depth)}
                catalog.info.documents+=1
            }
        }
        return try await expand(catalog.result(),skipKnown:skipKnown)
    }
    static func expand(_ input:Post,skipKnown:Post?=nil)async throws->Post {
        var post=input
        var info=input.webScan ?? WebSummary()
        let old=Set((skipKnown?.videos ?? []).map(\.id))
        let candidates=post.videos.filter{$0.stream != nil && !old.contains($0.id)}
        var expanded=[UUID:[Resource]]()
        // Do not resolve the same manifest once per duplicate DOM node.
        let queue=Array(candidates.prefix(48))
        if candidates.count>queue.count {info.clipped=true}
        for start in stride(from:0,to:queue.count,by:4) {
            try Task.checkCancellation()
            await withTaskGroup(of:(UUID,[Resource],StreamIssue?).self){group in
                for video in queue[start...].prefix(4) {
                    group.addTask {
                        guard let link=video.urls.first else{return (video.id,[],.invalid)}
                        do {
                            let page=try await WebNetwork.read(link,timeout:5)
                            return (video.id,try variants(page,seed:video),nil)
                        } catch {return (video.id,[],(error as? StreamIssue) ?? .invalid)}
                    }
                }
                for await (id,choices,issue) in group {
                    if issue == .protected || issue == .unsupported {info.protectedStreams+=1}
                    else if issue != nil {info.unresolvedStreams+=1}
                    expanded[id]=choices
                }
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
        if post.images.isEmpty && post.videos.isEmpty && info.protectedStreams==0 {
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
        let entries=(input.images+input.videos).flatMap{r in r.urls.map{($0,r.kind)}}
            .filter{seen.insert($0.0).inserted}
        var failed=Set<URL>(),unknown=0,done=0
        await progress(0,entries.count)
        for i in stride(from:0,to:entries.count,by:4){
            try Task.checkCancellation()
            await withTaskGroup(of:(URL,Bool?).self){group in
                for (url,kind) in entries[i...].prefix(4) {
                    group.addTask{(url,await WebNetwork.check(url,kind:kind))}
                }
                for await (u,status) in group {
                    if status==false {failed.insert(u)}
                    else if status==nil {unknown+=1}
                    done+=1
                }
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
            if let url=ref.audio {audio=try HLS.media(await WebNetwork.read(url))}
            return try StreamPlan(video:main,sound:audio).validated()
        }
    }
}
