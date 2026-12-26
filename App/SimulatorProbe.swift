#if DEBUG && targetEnvironment(simulator)
import Foundation
import Observation
import AVFoundation
import Photos
import UIKit
import CoreImage
import WebKit

/// DEBUG simulator only. Never install the sample card or let the test
/// trigger account access, clipboard recognition or a real media action.
@MainActor @Observable final class FirstInputProbe {
    static let current: FirstInputProbe? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-FirstInputProbe"), !args.contains("-TideUITest"),
              !args.contains("-EmptyLaunchProbe") else { return nil }
        return FirstInputProbe()
    }()

    private enum Phase { case idle, waiting, released, expired }
    private var phase = Phase.idle
    @ObservationIgnored private var gate: CheckedContinuation<Void, Never>?

    func pauseFirstRead() async {
        guard phase == .idle else { return }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(75)) } catch { return }
            self?.finish(.expired)
        }
        defer { timeout.cancel() }
        await withCheckedContinuation { continuation in
            gate = continuation
            phase = .waiting
        }
    }

    func typed(_ text: String) {
        if text == "62047" { finish(.released) }
    }

    private func finish(_ next: Phase) {
        guard let gate else { return }
        self.gate = nil
        phase = next
        gate.resume()
    }

    func marker(ready: Bool) -> String {
        if phase == .waiting && !ready { return "firstInput.waiting" }
        if phase == .released && ready { return "firstInput.ready" }
        return "firstInput.pending"
    }
}

/// An ordinary launch, before the fixture-driven screenshot sessions.
/// All milestones are relative to didFinishLaunching, not process creation.
/// Observe the production display signal and disk scan without delaying either.
@MainActor enum EmptyLaunchProbe {
    private static var start: UInt64?
    private static var appeared: UInt64?
    private static var frame: UInt64?
    private static var firstRead: UInt64?

    static func begin() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-EmptyLaunchProbe") && !args.contains("-TideUITest") {
            start = DispatchTime.now().uptimeNanoseconds
        }
    }

    static func rootAppeared() {
        guard let start, appeared == nil else { return }
        appeared = DispatchTime.now().uptimeNanoseconds - start
    }

    static func frameCommitted() {
        guard let start, frame == nil else { return }
        frame = DispatchTime.now().uptimeNanoseconds - start
    }

    static func willRead() {
        guard let start, firstRead == nil else { return }
        firstRead = DispatchTime.now().uptimeNanoseconds - start
    }

    static func activated(_ rows: Int) {
        guard let start else { return }
        let ready = DispatchTime.now().uptimeNanoseconds - start
        self.start = nil
        let root = appeared, display = frame, scan = firstRead
        Task.detached(priority: .utility) {
            let noHistory = (try? HistoryDatabase.hasInput()) == false
            let empty = noHistory && rows == 0 && root != nil
            let appearedMS = root.map { String($0 / 1_000_000) } ?? "missing"
            var result = (empty ? "PASS" : "FAIL") +
                ": empty launch, root appeared \(appearedMS) ms, foreground ready \(ready / 1_000_000) ms, rows \(rows), no history created \(noHistory)"
            if let root, let display, let scan {
                let ordered = root <= display && display < scan && scan <= ready
                result += "\n" + (ordered ? "PASS" : "FAIL") +
                    ": first frame before queue scan, frame \(display) ns, first read \(scan) ns, ready \(ready) ns"
            } else {
                result += "\nFAIL: missing startup milestone, root \(root != nil), frame \(display != nil), first read \(scan != nil)"
            }
            try? result.appending("\n").write(to: URL.documentsDirectory.appendingPathComponent("empty-launch.txt"),
                                                 atomically: true, encoding: .utf8)
        }
    }
}

