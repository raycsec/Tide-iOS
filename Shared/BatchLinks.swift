import Foundation
#if canImport(Combine)
import Combine
#endif

// The view consumes changes as they arrive. No unbounded child task array, and
// one network failure never cancels the remaining links.
enum LinkWorkers {
    struct Job:Sendable {
        let index:Int
        let url:URL
    }
    @MainActor static func run<Value:Sendable>(_ jobs:[Job],limit:Int,
        begin:(Int)->Void,
        process:@escaping @Sendable (Job)async->Value,
        complete:(Int,Value)->Void)async {
        guard !jobs.isEmpty,!Task.isCancelled else{return}
        await withTaskGroup(of:(Int,Value).self){group in
            var cursor=0
            let parallel=min(jobs.count,max(1,limit))
            while cursor<parallel && !Task.isCancelled {
                let job=jobs[cursor]
                begin(job.index)
                group.addTask { (job.index,await process(job)) }
                cursor+=1
            }
            while let (index,result)=await group.next() {
                guard !Task.isCancelled else{group.cancelAll();break}
                complete(index,result)
                if cursor<jobs.count,!Task.isCancelled {
                    let job=jobs[cursor]
                    begin(job.index)
                    group.addTask { (job.index,await process(job)) }
                    cursor+=1
                }
            }
        }
    }
}

enum BatchMedia:String,CaseIterable,Identifiable {
    case all,images,live,video
    var id:String {rawValue}
    var label:String {
        switch self {
        case .all:return tr("全部媒体")
        case .images:return tr("静态图片")
        case .live:return tr("实况照片")
        case .video:return tr("视频")
        }
    }
    var symbol:String {
        switch self {
        case .all:return "square.stack"
        case .images:return "photo"
        case .live:return "livephoto"
        case .video:return "film"
        }
    }
}

struct LinkResult:Sendable {
    let post:Post?
    let identity:String
    let error:String
    let photos:Int
    let live:Int
    let videos:Int
    let hasCaption:Bool
    init(post:Post) {
        self.post=post
        self.identity=HistoryFavorites.key(HistoryItem(post))
        let liveCount=post.images.lazy.filter{$0.kind == .live || !$0.motion.isEmpty}.count
        live=liveCount;photos=post.images.count-liveCount
        videos=post.clipGroups.count
        hasCaption=post.hasCaption
        error=photos+live+videos==0 && !hasCaption ? (post.warning ?? tr("未找到可用媒体")):""
    }
    init(error:String) {
        self.error=error.isEmpty ? tr("解析失败"):error
        post=nil;identity="";photos=0;live=0;videos=0;hasCaption=false
    }
    func count(_ kind:BatchMedia)->Int {
        switch kind {
        case .all:return photos+live+videos
        case .images:return photos
        case .live:return live
        case .video:return videos
        }
    }
}

struct BatchLink:Identifiable {
    let id:Int
    var url:URL
    var result:LinkResult?
    var repeated:Int?
    var busy=false
    var picked=false
    var post:Post? {result?.post}
    var failed:Bool {result?.error.isEmpty==false}
    var complete:Bool {result != nil || repeated != nil}
    var selectable:Bool {post != nil && !failed}
    var label:String {
        if let repeated {return fmt("同第 %ld 条",repeated+1)}
        if let result {
            if failed {return result.error}
            var parts=[String]()
            if result.photos>0 {parts.append(MediaText.photos(result.photos))}
            if result.live>0 {parts.append(MediaText.live(result.live))}
            if result.videos>0 {parts.append(MediaText.videos(result.videos))}
            if result.hasCaption {parts.append(result.post?.captionLimited == true ? tr("部分文案"):tr("文案"))}
            return parts.joined(separator:" · ")
        }
        return busy ? tr("解析中…"):tr("等待解析")
    }
}

struct BatchBoard {
    private(set) var rows:[BatchLink]
    private var owners=[String:Int]()
    private var newlyResolved=Set<Int>()
    private var pickFuture=true
    var done:Int {rows.lazy.filter(\.complete).count}
    var pending:[Int] {rows.compactMap{$0.complete ? nil:$0.id}}
    var failed:[Int] {rows.compactMap{$0.failed ? $0.id:nil}}
    var chosen:[BatchLink] {rows.filter{$0.picked && $0.selectable}}
    var selectableCount:Int {rows.lazy.filter(\.selectable).count}
    var duplicateCount:Int {rows.lazy.filter{$0.repeated != nil}.count}

