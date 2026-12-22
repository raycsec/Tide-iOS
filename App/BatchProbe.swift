#if DEBUG && targetEnvironment(simulator)
import Foundation

private actor LinkMeter {
    var count=0
    var high=0
    func observe(_ job:LinkWorkers.Job) async->Int {
        count+=1
        high=max(high,count)
        defer{count-=1}
        try? await Task.sleep(for:.milliseconds(job.index==0 ? 60:5))
        return job.index
    }
}

@MainActor enum BatchProbe {
    static let sample=ShareLinks("""
    1. 海边的日落 https://xhslink.com/o/Example01
    2. https://www.bilibili.com/video/BVexample/?p=2
    3. https://example.org/gallery
    4. https://xhslink.com/o/Example04
    5. https://example.org/another-link
    6. http://xhslink.com/o/Example01
    """)

    static func makePosts(_ file:URL)->[LinkResult] {
        let photo=Resource(kind:.image,urls:[file],w:1080,h:1440,key:"sunset")
        var live=photo
        live.id=UUID()
        live.motion=[URL(string:"https://example.org/motion.mov")!]
        live.motionMillis=2600
        live.key="seaside"
        let a=Resource(kind:.video,urls:[URL(string:"https://example.org/720.mp4")!],preview:file,w:1280,h:720)
        let b=Resource(kind:.video,urls:[URL(string:"https://example.org/2160.mp4")!],preview:file,w:3840,h:2160)
        let first=Post(source:sample.urls[0],site:.red,title:tr("海边的日落"),text:"Tide",images:[photo,live])
        let second=Post(source:sample.urls[1],site:.bili,title:tr("城市漫步"),videos:[a,b])
        let third=Post(source:sample.urls[2],site:.web,title:tr("夏日相册"),images:[photo])
        return [LinkResult(post:first),LinkResult(post:second),LinkResult(post:third),
                LinkResult(error:tr("未找到可用媒体")),LinkResult(post:first)]
    }

    #if canImport(UIKit)
    static func session()->LinkBatchSession {
        let preview=SimulatorProbe.example().images[0].urls[0]
        let session=LinkBatchSession(sample,origin:"fixture")
        session.loadFixture(makePosts(preview))
        return session
    }
    #endif

    static func run()async throws->String {
        let items=await ShareLinks.scan((0..<93).map{"https://example.org/photo/\($0)"})
        guard items.urls.count==93,sample.urls.count==5,sample.repeats==1 else{throw Problem("batch link count")}
        let jobs=items.urls.enumerated().map{LinkWorkers.Job(index:$0.offset,url:$0.element)}
        let meter=LinkMeter()
        var started=[Int](),finished=[Int]()
        await LinkWorkers.run(jobs,limit:4,begin:{started.append($0)},process:{await meter.observe($0)},complete:{i,n in
            if i==n {finished.append(n)}
        })
        let high=await meter.high
        guard (2...4).contains(high),started==Array(0..<93),finished.sorted()==started else{throw Problem("dispatch or concurrency")}
        let results=makePosts(URL(string:"https://example.org/cover.jpg")!)
        var board=BatchBoard(sample)
        board.finish(4,results[4])
        board.toggle(4)
        for i in 0..<4 {board.finish(i,results[i])}
        guard board.done==5,board.duplicateCount==1,board.rows[4].repeated==0,board.failed==[3],
              board.chosen.map(\.id)==[1,2],board.takeHistory().count==3,board.takeHistory().isEmpty else{throw Problem("order, alias or history")}
        board.resetError(3,to:sample.urls[2])
        board.starting(3)
        board.interrupted()
        guard board.pending==[3],!board.rows[3].busy else{throw Problem("unfinished links lost")}
        board.finish(3,results[2])
        board.pick(true)
        guard board.chosen.count==3,board.rows[3].repeated==2,board.failed.isEmpty,
              board.chosen.reduce(0,{$0+($1.result?.count(.all) ?? 0)})==4,
              let post=board.rows[1].post,ShortcutMedia.select(post,kind:"all",videoLimit:0).first?.h==2160,
              ShortcutMedia.select(post,kind:"video",videoLimit:720).first?.h==720 else{throw Problem("media count or AUTO")}
        var row=Transfer(title:post.title,site:post.site,asset:post.videos[0],album:true,retries:2,source:post.source)
        row.phase = .failed
        var copy=row
        copy.id=UUID()
        let plan=BatchDownload(tasks:[row,copy],duplicates:[row.id],needsPermission:false)
        guard plan.confirmed(keep:false,queue:[]).map(\.id)==[copy.id],
              plan.confirmed(keep:true,queue:[]).map(\.id)==[row.id],
              Transfer.retryCandidates([row,copy],in:[row,copy]).count==1 else{throw Problem("duplicate filtering")}
        copy.phase = .paused
        guard Transfer.retryCandidates([row],in:[row,copy]).isEmpty,QueueFilter.paused.matches(copy),
              plan.confirmed(keep:true,queue:[copy]).isEmpty else{throw Problem("paused task submitted twice")}
        var refreshed=row
        refreshed.generation=UUID()
        guard Transfer.retryCandidates([row],in:[refreshed]).isEmpty else{throw Problem("stale retry")}
        return "PASS: 93 ordered links, \(high) overlapping workers, earliest alias, correction, media AUTO, album and retry guards"
    }
}
#endif