@MainActor enum SimulatorProbe {
    // Screenshots use the actual navigation path, including a two-level pop.
    static func awaitSignal(_ name:String)async->Bool {
        let url=URL.documentsDirectory.appendingPathComponent(name)
        for _ in 0..<600 {
            if Task.isCancelled {return false}
            if FileManager.default.fileExists(atPath:url.path) {return true}
            try? await Task.sleep(for:.milliseconds(200))
        }
        return false
    }
    static func example() -> Post {
        let file=URL.temporaryDirectory.appendingPathComponent("test-photo.jpg")
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let cg=UIGraphicsImageRenderer(size:CGSize(width:1080,height:1440),format:format)
        let data=cg.jpegData(withCompressionQuality:0.94){ctx in
            let g=ctx.cgContext
            let colors=[UIColor.systemIndigo.cgColor,UIColor.systemPink.cgColor,UIColor.systemOrange.cgColor]
            let gradient=CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(),colors:colors as CFArray,locations:[0,0.6,1])!
            g.drawLinearGradient(gradient,start:.zero,end:CGPoint(x:480,y:1440),options:[.drawsAfterEndLocation])
            UIColor.white.withAlphaComponent(0.9).setFill()
            g.fillEllipse(in:CGRect(x:340,y:530,width:400,height:400))
            for index in 0..<3 {
                UIColor(red:0.12,green:0.08,blue:0.30,alpha:0.3+CGFloat(index)*0.18).setFill()
                let path=UIBezierPath()
                let y:CGFloat=900+CGFloat(index)*120
                path.move(to:CGPoint(x:0,y:y))
                path.addCurve(to:CGPoint(x:1080,y:y-120),controlPoint1:CGPoint(x:500,y:y-310),controlPoint2:CGPoint(x:590,y:y+210))
                path.addLine(to:CGPoint(x:1080,y:1440));path.addLine(to:CGPoint(x:0,y:1440));path.fill()
            }
        }
        try? data.write(to:file)
        return Post(source:URL(string:"https://example.org/preview")!,site:.web,title:"Sunset · 01",images:[Resource(kind:.image,urls:[file],w:1080,h:1440)])
    }
    static func blackPhoto() -> Post {
        var post=example()
        let size=CGSize(width:1440,height:810)
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let black=UIGraphicsImageRenderer(size:size,format:format).jpegData(withCompressionQuality:1){context in
            UIColor.black.setFill()
            context.fill(CGRect(origin:.zero,size:size))
        }
        let url=URL.temporaryDirectory.appendingPathComponent("viewer-black.jpg")
        try? black.write(to:url)
        post.images=[Resource(kind:.image,urls:[url],w:1440,h:810,codec:"JPEG")]
        return post
    }
    // The unusable network URL exercises the same copy action as a parsed
    // photo. No copy of the JPEG remains in this task's Downloads folder.
    static func blackAlbumPhoto() async throws -> Post {
        var post=blackPhoto()
        post.source=URL(string:"https://example.org/gallery-probe")!
        let original=post.images[0].urls[0]
        let url=URL(string:"https://preview.invalid/album-only.jpg")!
        post.images[0].urls=[url]
        let source=PreviewSource(post.images[0],site:post.site,source:post.source)
        let fm=FileManager.default
        defer {try? fm.removeItem(at:original)}
        if await source.match().asset==nil {
            let record=Transfer(title:post.title,site:post.site,asset:post.images[0],album:true,retries:0,source:post.source)
            try fm.createDirectory(at:record.folder,withIntermediateDirectories:true)
            defer {try? fm.removeItem(at:record.folder)}
            try fm.copyItem(at:original,to:record.primary)
            try await Library.add(record)
        }
        guard let saved=await source.soleSavedPhoto(), saved.version.url==url,
              saved.version.w==1440,saved.version.h==810,saved.version.format=="JPEG" else{
            throw Problem("Missing saved image specifications")
        }
        // On a freshly booted simulator Photos may be indexing the new
        // asset. Never show this fixture unless it came from the library.
        for _ in 0..<4 {
            if let frame=await source.localFrame(pixels:320),frame.origin == .photos {return post}
            try await Task.sleep(for:.milliseconds(200))
        }
        throw Problem("Missing black album-only photo")
    }
    static func photoExample()->Post {
        var post=example()
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let still=UIImage(contentsOfFile:post.images[0].urls[0].path)!
        for edge in [720,480] {
            let size=CGSize(width:CGFloat(edge),height:CGFloat(edge)*4/3)
            let renderer=UIGraphicsImageRenderer(size:size,format:format)
            let data=renderer.image{_ in still.draw(in:CGRect(origin:.zero,size:size))}
            let target=URL.temporaryDirectory.appendingPathComponent("option-\(edge).bin")
            let bytes=edge==720 ? data.pngData():data.jpegData(compressionQuality:0.9)
            try? bytes?.write(to:target)
            post.images[0].urls.append(target)
        }
        return post
    }
    static func checkPhotos() async->String {
        let item=photoExample().images[0]
        guard item.urls.count==3,item.urls.allSatisfy({$0.isFileURL}) else{return "FAIL: invalid local ImageIO fixtures"}
        // The UI has a two-second budget per inspection. On a cold simulator
        // the first call may return an incomplete set. Reopen the same local
        // sources, report each count and still require all original metadata.
        var variants=await PhotoInspector.inspect(item,site:.web)
        var counts=[variants.count]
        for _ in 0..<2 where variants.count<3 {
            variants=await PhotoInspector.inspect(item,site:.web)
            counts.append(variants.count)
        }
        let detail="ImageIO local variant counts \(counts)"
        guard variants.map(\.url)==item.urls,variants.allSatisfy({($0.bytes ?? 0)>0}) else{return detail+"\nFAIL: missing ImageIO metadata"}
        let auto=PhotoVersion.resolve(item,versions:variants,preference:"AUTO",manual:nil)
        let preferred=PhotoVersion.resolve(item,versions:variants,preference:"PNG",manual:nil)
        let unavailable=PhotoVersion.resolve(item,versions:variants,preference:"AVIF",manual:nil)
        let manual=PhotoVersion.resolve(item,versions:variants,preference:"PNG",manual:item.urls[2])
        let batch=await PhotoInspector.prepared([item],site:.web,preference:"PNG")
        let checks=[
            ("AUTO",auto.w==1080 && auto.codec=="JPEG"),
            ("preferred",preferred.w==720 && preferred.codec=="PNG"),
            ("fallback",auto.urls==unavailable.urls),
            ("manual",manual.w==480 && manual.urls==[item.urls[2]]),
            ("history",manual.historyKey(site:.web)==item.historyKey(site:.web)),
            ("batch",batch.first?.urls==preferred.urls)
        ]
        let failed=checks.filter{!$0.1}.map{$0.0}
        guard failed.isEmpty else{return detail+"\nFAIL: ImageIO "+failed.joined(separator:", ")}
        let recoveryURL=URL.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString).bin")
        let pending=Resource(kind:.image,urls:[item.urls[0],recoveryURL,item.urls[2]])
        let before=await PhotoInspector.inspect(pending,site:.web)
        guard before.map(\.url)==[item.urls[0],item.urls[2]] else{return detail+"\nFAIL: expected two initial variants"}
        do {try FileManager.default.copyItem(at:item.urls[1],to:recoveryURL)}
        catch {return detail+"\nFAIL: staging late variant"}
        defer {try? FileManager.default.removeItem(at:recoveryURL)}
        let after=await PhotoInspector.complete(pending,site:.web,known:before)
        guard after.map(\.url)==pending.urls,after[1].format=="PNG",after[1].w==720,
              after[0]==before[0],after[2]==before[1] else{return detail+"\nFAIL: partial metadata recovery"}
        return detail+"\nPASS: ImageIO native versions, AUTO, preferred format, fallback, batch and manual selection\nPASS: partially inspected versions restored a late PNG without losing the other choices"
    }
    private static func thumbnailProbe() -> Bool {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        func frame(_ width: Int, clearEdge: Bool) -> UIImage {
            let size = CGSize(width: width, height: 80)
            return UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.systemBlue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width - (clearEdge ? 1 : 0), height: 80))
            }
        }
        guard let jpeg = RecordThumbnail.encode(frame(300, clearEdge: false)), jpeg.type == .jpeg,
              jpeg.data.starts(with: [0xff, 0xd8, 0xff]), let image = UIImage(data: jpeg.data)?.cgImage,
              image.width == 300, image.height == 80,
              let png = RecordThumbnail.encode(frame(300, clearEdge: true)), png.type == .png,
              png.data.starts(with: [0x89, 0x50, 0x4e, 0x47]), let alpha = UIImage(data: png.data)?.cgImage,
              alpha.width == 300, alpha.height == 80,
              RecordThumbnail.encode(frame(40, clearEdge: false))?.type == .png,
              RecordThumbnail.encode(frame(301, clearEdge: false)) == nil else { return false }
        return true
    }

    /// Timings cover a queue read and index build, not process launch.
    /// Use a private fixture tree, never the installed transfer directory.
    nonisolated private static func inventoryFixture() async throws -> String {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let fm=FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let address=URL(string:"https://example.org/sample.mp4")!
        let encoder=JSONEncoder()
        var selected:Transfer?
        for index in 0..<256 {
            try Task.checkCancellation()
            var row=Transfer(title:"Fixture \(index)",site:.web,asset:Resource(kind:.video,urls:[address]),album:false,retries:0)
            row.phase = index == 0 ? .running : .finished
            let folder=root.appendingPathComponent(row.id.uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            try encoder.encode(row).write(to:folder.appendingPathComponent("task.json"),options:.atomic)
            if index==0 {selected=row}
        }
        let start=ProcessInfo.processInfo.systemUptime
        guard let selected,let cold=await TransferDisk.read(known:[:],in:root),
              cold.fresh.rows.count==256,cold.fresh.activeCount==1,
              cold.fresh.callback(generation:selected.generation)?.id==selected.id else{throw Problem("cold inventory")}
        let split=ProcessInfo.processInfo.systemUptime
        guard let warm=await TransferDisk.read(known:cold.stamps,in:root),
              warm.kept.count==cold.stamps.count,warm.kept.count+warm.fresh.rows.count==256,
              warm.fresh.callback(generation:selected.generation)?.id==selected.id else{throw Problem("warm inventory")}
        let stop=ProcessInfo.processInfo.systemUptime
        return "PASS: queue inventory, 256 records, cold \(Int((split-start)*1000)) ms, warm \(Int((stop-split)*1000)) ms, reused \(warm.kept.count)"
    }

    static func run() async {
        // This simulator-only sidecar is never a result file. A stalled or
        // terminated run leaves the next operation and the preceding counts.
        let started=DispatchTime.now().uptimeNanoseconds
        let pid=ProcessInfo.processInfo.processIdentifier
        let stages=URL.documentsDirectory.appendingPathComponent("res-progress.txt")
        var timeline=""
        var lines=[String]()
        func mark(_ stage:String) {
            var passed=0,failed=0
            for result in lines {
                for text in result.split(separator:"\n") {
                    if text.hasPrefix("PASS:") {passed+=1}
                    if text.hasPrefix("FAIL:") {failed+=1}
                }
            }
            let elapsed=(DispatchTime.now().uptimeNanoseconds-started)/1_000_000
            timeline+="URLPROBE pid=\(pid) elapsed_ms=\(elapsed) stage=\(stage) results=\(lines.count) pass=\(passed) fail=\(failed)\n"
            try? timeline.write(to:stages,atomically:true,encoding:.utf8)
        }
        mark("setup")
        let remote=URL(string:"https://raw.githubusercontent.com/github/explore/main/topics/swift/swift.png")!
        let request=Resource(kind:.image,urls:[remote])
        let queue=Transfers.shared
        let args=ProcessInfo.processInfo.arguments
        mark("history-page")
        let cleanProbe=args.contains("-TideUITest") && args.contains("-URLProbe")
            && queue.rows.isEmpty
            && (try? HistoryItem.page(before:nil,limit:1,favoritesOnly:false,search:"",excluding:[]).isEmpty)==true
        var diagnosticFiles:(Transfer,Transfer)?
        mark("enqueue")
        let ids=queue.enqueue([request],post:Post(source:remote,site:.web,title:"图像下载测试"),album:false,retries:1)
        mark("inventory")
        do {lines.append(try await inventoryFixture())}
        catch {lines.append("FAIL: transfer inventory "+String(describing:error))}
        mark("batch")
        do {lines.append(try await BatchProbe.run())}
        catch {lines.append("Batch resolution test failed: "+String(describing:error))}
        mark("fixtures")
        let post=example()
        let duplicate=Transfer(title:post.title,site:post.site,asset:post.images[0],album:false,retries:0,source:post.source)
        let filtered=IntentResolver.unique(post.images,post:post,active:[duplicate])
        if filtered.isEmpty && IntentResolver.unique(post.images+post.images,post:post,active:[]).count==1 {
            lines.append("PASS: repeated automation cannot enqueue duplicate active downloads")
        }
        do {lines.append(try firstByteFixture())}
        catch {lines.append("Initial transfer test failed: "+String(describing:error))}
        do {lines.append(try backgroundHandoffFixture())}
        catch {lines.append("Background handoff test failed: "+String(describing:error))}
        do {lines.append(try pausedFixture())}
        catch {lines.append("Paused transfer test failed: "+String(describing:error))}
        do {lines.append(try favoriteFixture())}
        catch {lines.append("Favorite retention test failed: "+String(describing:error))}
        mark("photos")
        lines.append(await checkPhotos())
        mark("signin")
        do {lines.append(try await signInFixtures())}
        catch {lines.append("Mainland sign-in test failed: "+String(describing:error))}
        do {
            let address=URL(string:"https://example.org/photo")!
            var item=Transfer(title:"Sunset · 01",site:.web,asset:Resource(kind:.live,urls:[address],w:640,h:480),album:true,retries:0,source:address)
            item.fileExt="jpg"
            item.write()
            let format=UIGraphicsImageRendererFormat()
            format.scale=1
            let jpg=UIGraphicsImageRenderer(size:CGSize(width:640,height:480),format:format).jpegData(withCompressionQuality:0.97){c in
                UIColor.systemTeal.setFill();c.fill(CGRect(x:0,y:0,width:640,height:480))
            }
            try jpg.write(to:item.primary)
            mark("movie")
            try await movie(item.secondary)
            mark("pair-check")
            do {lines.append(try await PairProbe.run(jpg,item.secondary))}
            catch {lines.append("Standalone fixture: "+String(describing:error))}
            mark("pair")
            try await Library.pair(item.primary,motion:item.secondary,output:item.resultURL,video:item.file("paired.mov"))
            let paired=try Data(contentsOf:item.resultURL)
            let marker=Data([255,218])
            guard let a=jpg.range(of:marker),let b=paired.range(of:marker),jpg[a.lowerBound...].elementsEqual(paired[b.lowerBound...]),
                  LiveJPEG.identifier(paired) != nil else {throw Problem("JPEG payload mismatch")}
            lines.append("Original JPEG scan verified byte-for-byte")
            mark("audio-pair")
            do {lines.append(try await StreamProbe.pairedAudio(photo:item.primary,movie:item.secondary))}
            catch {lines.append("FAIL: paired audio "+error.localizedDescription)}
            mark("metadata")
            let asset=AVURLAsset(url:item.file("paired.mov"))
            let metadata=try await asset.loadTracks(withMediaType:.metadata)
            guard !metadata.isEmpty else {throw Problem("Missing still-image-time track")}
            lines.append("Live Photo JPEG + MOV timed metadata OK")
            mark("live-add")
            try await Library.add(item)
            lines.append("PhotoKit accepted paired resource")
            let verified=PhotoIndex.inspect()
            lines.append("PhotoKit library entries \(verified.visible) bytes \(verified.bytes), unknown \(verified.uncertain+verified.unknownSize)")
            let selection=duplicateExample()
            var second=Transfer(title:selection.title,site:.web,asset:selection.images[1],album:true,retries:0,source:selection.source)
            second.fileExt="jpg"
            try FileManager.default.createDirectory(at:second.folder,withIntermediateDirectories:true)
            try jpg.write(to:second.primary)
            mark("still-add")
            try await Library.add(second)
            second.phase = .finished
            item.phase = .finished
            mark("export")
            do {lines.append(try await exportFixture(live:item,still:second))}
            catch {lines.append("Queue export test failed: "+String(describing:error))}
            try? FileManager.default.removeItem(at:second.primary)
            mark("duplicates")
            let batch=await DownloadBatch.checked(selection.images,post:selection)
            let onlyExisting=await DownloadBatch.checked(Array(selection.images.prefix(2)),post:selection)
            var another=selection
            another.source=URL(string:"https://example.org/other")!
            let different=await DownloadBatch.checked(selection.images,post:another)
            if batch.duplicateCount==2 && batch.newCount==1 && batch.selected(keepDuplicates:true)==selection.images
                && batch.selected(keepDuplicates:false)==[selection.images[2]]
                && onlyExisting.selected(keepDuplicates:false).isEmpty && different.duplicates.isEmpty {
                lines.append("PASS: PhotoKit batch 2 duplicates, keep 3, skip to 1, all existing to 0, different source to 3")
            } else {lines.append("PhotoKit batch mismatch \(batch.duplicateCount) \(onlyExisting.duplicateCount) \(different.duplicateCount)")}
            mark("playback")
            do {lines.append(try await StreamProbe.run(movie:item.secondary))}
            catch {lines.append("Playback test: "+String(describing:error))}
            item.phase = .finished;item.saved=true;item.progress=1;item.message=tr("实况已存入相册");item.write()
            queue.put(item)
            let pairedMovie=try Data(contentsOf:item.file("paired.mov"))
            // Use the same single additional PhotoKit write as the original re-save test.
            mark("album-save")
            let albumReport=await albumFixture(queue:queue,live:item,still:second)
            lines.append(albumReport)
            let originalStill=try Data(contentsOf:item.resultURL)
            let originalMovie=try Data(contentsOf:item.file("paired.mov"))
            let checkedAgain=await DownloadBatch.checked(selection.images,post:selection)
            if paired==originalStill && pairedMovie==originalMovie && checkedAgain.duplicateCount==2
                && queue.rows.contains(where:{$0.id==item.id && $0.generation != item.generation && $0.phase == .finished && $0.saved}) {
                lines.append("PASS: re-save paired media without re-encoding or double-counting")
            }
            mark("live-preview")
            let pair=PreviewPair(still:item.resultURL,clip:item.file("paired.mov"))
            if await pair.load(pixels:700) != nil {lines.append("PHLivePhoto preview loaded")}
            var movieRecord=Transfer(title:"视频预览测试",site:.web,asset:Resource(kind:.video,urls:[address],w:640,h:480,fps:30),album:false,retries:0,source:address)
            movieRecord.phase = .finished;movieRecord.message=tr("已保存在下载中");movieRecord.write()
            try FileManager.default.copyItem(at:item.secondary,to:movieRecord.primary)
            queue.put(movieRecord,persist:false)
            mark("thumbnail")
            lines.append(thumbnailProbe() ? "PASS: JPEG and transparent PNG thumbnail round trips" : "FAIL: thumbnail codec")
            if await RecordCoverStore.shared.image(for:movieRecord) != nil {lines.append("Local video thumbnail ready")}
            mark("album-preview")
            do {lines.append(try await AlbumPreviewProbe.run(still:second,live:item,movie:movieRecord))}
            catch {lines.append("FAIL: Photos preview "+error.localizedDescription)}
            mark("history")
            let sample=historyExample()
            let joined=HistoryEntry.joined(records:[HistoryItem(sample)],transfers:[item,item,movieRecord])
            if joined.count==1 && joined[0].files.count==2 {lines.append("PASS: history and downloads joined, duplicate hidden")}
            let partial=joined.first?.coverage()
            var extra=item
            extra.asset=sample.images[1]
            let complete=HistoryEntry(record:HistoryItem(sample),files:[item,movieRecord,extra]).coverage()
            extra.phase = .failed
            let failed=HistoryEntry(record:HistoryItem(sample),files:[item,item,movieRecord,extra]).coverage()
            if partial == DownloadCoverage(completed:2,total:3),failed==partial,
               complete==DownloadCoverage(completed:3,total:3),!complete.partial {
                lines.append("PASS: partial 2/3, complete 3/3, duplicate, failed, Live Photo and quality variants")
            }
            do {lines.append(try historyFixture(post:sample,live:item,movie:movieRecord))}
            catch {lines.append("History filter test failed: "+String(describing:error))}
            mark("preview-fetch")
            do {lines.append(try await PreviewFetchProbe.run(local:item.primary))}
            catch {lines.append("FAIL: preview readers "+error.localizedDescription)}
            let short=URL(string:"https://xhslink.cn/o/TestAa19")!
            let other=URL(string:"https://xhslink.cn/o/Testaa19")!
            let coverRecord=HistoryItem(sample)
            mark("pending-snapshot")
            let (cover,hit)=await HistoryItem.withPendingSnapshots {
                HistoryItem.record(sample,input:short)
                let pending=await HistoryCoverStore.shared.read(coverRecord)
                return (pending,await HistoryItem.preview(for:short))
            }
            mark("verify-history")
            let simulated=try persistedHistory()
            let stored=try checkedHistoryPage(simulated,record:coverRecord,input:short)
            if let hit,hit.id==sample.id,
               await HistoryItem.preview(for:other)==nil {
                lines.append("PASS: instant history by case-sensitive share link, no raw short link in index")
                lines.append("PASS: SQLite history page, cursor and excluded work agree with persisted order")
            }else{lines.append("FAIL: share link lookup") }
            mark("snapshot")
            await HistoryItem.waitForSnapshots()
            let coverFile=stored.snapshotURL
            let warmCover=await HistoryCoverStore.shared.read(coverFile)
            if let cover,cover.item==sample.images.first,cover.item != nil {
                lines.append("PASS: history row displays the latest pending cover before disk write")
            }else{lines.append("FAIL: history cover unavailable during write")}
            let temp=URL.temporaryDirectory.appendingPathComponent("TideMovies").appendingPathComponent(UUID().uuidString)
            MovieFolders.reserve(temp)
            try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
            mark("clear-cache")
            await LocalStorage.clear()
            if let cover,let first=sample.images.first ?? sample.videos.first,
               cover.item==first,warmCover?.item==first,cover.source==sample.source,
               let restored=await HistoryCoverStore.shared.read(coverFile),restored.item==first {
                lines.append("PASS: history cover matches first resource before and after cache clear")
            }else{lines.append("FAIL: history cover restoration")}
            let retained=FileManager.default.fileExists(atPath:temp.path)
            MovieFolders.release(temp)
            LocalStorage.trim(all:true)
            if retained && !FileManager.default.fileExists(atPath:temp.path) {
                lines.append("PASS: active movie preview retained until release")
            }
            let restoredIndex=try persistedHistory()
            let remainingFiles=try FileManager.default.contentsOfDirectory(atPath:movieRecord.folder.path)
            if !simulated.works.isEmpty && simulated==restoredIndex
                && FileManager.default.fileExists(atPath:item.primary.path)
                && FileManager.default.fileExists(atPath:movieRecord.primary.path)
                && !remainingFiles.contains(where:StorageMaintenance.Thumbnail.owns){
                lines.append("PASS: clear cache kept history, JPEG and movie")
            }
            mark("queue-reload")
            await queue.reload(requireFresh:true)
            if cleanProbe {diagnosticFiles=(item,movieRecord)}
        } catch {lines.append("Pair error "+String(describing:error))}
        mark("download-terminal")
        for _ in 0..<40 {
            if let row=queue.rows.first(where:{ids.contains($0.id)}), !row.active {break}
            try? await Task.sleep(nanoseconds:400_000_000)
        }
        if let row=queue.rows.first(where:{ids.contains($0.id)}) {lines.append("Background URLSession "+row.phase.rawValue+" "+row.message)}
        if let (live,movie)=diagnosticFiles {
            mark("diagnostics")
            do {lines.append(try await diagnosticFixture(live:live,movie:movie))}
            catch let issue as Problem {lines.append("Diagnostic log test failed: "+issue.message)}
            catch {lines.append("Diagnostic log test I/O error \((error as NSError).code)")}
        } else if !cleanProbe {
            lines.append("SKIP: diagnostic log test requires an empty simulator history and queue")
        }
        mark("report")
        do {
            try (lines.joined(separator:"\n")+"\n").write(to:URL.documentsDirectory.appendingPathComponent("res.txt"),atomically:true,encoding:.utf8)
        } catch {
            mark("write-error")
        }
    }

    private struct HistoryState: Equatable {
        struct Work: Equatable {
            let key:String
            let updated:Double
            let fields:[String]
            let alias:String?
            let payload:Data
        }
        var works=[Work]()
        var favorites=[String]()
        var hidden=[String:Double]()
        var extras=[String:[String]]()
    }

    // A fresh connection sees committed WAL rows. Physical database bytes
    // can change during checkpointing even when every logical row is intact.
    private static func persistedHistory()throws->HistoryState {
        let db=try HistorySQLite(HistoryItem.path,create:false)
        return try db.transaction(write:false) {
            var state=HistoryState()
            try db.rows("""
                SELECT key,updated,title,site,source,identity,snapshot,version,alias IS NULL,alias,payload
                FROM works ORDER BY updated DESC,key DESC
                """) { row in
                let fields=try (Int32(2)...7).map{try row.text($0)}
                let alias=try row.int(8)==1 ? nil:row.text(9)
                state.works.append(try .init(key:row.text(0),updated:row.real(1),fields:fields,
                                             alias:alias,payload:row.data(10)))
                return true
            }
            try db.rows("SELECT key FROM favorites ORDER BY key") { row in
                state.favorites.append(try row.text(0));return true
            }
            try db.rows("SELECT key,until FROM hidden") { row in
                state.hidden[try row.text(0)]=try row.real(1);return true
            }
            try db.rows("SELECT key,name FROM extra_files ORDER BY key,name") { row in
                state.extras[try row.text(0),default:[]].append(try row.text(1));return true
            }
            return state
        }
    }

    private static func checkedHistoryPage(_ state:HistoryState,record:HistoryItem,input:URL)throws->HistoryItem {
        let key=HistoryFavorites.key(record),token=input.lastPathComponent
        // Independent SHA-256 / Base64 test vector for the case-sensitive
        // TestAa19 URL above. A missing alias must also fail the privacy test.
        let digest="nH4Cygjte9fO4Vugxt3BWZ/v9H2a4nYe8PbpTCLsFKM="
        guard state.works.first?.key==key,state.works.first?.alias==digest else{
            throw Problem("Missing committed short-link digest")
        }
        for row in state.works {
            let strings=[row.key,row.alias ?? ""]+row.fields
            guard !strings.contains(where:{$0.contains(token)}),row.payload.range(of:Data(token.utf8))==nil
            else{throw Problem("Raw short link in persisted history")}
        }
        let first=try HistoryItem.page(before:nil,limit:1,favoritesOnly:false,search:"",excluding:[])
        guard first.count==1,let item=first.first,item.id==record.id,HistoryFavorites.key(item)==key
        else{throw Problem("First history page differs from SQLite")}
        let next=try HistoryItem.page(before:item,limit:1,favoritesOnly:false,search:"",excluding:[])
        let skipped=try HistoryItem.page(before:nil,limit:1,favoritesOnly:false,search:"",excluding:[key])
        let expected=state.works.dropFirst().prefix(1).map(\.key)
        guard next.map(HistoryFavorites.key)==expected,skipped.map(HistoryFavorites.key)==expected
        else{throw Problem("History cursor repeated or skipped a row")}
        return item
    }

    private static func diagnosticFixture(live:Transfer,movie:Transfer)async throws->String {
        // Only the fresh simulator fixture reaches this helper. Keep an exact
        // snapshot of generated media and records across the cache purge.
        let history=try persistedHistory()
        let originals=[live.file("task.json"),movie.file("task.json"),
                       live.primary,live.secondary,live.resultURL,live.file("paired.mov"),movie.resultURL]
        let before=try originals.map{try Data(contentsOf:$0)}
        let enabled=DiagnosticLog.isEnabled
        defer {DiagnosticLog.setEnabled(enabled)}
        DiagnosticLog.setEnabled(true)
        let initial=await DiagnosticLog.packages()
        let existing=Set(initial.map(\.id))
        await DiagnosticLog.beginTestPackage()
        let trace=UUID()
        let issue=NSError(domain:NSURLErrorDomain,code:-1001,userInfo:[NSUnderlyingErrorKey:NSError(domain:NSPOSIXErrorDomain,code:60)])
        DiagnosticLog.record(.firstByte,task:live.id,bytes:4096,elapsedMS:75,trace:trace)
        DiagnosticLog.record(.failed,task:live.id,bytes:4096,attempt:2,code:-1001,elapsedMS:3025,
            trace:trace,fields:RequestTrace.error(issue))
        let firstList=await DiagnosticLog.packages()
        guard let first=firstList.first(where:{!existing.contains($0.id)}),first.count>=2,
              first.problems>=1,first.bytes>0,!first.isExtension
        else {throw Problem("Missing launch package")}
        let entries=await DiagnosticLog.entries(package:first.id)
        let shortID=String(live.id.uuidString.prefix(8))
        guard entries.contains(where:{$0.event == .firstByte && $0.task==shortID && $0.bytes==4096}),
              let failure=entries.first(where:{$0.event == .failed && $0.task==shortID && $0.code == -1001}),
              failure.attempt==2,failure.elapsedMS==3025,failure.fields?["cause1.code"]=="60"
        else {throw Problem("Recorded timing or failure code missing")}
        let fullKey=RequestTrace.short(live.id)
        let collision=shortID+(fullKey.hasSuffix("12345678") ? "ABCD1234":"12345678")
        guard failure.matchesTask(fullKey),failure.matchesTask(shortID),!failure.matchesTask(collision),
              failure.fields?["transfer_id"]==fullKey else{throw Problem("Task filter matched a colliding short ID")}
        let text=DiagnosticLog.report(entries)
        let uuid=#"(?i)[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"#
        guard text.contains("-1001"),text.contains("#"+shortID),
              text.contains("event_prefix="+String(failure.id.uuidString.prefix(18))),
              !text.contains("://"),!text.contains("example.org"),
              !text.contains(live.title),text.range(of:uuid,options:.regularExpression)==nil
        else {throw Problem("TXT error code or privacy check failed")}
        let zip=DiagnosticArchive.zip(name:"Tide.txt",text:text)
        guard zip.starts(with:[0x50,0x4b,0x03,0x04]),zip.suffix(22).starts(with:[0x50,0x4b,0x05,0x06]),
              zip.range(of:Data("Tide.txt".utf8)) != nil,zip.range(of:Data(text.utf8)) != nil
        else {throw Problem("TXT export missing from archive")}

        DiagnosticLog.setEnabled(false)
        DiagnosticLog.record(.failed,task:live.id,code:-1200)
        let stopped=await DiagnosticLog.entries(package:first.id)
        guard !DiagnosticLog.isEnabled,stopped.contains(where:{$0.id==failure.id}),
              !stopped.contains(where:{$0.code == -1200})
        else {throw Problem("Disabling logging changed history or allowed a new event")}
        DiagnosticLog.setEnabled(true)
        await DiagnosticLog.beginTestPackage()
        DiagnosticLog.record(.queued,task:movie.id,trace:trace)
        let selected=RequestTrace.short(trace)
        let both=await DiagnosticLog.matching(package:nil,limit:100){$0.trace==selected}
        let indexed=await DiagnosticLog.matching(package:nil,limit:100,lookup:DiagnosticLookup(trace:selected)){$0.trace==selected}
        let related=await DiagnosticLog.matching(package:nil,limit:100,lookup:DiagnosticLookup(task:fullKey)){$0.matchesTask(fullKey)}
        guard indexed.map(\.id)==both.map(\.id),related.contains(where:{$0.id==failure.id}),
              both.count==3,both.first?.event == .queued,both.last?.event == .firstByte
        else {throw Problem("Cross-package trace filter failed")}
        let sampleURL=URL(string:"https://api.example.org/api/OMIT?token=OMIT")!
        guard let api=HTTPURLResponse(url:sampleURL,statusCode:200,httpVersion:"1.1",
            headerFields:["Content-Type":"application/json","Set-Cookie":"cookie=OMIT"]) else{throw Problem("API test response")}
        RequestTrace.$current.withValue(trace){
            let probe=PageRequest(URLRequest(url:sampleURL),stage:"test.api")
            probe.response(api,body:Data(#"{"success":false,"code":-8,"message":"permission denied","url":"OMIT"}"#.utf8))
        }
        let apiEvents=await DiagnosticLog.matching(package:nil,limit:2){$0.trace==selected && $0.event == .apiFailure}
        guard let event=apiEvents.first,event.fields?["status"]=="200",event.fields?["server.code"]=="-8",
              !event.technical.contains("OMIT") else{throw Problem("Application error in HTTP 200 response")}
        let blockedURL=URL(string:"https://example.org/404?error_code=300031&redirectPath=OMIT&ticket=OMIT")!
        let blocked=HTTPURLResponse(url:blockedURL,statusCode:200,httpVersion:"1.1",headerFields:["Content-Type":"text/html"])!
        RequestTrace.$current.withValue(trace) {
            PageRequest(URLRequest(url:sampleURL),stage:"test.landing").response(blocked,body:Data("<title>当前笔记暂时无法浏览</title>OMIT".utf8))
        }
        let pages=await DiagnosticLog.matching(package:nil,limit:2){$0.trace==selected && $0.fields?["stage"]=="test.landing"}
        guard let landing=pages.first,landing.event == .apiFailure,landing.code==200,
              landing.fields?["server.error_code"]=="300031",landing.fields?["server.message"]=="当前笔记暂时无法浏览",
              !landing.technical.contains("OMIT") else{throw Problem("HTML error landing under HTTP 200")}
        let known=Set(firstList.map(\.id))
        let reportID=UUID()
        let raw=Data(#"{"binaryUUID":"12345678-ABCD-1234-ABCD-123456789ABC","offsetIntoBinaryTextSegment":404,"cookie":"OMIT"}"#.utf8)
        let safe=try DiagnosticPayload.sanitize(raw)
        DiagnosticLog.record(.memoryException,trace:reportID,fields:[
            "producer":"SimulatorFixture","reason":"memory_limit"],systemReport:safe)
        let memory=await DiagnosticLog.matching(package:nil,limit:1){$0.trace==RequestTrace.short(reportID)}
        guard let exception=memory.first,exception.event == .memoryException,exception.category=="system",
              exception.event.isProblem,exception.hasReport,exception.priority==6,
              safe.range(of:Data("OMIT".utf8))==nil,
              safe.range(of:Data("offsetIntoBinaryTextSegment".utf8)) != nil,
              let archive=try? DiagnosticArchive.package(name:"Tide.txt",entries:memory),
              archive.range(of:Data(exception.reportName.utf8)) != nil,
              archive.range(of:safe) != nil else{throw Problem("Memory diagnosis was not retained")}
        let secondList=await DiagnosticLog.packages()
        guard let second=secondList.first(where:{!known.contains($0.id)}),
              await DiagnosticLog.removePackage(first.id) else {throw Problem("Package rotation or deletion failed")}
        let remaining=await DiagnosticLog.packages()
        let next=await DiagnosticLog.entries(package:second.id)
        let deleted=await DiagnosticLog.entries(package:first.id)
        guard !remaining.contains(where:{$0.id==first.id}),remaining.contains(where:{$0.id==second.id}),
              deleted.isEmpty,next.contains(where:{$0.event == .queued && $0.task==String(movie.id.uuidString.prefix(8))})
        else {throw Problem("Package deletion affected the wrong run")}

        await LocalStorage.clear()
        let after=await DiagnosticLog.packages()
        let preserved=try originals.map{try Data(contentsOf:$0)}
        let restored=try persistedHistory()
        guard after.isEmpty,before==preserved,!history.works.isEmpty,history==restored
        else {throw Problem("Cache cleanup left logs or changed downloads or history")}
        return "PASS: diagnostic log records, opt-out, package deletion, redacted TXT in ZIP and cache cleanup preserving history and media\nPASS: cross-package trace lookup, NSError causes, HTTP 200 API rejection and credential redaction\nPASS: HTTP 200 to HTML error landing, platform code and allowlisted hint without redirect tokens\nPASS: task collision filter and redacted synthetic memory exception archive"
    }
    private static func firstByteFixture()throws->String {
        let url=URL(string:"https://example.org/large.mp4")!
        var row=Transfer(title:"Video",site:.web,asset:Resource(kind:.video,urls:[url]),album:false,retries:1,source:url)
        row.phase = .running
        guard TransferReadout.amount(row)==nil else{throw Problem("Unstarted task displays zero percent")}
        var log=BackgroundObservation(rows:[row])
        row.observe(bytes:4096,expected:-1,part:nil,partner:false)
        log.update([row])
        guard row.lengthUnknown,row.receivedBytes==4096,TransferReadout.amount(row)?.contains("%")==false,
              log.result.advanced else{throw Problem("Missing unknown-length progress")}
        row.observe(bytes:16384,expected:2_000_000_000,part:0,partner:false)
        guard !row.lengthUnknown,row.progress>0,row.progress<0.01,row.receivedBytes==16384,
              TransferReadout.amount(row)?.contains("%")==false else{throw Problem("Missing first range progress")}
        row.observe(bytes:120000000,expected:2000000000,part:0,partner:false)
        guard TransferReadout.amount(row)?.contains("%")==true else{throw Problem("No determinate progress")}
        var boundary=row
        boundary.phase = .running
        boundary.progress = .infinity
        guard TransferReadout.amount(boundary)?.contains("%") != true else {throw Problem("Invalid byte progress")}
        boundary.progress = .greatestFiniteMagnitude
        guard TransferReadout.amount(boundary)=="99%" else {throw Problem("Premature 100 percent")}
        let issue=TransferIssue.network(URLError(.timedOut,userInfo:[NSURLErrorFailingURLErrorKey:url]))
        guard issue.contains("-1001"),!issue.contains("example.org"),TransferIssue.http(403).contains("403")
        else{throw Problem("Failure code or privacy check")}
        return "PASS: first byte, unknown length, sub-percent progress and private error labels"
    }

    private static func backgroundHandoffFixture() throws->String {
        let permitted=["app.test.downloadBatch.*","app.test.finalize"]
        var workload=ProcessingWorkload()
        let first=UUID(),second=UUID()
        workload.begin(first);workload.begin(second);workload.begin(first)
        guard !workload.end(first),!workload.end(second),workload.end(first),!workload.end(first),
              ProcessingPolicy.identifier(bundleID:"app.other",permitted:permitted)=="app.test.finalize",
              ContinuedDownloads.permittedID(bundleID:"app.other",permitted:permitted)==nil,
              ContinuedDownloads.permittedID(bundleID:"app.test",permitted:permitted)=="app.test.downloadBatch.current"
        else{throw Problem("Invalid background registration or overlapping completion")}
        let url=URL(string:"https://example.org/probe.mp4")!
        var row=Transfer(title:"Probe",site:.web,asset:Resource(kind:.video,urls:[url]),album:false,retries:1,source:url)
        row.phase = .running
        let id=row.generation.uuidString
        guard TransferRecovery.missing(in:row,held:[id]).isEmpty,
              TransferRecovery.missing(in:row,held:[id+":0"]).isEmpty,
              TransferRecovery.missing(in:row,held:[]) == [-1],
              let plan=SegmentPlan.layout(16*SegmentPlan.first,lanes:3,validator:"fixture")
        else{throw Problem("Invalid background request inventory")}
        let receipt=TransferRecovery.Sample(state:.completed,received:84_428,expected:84_428,status:200,error:nil)
        let rejected=TransferRecovery.Sample(state:.completed,received:492,expected:492,status:503,error:nil)
        let dropped=TransferRecovery.Sample(state:.completed,received:1024,expected:84_428,status:200,error:-1005)
        guard receipt.pendingFile,receipt.canShowProgress,!rejected.pendingFile,!dropped.pendingFile
        else{throw Problem("Invalid completed-task delivery state")}
        var observed=row
        observed.observe(bytes:receipt.received,expected:receipt.expected,part:nil,partner:false)
        guard observed.phase == .running,observed.receivedBytes==84_428,observed.progress>0,observed.progress<1
        else{throw Problem("System progress must not mark a file as saved")}
        row.plan=plan
        guard TransferRecovery.missing(in:row,held:[id+":1",id+":3"]) == [2]
        else{throw Problem("Healthy segments would be restarted")}
        for phase in [Transfer.Phase.paused,.cancelled,.finished,.failed] {
            row.phase=phase
            if !TransferRecovery.missing(in:row,held:[]).isEmpty {throw Problem("Stopped transfer would restart")}
        }
        row.phase = .running
        var observation=BackgroundObservation(rows:[row])
        guard !observation.result.advanced,observation.result.completed==0 else{throw Problem("No progress was delivered")}
        row.progress=0.6
        observation.update([row])
        guard observation.result.advanced else{throw Problem("Background progress went missing")}
        row.phase = .finished
        observation.update([row])
        observation.update([row])
        guard observation.result.completed==1,observation.result.total==1 else{throw Problem("Double-counted a callback")}
        return "PASS: background handoff keeps healthy segments, stopped tasks and overlapping finalization holds, callback counts verified"
    }

    private static func pausedFixture()throws->String {
        var work=historyExample()
        work.site = .bili
        let resource=work.videos[0]
        var row=Transfer(title:work.title,site:work.site,asset:resource,album:false,retries:2,source:work.source)
        row.phase = .running
        guard row.canPause,!row.canResume,
              var plan=SegmentPlan.layout(SegmentPlan.first*8,lanes:2,validator:"fixture") else{
            throw Problem("Missing running state or segment plan")
        }
        plan.pieces[1].bytes=128
        row.plan=plan
        row.phase = .paused
        let restored=try JSONDecoder().decode(Transfer.self,from:JSONEncoder().encode(row))
        var repeated=resource
        repeated.id=UUID()
        let choices=[repeated,work.videos[1],work.videos[1]]
        guard restored.canResume,!restored.canPause,!restored.active,
              abs(restored.savedProgress-0.95/8)<0.000001,
              DownloadBatch.available(choices,post:work,queue:[restored]) == [work.videos[1]],
              QueueBatch(items:[restored]).items.isEmpty else{
            throw Problem("Paused work was duplicated or another frame rate was blocked")
        }
        row.phase = .cancelled
        guard !row.canResume,DownloadBatch.available([repeated],post:work,queue:[row]) == [repeated]
        else {throw Problem("Cancelled work remained blocked")}
        return "PASS: paused transfers survive decoding, reserve only their rendition and preserve completed segments"
    }

    // The provider callback is allowed to arrive on a background queue, or
    // even after cancellation. Finishing a stream is safe in both cases.
    private static func readLiveProvider(_ provider:NSItemProvider,types:String)async throws->CGSize {
        let (events,continuation)=AsyncStream<Result<CGSize,Problem>>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let request=provider.loadObject(ofClass:PHLivePhoto.self){ @Sendable object,error in
            if let failure=error {
                let error=failure as NSError
                continuation.yield(.failure(Problem("PHLivePhoto load failed \(error.domain) \(error.code), UTI \(types)")))
            } else if let live=object as? PHLivePhoto,live.size.width>0,live.size.height>0 {
                continuation.yield(.success(live.size))
            } else {
                continuation.yield(.failure(Problem("Provider returned no readable PHLivePhoto, UTI \(types)")))
            }
            continuation.finish()
        }
        let timeout=Task {
            do {try await Task.sleep(for:.seconds(8))} catch {return}
            continuation.finish()
        }
        defer {timeout.cancel();continuation.finish()}
        for await result in events {return try result.get()}
        request.cancel()
        try Task.checkCancellation()
        throw Problem("PHLivePhoto load timed out after 8 seconds, UTI \(types)")
    }

    private static func exportFixture(live:Transfer,still:Transfer)async throws->String {
        do {return try await verifyExport(live:live,still:still)}
        catch let error as Problem {throw error}
        catch {
            // Do not include filesystem paths or arbitrary NSError userInfo in the report.
            let failure=error as NSError
            throw Problem("Export failed \(failure.domain) \(failure.code)")
        }
    }

    private static func verifyExport(live:Transfer,still:Transfer)async throws->String {
        let fm=FileManager.default
        var other=still
        other.id=UUID()
        other.source=URL(string:"https://example.org/queue/"+UUID().uuidString)!
        try fm.createDirectory(at:other.folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:other.folder)}
        try fm.copyItem(at:live.resultURL,to:other.resultURL)
        let batch=QueueBatch(items:[live,still,other,still])
        let originals=[live.resultURL,live.file("paired.mov"),still.resultURL,other.resultURL]
        guard batch.items.count==3,batch.files==originals,
              still.resultURL.lastPathComponent==other.resultURL.lastPathComponent,
              other.asset.id==still.asset.id,
              await batch.duplicates()==Set([live.id,still.id]) else{
            throw Problem("Queue IDs, products or cross-post matches changed")
        }
        let export=try await batch.prepareShare()
        let files=export.files
        guard files.count==3,Set(files.map{$0.lastPathComponent.lowercased()}).count==3,
              files[0].pathExtension.lowercased()=="pvt",
              files.dropFirst().allSatisfy({$0.pathExtension.lowercased()=="jpg"})
        else {throw Problem("Expected a single .pvt and two uniquely named JPEGs")}
        let package=files[0]
        let stem=package.deletingPathExtension().lastPathComponent
        let members=try fm.contentsOfDirectory(at:package,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        guard members.count==3,
              let image=members.first(where:{$0.pathExtension.lowercased()==live.resultURL.pathExtension.lowercased()}),
              let movie=members.first(where:{$0.pathExtension.lowercased()=="mov"}),
              image.deletingPathExtension().lastPathComponent==stem,
              movie.deletingPathExtension().lastPathComponent==stem,
              let plist=members.first(where:{$0.lastPathComponent=="metadata.plist"}),
              let metadata=try PropertyListSerialization.propertyList(from:Data(contentsOf:plist),options:[],format:nil) as? [String:Any],
              !metadata.isEmpty else {throw Problem("Invalid .pvt resource names or metadata")}
        let outputs=[image,movie,files[1],files[2]]
        for (original,copy) in zip(originals,outputs) {
            guard original != copy,fm.contentsEqual(atPath:original.path,andPath:copy.path)
            else {throw Problem("Exported file differs from source")}
        }
        let providers=export.itemProviders()
        let publicTypes=providers.map { provider in
            provider.registeredTypeIdentifiers.filter{$0.hasPrefix("public.") || $0.hasPrefix("com.apple.")}
                .prefix(8).joined(separator:",")
        }.joined(separator:" | ")
        guard providers.count==3,let provider=providers.first,
              provider.canLoadObject(ofClass:PHLivePhoto.self),
              !providers.dropFirst().contains(where:{$0.canLoadObject(ofClass:PHLivePhoto.self)})
        else {throw Problem("Expected one PHLivePhoto in \(providers.count) providers, UTI \(publicTypes)")}
        let size=try await readLiveProvider(provider,types:publicTypes)
        export.cleanup()
        let folder=files[0].deletingLastPathComponent()
        for _ in 0..<60 {
            if !fm.fileExists(atPath:folder.path) {break}
            try await Task.sleep(for:.milliseconds(25))
        }
        guard !fm.fileExists(atPath:folder.path),batch.files==originals
        else {throw Problem("Export cleanup lost an original or retained its temporary files")}
        return "PASS: QueueBatch export native PHLivePhoto \(Int(size.width))x\(Int(size.height)), one .pvt and two JPEGs, bytes and cleanup verified, UTI \(publicTypes)"
    }

    private static func albumFixture(queue:Transfers,live:Transfer,still:Transfer)async->String {
        let existing=QueueBatch(items:[live,still])
        let matches=await existing.duplicates()
        guard matches==Set([live.id,still.id]) else{return "Queue album match failed"}
        let skipped=await existing.save(to:queue,skipping:matches){_,_ in}
        guard skipped.saved==0,skipped.failed==0 else{return "Skipping the whole batch failed"}
        // A stale, absent row fails before PhotoKit. It must not cancel the
        // requested Live Photo re-save or turn the skipped still into a failure.
        var stale=still
        stale.id=UUID()
        let batch=QueueBatch(items:[stale,still,live])
        var progress=[Int](),totals=[Int]()
        let result=await batch.save(to:queue,skipping:matches.subtracting([live.id])){done,total in
            progress.append(done);totals.append(total)
        }
        guard result.saved==1,result.failed==1,progress==[0,1,2],totals==[2,2,2]
        else {return "Queue album save mismatch \(result.saved)/\(result.failed), \(progress)"}
        return "PASS: QueueBatch album skips existing rows, tolerates a stale row and re-saves one Live Photo"
    }

    private static func historyFixture(post:Post,live:Transfer,movie:Transfer)throws->String {
        let fm=FileManager.default
        var incomplete=live
        incomplete.id=UUID()
        try fm.createDirectory(at:incomplete.folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:incomplete.folder)}
        try fm.copyItem(at:live.resultURL,to:incomplete.resultURL)
        let records=[HistoryItem(post)]
        let local=HistoryListing.build(records:records,transfers:[incomplete,live,movie])
        let missing=HistoryListing.build(records:records,transfers:[incomplete])
        guard HistoryListing.readable(live),HistoryListing.readable(movie),!HistoryListing.readable(incomplete),
              QueueBatch(items:[incomplete]).files.isEmpty,
              local.count==1,let partial=local.first,partial.coverage==DownloadCoverage(completed:2,total:3),
              missing.count==1,let empty=missing.first,empty.entry.files.isEmpty,empty.coverage.completed==0
        else {throw Problem("Unreadable pair counted as available")}
        let favoritePartial=HistoryFilter(favoritesOnly:true,status:.partial)
        let complete=DownloadCoverage(completed:3,total:3)
        guard favoritePartial.matches(partial.coverage,favorite:true),
              !favoritePartial.matches(partial.coverage,favorite:false),
              !favoritePartial.matches(complete,favorite:true),
              HistoryFilter(status:.undownloaded).matches(empty.coverage,favorite:false),
              HistoryFilter(status:.downloaded).matches(complete,favorite:false),
              !HistoryFilter(status:.downloaded).matches(partial.coverage,favorite:true)
        else {throw Problem("Incorrect filter intersection")}
        return "PASS: history filters intersect favorites and partial coverage, exclude broken Live Photos"
    }

    private static func favoriteFixture()throws->String {
        func record(_ path:String)->HistoryItem {
            HistoryItem(Post(source:URL(string:"https://example.org/"+path)!,site:.web,title:"Fixture"))
        }
        let a=HistoryFavorites.key(record("file?id=12&sig=old&utm_source=test"))
        let b=HistoryFavorites.key(record("file?sig=new&id=12#preview"))
        guard a==b,a != HistoryFavorites.key(record("file?id=13")),
              HistoryFavorites.key(record("download?token=one")) != HistoryFavorites.key(record("download?token=two"))
        else {throw Problem("Favorite keys failed to preserve content identity")}
        let rows=(1...126).map{record("history/\($0)")}
        let favorites:Set<String>=[HistoryFavorites.key(rows[100])]
        let repeated=rows+[rows[2],record("history/101?utm_source=again"),rows[125]]
        let kept=HistoryItem.retained(repeated,favorites:favorites)
        guard kept.map(\.id)==rows.map(\.id) else{throw Problem("History truncated, reordered or duplicated")}
        return "PASS: favorite retention keeps 126 distinct posts in order and removes repeats with stable keys"
    }

    static func duplicateExample()->Post {
        var sample=historyExample()
        sample.videos=[]
        sample.images[1].key="second-photo"
        var third=sample.images[1]
        third.id=UUID()
        third.key="third-photo"
        sample.images.append(third)
        return sample
    }
    static func mixedExample()->Post {
        var sample=example()
        let still=sample.images[0].urls[0]
        sample.author="Tide"
        sample.images=(1...7).map{Resource(kind:.image,urls:[still],w:1080,h:1440,key:"still-\($0)")}
        let movie=URL(string:"https://media.example.org/preview.mp4")!
        SizeHeader.record(movie,metadata:["contentLength":1080000])
        sample.videos=[Resource(kind:.video,urls:[movie],preview:still,w:720,h:1310,rate:800000,fps:29.97,codec:"H.264")]
        sample.text="傍晚的海面映着最后一束光，远处的山慢慢隐入晚霞。"
        return sample
    }
    static func historyExample()->Post {
        var sample=example()
        sample.source=URL(string:"https://example.org/photo")!
        let still=sample.images[0].urls[0]
        let address=sample.source
        sample.images=[
            Resource(kind:.live,urls:[address],motion:[address],preview:still,w:640,h:480),
            Resource(kind:.image,urls:[still],w:1080,h:1440)
        ]
        sample.videos=[30,60].map{rate in
            Resource(kind:.video,urls:[address],preview:still,w:640,h:480,fps:Double(rate))
        }
        sample.text="自动解析测试"
        return sample
    }
    static func signInFixtures() async throws -> String {
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let browser=WKWebView(frame:CGRect(x:0,y:0,width:390,height:810),configuration:config)
        defer {browser.stopLoading()}
        browser.loadHTMLString("<!doctype html><body></body>",baseURL:URL(string:"https://example.org/"))
        for _ in 0..<60 {
            if !browser.isLoading && browser.url != nil {break}
            try await Task.sleep(for:.milliseconds(100))
        }
        let cases:[(String,String,String)]=[
            ("{loggedIn:{__v_isRef:true,value:true},userInfo:{__v_isRef:true,value:{guest:false,userId:'site-user'}}}","","member"),
            ("{loggedIn:{__v_isRef:true,_value:false},userInfo:{__v_isRef:true,value:{guest:true,userId:'guest'}}}","","guest"),
            ("{loggedIn:false}","<article><a href='/user/profile/author123'>我</a></article>","guest"),
            ("{loggedIn:true,userInfo:{userId:'sample-user'}}","","member"),
            ("{loggedIn:false}","<div class='side-bar'><a href='https://www.xiaohongshu.com/user/profile/sample123'>我</a></div>","member"),
            ("{loggedIn:true,userInfo:{userId:'sample-user'}}","<div class='captcha-container'>Verify</div>","challenge"),
            ("{loggedIn:true,userInfo:{userId:'sample-user'}}","<div class='login-container'>Login</div>","guest"),
            ("{loggedIn:true,userInfo:{guest:true,userId:'anon'}}","","guest"),
            ("{loggedIn:true,userInfo:{}}","<div class='login-container' hidden>Login</div>","unknown")
        ]
        for (index,row) in cases.enumerated(){
            let js="""
            (() => {
              const location={origin:"\(index==0 ? "https://www.rednote.com":"https://www.xiaohongshu.com")",pathname:"/explore"};
              window.__INITIAL_STATE__={user:\(row.0)};
              document.body.innerHTML="\(row.1)";
              return \(RedPage.script);
            })()
            """
            let output=try await browser.evaluateJavaScript(js)
            guard output as? String == row.2 else{throw Problem("WebKit case \(index)")}
        }
        return "PASS: WebKit mainland account checks (\(cases.count) local cases)"
    }
    static func movie(_ file:URL) async throws {
        let writer=try AVAssetWriter(url:file,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:640,AVVideoHeightKey:480])
        let attributes:[String:Any]=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:640,kCVPixelBufferHeightKey as String:480]
        let pix=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:attributes)
        writer.add(input)
        guard writer.startWriting() else{throw Problem("Cannot prepare simulator movie")}
        defer {if writer.status == .writing {writer.cancelWriting()}}
        writer.startSession(atSourceTime:.zero)
        let inputDeadline=ContinuousClock.now.advanced(by:.seconds(25))
        let ctx=CIContext(options:[.useSoftwareRenderer:true])
        for i in 0..<60 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else {throw Problem("Simulator writer stopped before frame \(i), status \(writer.status.rawValue)")}
                guard ContinuousClock.now<inputDeadline else {throw Problem("Simulator writer stalled at frame \(i)")}
                try await Task.sleep(for:.milliseconds(5))
            }
            try Task.checkCancellation()
            var pixel:CVPixelBuffer?
            guard let pool=pix.pixelBufferPool,CVPixelBufferPoolCreatePixelBuffer(nil,pool,&pixel)==0,let pixel=pixel else{throw Problem("Cannot allocate test frame")}
            let color=CIColor(red:CGFloat(i)/90.0,green:0.6,blue:0.8)
            ctx.render(CIImage(color:color).cropped(to:CGRect(x:0,y:0,width:640,height:480)),to:pixel)
            guard pix.append(pixel,withPresentationTime:CMTime(value:Int64(i),timescale:30)) else {throw Problem("Frame append failed")}
        }
        input.markAsFinished()
        // A task group would wait for a stuck AVFoundation child even after
        // cancellation. End this probe independently if finalization stalls.
        let (events,done)=AsyncStream<Bool>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let finish=Task { @MainActor in
            await writer.finishWriting()
            done.yield(true)
            done.finish()
        }
        let timer=Task {
            do {try await Task.sleep(for:.seconds(15))} catch {return}
            done.finish()
        }
        defer {timer.cancel();finish.cancel();done.finish()}
        var completed=false
        for await _ in events {completed=true;break}
        try Task.checkCancellation()
        guard completed else {throw Problem("Simulator writer finalization timed out")}
        guard writer.status == .completed else{throw Problem("Test movie failed")}
    }
}
#endif