    init(_ links:ShareLinks) {
        rows=links.urls.enumerated().map {BatchLink(id:$0.offset,url:$0.element)}
    }
    mutating func toggle(_ index:Int) {
        guard rows.indices.contains(index),rows[index].selectable else{return}
        rows[index].picked.toggle()
    }
    mutating func pick(_ value:Bool) {
        pickFuture=value
        for i in rows.indices where rows[i].selectable {rows[i].picked=value}
    }
    func visible(onlyFailed:Bool,query:String)->[BatchLink] {
        let term=query.trimmingCharacters(in:.whitespacesAndNewlines)
        if term.isEmpty {return onlyFailed ? rows.filter(\.failed):rows}
        let index=Int(term.hasPrefix("#") ? String(term.dropFirst()):term)
        return rows.filter { item in
            if onlyFailed && !item.failed {return false}
            if let index {return item.id+1==index}
            if let post=item.post, post.title.localizedStandardContains(term) || post.author.localizedStandardContains(term) {return true}
            return (item.post?.site ?? Site.detect(item.url)).label.localizedStandardContains(term)
                || (item.url.host ?? "").localizedStandardContains(term)
                || item.url.lastPathComponent.localizedStandardContains(term)
        }
    }
    mutating func pick(_ value:Bool,within selected:Set<Int>) {
        for index in selected where rows.indices.contains(index) && rows[index].selectable {
            rows[index].picked=value
        }
    }
    mutating func submitted(_ ids:Set<Int>) {
        for i in ids where rows.indices.contains(i) {rows[i].picked=false}
    }
    mutating func resetError(_ index:Int,to link:URL?=nil) {
        guard rows.indices.contains(index),rows[index].failed else{return}
        rows[index]=BatchLink(id:index,url:link ?? rows[index].url)
    }
    mutating func starting(_ index:Int){rows[index].busy=true}
    mutating func interrupted(){for i in rows.indices where rows[i].busy {rows[i].busy=false}}
    mutating func finish(_ index:Int,_ result:LinkResult) {
        guard rows.indices.contains(index),!rows[index].complete else{return}
        rows[index].busy=false
        guard result.error.isEmpty else{rows[index].result=result;return}
        // A later link can finish first. Keep the winner at the earliest
        // position and carry over the user's explicit checkmark either way.
        var picked=pickFuture
        if let previous=owners[result.identity] {
            if previous<index {rows[index].repeated=previous;return}
            picked=rows[previous].picked
            newlyResolved.remove(previous)
            for i in rows.indices where rows[i].repeated==previous {rows[i].repeated=index}
            rows[previous].repeated=index
            rows[previous].picked=false
            rows[previous].result=nil
        }
        owners[result.identity]=index
        rows[index].picked=picked
        rows[index].result=result
        newlyResolved.insert(index)
    }
    mutating func replacePreview(_ index:Int,post:Post) {
        guard rows.indices.contains(index),rows[index].post?.id==post.id else{return}
        let result=LinkResult(post:post)
        guard result.error.isEmpty else{return}
        let old=rows[index]
        if old.failed {
            rows[index].result=nil
            finish(index,result)
        } else if old.result?.identity==result.identity {rows[index].result=result}
    }
    mutating func reset(){
        owners.removeAll();newlyResolved.removeAll();pickFuture=true
        for i in rows.indices {rows[i]=BatchLink(id:i,url:rows[i].url)}
    }
    mutating func takeHistory()->[(post:Post,input:URL)] {
        defer{newlyResolved.removeAll()}
        return newlyResolved.sorted().compactMap{index in
            guard let post=rows[index].post else{return nil}
            return (post,rows[index].url)
        }
    }
}

#if canImport(UIKit)
@MainActor final class LinkBatchSession:ObservableObject,Identifiable {
    let id=UUID()
    let input:ShareLinks
    let origin:String
    @Published private(set) var board:BatchBoard
    @Published private(set) var running=false
    private var begun=false
    private var serial=UUID()
    private var worker:Task<Void,Never>?
    private var started=Date()
    static let historyUpdated=Notification.Name("TideBatchHistoryUpdated")

    init(_ links:ShareLinks,origin:String) {
        self.input=links;self.origin=origin;self.board=BatchBoard(links)
    }
    #if DEBUG && targetEnvironment(simulator) && MAIN_APP
    func loadFixture(_ results:[LinkResult]) {
        precondition(origin=="fixture" && !begun)
        begun=true
        for (index,result) in results.enumerated() {board.finish(index,result)}
        _=board.takeHistory()
    }
    #endif
    var key:String {RequestTrace.short(id)}
    func toggle(_ index:Int){board.toggle(index)}
    func replacePreview(_ index:Int,post:Post){board.replacePreview(index,post:post)}
    func pick(_ yes:Bool,within indexes:Set<Int>?=nil){
        if let indexes {board.pick(yes,within:indexes)}else{board.pick(yes)}
    }
    func submitted(_ indexes:Set<Int>){board.submitted(indexes)}
    func appear(){
        guard !begun else{return}
        begun=true
        resume()
    }
    // App Intents have no view lifecycle. Await the same resolver and propagate
    // cancellation from Shortcuts instead of leaving orphaned network work.
    func resolveForIntent()async throws {
        try Task.checkCancellation()
        appear()
        guard let active=worker else{return}
        await withTaskCancellationHandler {
            await active.value
        } onCancel:{active.cancel()}
        if Task.isCancelled || active.isCancelled || !board.pending.isEmpty {
            stop()
            throw CancellationError()
        }
    }
    func stop(){
        guard running else{return}
        serial=UUID()
        worker?.cancel();worker=nil
        board.interrupted();running=false
        persist()
        RequestTrace.action("batch.stop",values:["batch_id":key,"finished":String(board.done),"pending":String(board.pending.count)])
    }
    func resume(){start(board.pending)}
    func retry(_ index:Int?=nil,link:URL?=nil){
        guard !running else{return}
        let failed=board.failed.filter{index==nil || index==$0}
        for i in failed {board.resetError(i,to:link)}
        start(failed)
    }
    func refresh(){
        guard !running else{return}
        board.reset()
        resume()
    }
    private func start(_ indices:[Int]) {
        guard !indices.isEmpty,!running else{return}
        running=true
        started=Date()
        let token=UUID();serial=token
        let batch=key,source=origin,amount=board.rows.count
        let jobs=indices.map{LinkWorkers.Job(index:$0,url:board.rows[$0].url)}
        let retries=Space.defaults.object(forKey:"retries") as? Int ?? 2
        let expand=Space.defaults.object(forKey:"web.gallery") as? Bool ?? true
        #if MAIN_APP
        let workers=WebConcurrency.workers
        #else
        let workers=min(2,WebConcurrency.workers)
        #endif
        RequestTrace.action("batch.start",values:["batch_id":batch,"entry":source,"submitted":String(jobs.count),
            "total":String(amount),"workers":String(min(jobs.count,workers)),"input_repeats":String(input.repeats)])
        worker=Task { [weak self] in
            await LinkWorkers.run(jobs,limit:workers){ index in
                guard let self,self.serial==token else{return}
                self.board.starting(index)
            } process:{ job in
                await Self.fetch(job,batch:batch,origin:source,total:amount,retries:retries,expand:expand)
            } complete:{ index,value in
                guard let self,self.serial==token else{return}
                self.board.finish(index,value)
            }
            guard let self,self.serial==token,!Task.isCancelled else{return}
            self.running=false;self.worker=nil
            self.persist()
            RequestTrace.action("batch.complete",values:["batch_id":batch,"failed":String(self.board.failed.count),
                "ready":String(self.board.selectableCount),"repeated":String(self.board.duplicateCount),"pending":String(self.board.pending.count)])
        }
    }
    private nonisolated static func fetch(_ job:LinkWorkers.Job,batch:String,origin:String,total:Int,retries:Int,expand:Bool)async->LinkResult {
        let context=["batch_id":batch,"batch_index":String(job.index+1),"batch_total":String(total)]
        return await RequestTrace.$linkBatch.withValue(context) {
            do {
                try Task.checkCancellation()
                let initial=try await Resolver.resolve(job.url,retries:retries,origin:"batch."+origin)
                var post=initial
                if expand && initial.webScan != nil {
                    do {
                        post=try await RequestTrace.$current.withValue(initial.id) {
                            try await ExpandedWeb.gallery(initial,enabled:true)
                        }
                    } catch {
                        try Task.checkCancellation()
                        if initial.images.isEmpty && initial.videos.isEmpty && !initial.hasCaption {throw error}
                        DiagnosticLog.record(.resolveWarning,trace:initial.id,fields:RequestTrace.error(error).merging(["stage":"batch.gallery"]){$1})
                    }
                }
                try Task.checkCancellation()
                let result=LinkResult(post:post)
                if !result.error.isEmpty {
                    DiagnosticLog.record(.resolveWarning,trace:post.id,fields:["reason":"batch.no_media"])
                }
                return result
            } catch {
                let message=(error as? Problem)?.errorDescription ?? TransferIssue.network(error)
                return LinkResult(error:message)
            }
        }
    }
    private func persist(){
        let entries=board.takeHistory()
        guard !entries.isEmpty else{return}
        let since=started,batch=key
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-TideUITest"){return}
        #endif
        Task {
            let saved=await Task.detached(priority:.userInitiated) {
                HistoryItem.recordBatch(entries,since:since)
            }.value
            DiagnosticLog.record(saved ? .operation:.operationError,count:entries.count,fields:[
                "batch_id":batch,"operation":"batch.history","index_saved":String(saved)
            ])
            if saved {NotificationCenter.default.post(name:Self.historyUpdated,object:nil)}
        }
    }
}
#endif
