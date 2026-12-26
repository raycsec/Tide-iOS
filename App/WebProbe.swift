#if DEBUG && targetEnvironment(simulator)
import Foundation
import AVFoundation

/// Integrates WebKit, parsing, URLSession and assembly with a generated silent
/// video on a loopback-only fixture server. No third-party URLs or account state.
@MainActor enum WebProbe {
    static func run()async->Post? {
        let args=ProcessInfo.processInfo.arguments
        guard let index=args.firstIndex(of:"-WebTransferProbe"),args.count>index+2,
              let port=UInt16(args[index+1]),port>1023,
              let token=UUID(uuidString:args[index+2])?.uuidString,
              let host=URL(string:"http://127.0.0.1:\(port)/\(token)/") else{return nil}
        let root=URL.documentsDirectory.appendingPathComponent("WebTest-"+token,isDirectory:true)
        let queue=Transfers.shared
        let fm=FileManager.default
        var messages=[String]()
        var ids=[UUID]()
        func report(_ line:String) {
            messages.append(line)
            try? (messages.joined(separator:"\n")+"\n").write(to:root.appendingPathComponent("report"),atomically:true,encoding:.utf8)
        }
        defer {
            for id in ids {
                if let item=queue.rows.first(where:{$0.id==id}) {
                    if item.canPause {queue.cancel(item)}
                    queue.remove(item)
                }
            }
        }
        do {
            guard let source=queue.rows.first(where:{$0.phase == .finished && $0.asset.kind == .live && $0.title=="Sunset · 01"
                    && $0.source?.absoluteString=="https://example.org/photo" && HistoryListing.readable($0)}) else{throw Problem("No synthetic video")}
            let original=try Data(contentsOf:source.secondary)
            guard original.count>2048 else{throw Problem("Short synthetic video")}
            if let preview=SimulatorProbe.example().cover {
                try Data(contentsOf:preview).write(to:root.appendingPathComponent("image.png"),options:.atomic)
            }
            try original.write(to:root.appendingPathComponent("sample.mp4"),options:.atomic)
            // Exercise the same resolver, retry policy and archive as the app.
            let target=host.appendingPathComponent("diagnostic.html").appending(queryItems:[
                URLQueryItem(name:"token",value:"DO-NOT-EXPORT-QUERY"),URLQueryItem(name:"w",value:"640")
            ])
            let testPost=try await Resolver.resolve(target,retries:1,preview:true,origin:"simulator")
            let key=RequestTrace.short(testPost.id)
            let log=await DiagnosticLog.entries().filter{$0.trace==key}
            let calls=log.filter{$0.event == .request && $0.fields?["stage"]=="web.document"}
            guard testPost.images.count==1,calls.count==2,Set(calls.compactMap{$0.fields?["request_id"]}).count==2,
                  log.contains(where:{$0.event == .httpFailure && $0.code==403 && $0.fields?["server.code"]=="10008" &&
                      $0.fields?["server.message"]?.contains("permission denied")==true && $0.attempt==1}),
                  log.contains(where:{$0.event == .resolveRetry && $0.fields?["backoff_ms"]=="350"}),
                  log.contains(where:{$0.event == .response && $0.code==200 && $0.attempt==2}),
                  log.contains(where:{$0.event == .resolved && $0.fields?["images"]=="1"}) else{
                throw Problem("Diagnostic HTTP trace did not contain 403, retry and successful parse")
            }
            report("PASS: one trace linked two HTTP GETs, 403 server code 10008, retry 350 ms, 200 and parsed image")
            let url=host.appendingPathComponent("index.html")
            let ordered=try await WebConcurrency.ordered(Array(0..<128),workers:4){index in
                try await Task.sleep(for:.milliseconds(1+index%4))
                return index
            }
            guard ordered==Array(0..<128) else{throw Problem("Parallel parser ordering failed")}
            report("PASS: 128 parallel work items retained source order")
            let quick=try await Resolver.resolve(url,retries:0,preview:true)
            guard quick.images.count==4,quick.webScan?.pending.isEmpty==false else{throw Problem("Missing incremental preview")}
            let first=try await ExpandedWeb.supplement(quick)
            guard first.images.first?.id==quick.images.first?.id else{throw Problem("Initial selection was lost")}
            guard first.clipGroups.count==4,first.videos.count==5,first.images.count==6,
                  first.webScan?.protectedStreams==1,first.webScan?.related.count==1 else{
                throw Problem("Static counts \(first.clipGroups.count) \(first.videos.count) \(first.images.count) \(first.webScan?.protectedStreams ?? -1)")
            }
            let related=try await ExpandedWeb.gallery(first,enabled:true)
            guard related.images.count==7 else{throw Problem("Related images \(related.images.count)")}
            let checked=try await ExpandedWeb.verify(related){_,_ in}
            guard checked.removed==1,checked.post.images.count==6 else{throw Problem("HEAD verify \(checked.removed) \(checked.post.images.count)")}
            report("PASS: web embeds, CSS, linked images, two independent direct clips, linked page and dead link filtering")
            var post=checked.post
            var scanOK=false
            do {
                let rendered=try await RenderedPage.silent(url)
                let combined=try await RenderedMedia.merge(rendered,into:checked.post)
                let lazy=combined.images.contains(where:{$0.urls.first?.lastPathComponent=="scroll.png"})
                let shadow=combined.images.contains(where:{$0.urls.first?.lastPathComponent=="shadow.png"})
                if lazy && shadow && combined.webScan?.protectedStreams==1 && combined.images.count==8 {
                    report("PASS: repeated scan did not restore 404 links or double-count protected streams")
                    scanOK=true;post=combined
                    report("PASS: silent offscreen WKWebView scroll and shadow DOM without presenting a browser")
                } else {
                    report("WebKit sample count \(rendered.count), scroll \(lazy), shadow \(shadow), photos \(combined.images.count), excluded \(combined.webScan?.protectedStreams ?? -1)")
                }
            }catch {
                report("WebKit rendering error \((error as NSError).domain) \((error as NSError).code)")
            }
            let choices=ShortcutMedia.select(post,kind:"video",videoLimit:0)
            guard let hls=choices.first(where:{$0.stream?.kind == .hls}),
                  let dash=choices.first(where:{$0.stream?.kind == .dash}),hls.w==1280,
                  hls.urls.first?.lastPathComponent=="hi.m3u8",choices.count==4 else{throw Problem("Incorrect rendition choice \(choices.count)")}
            guard post.historyKeys.count==post.images.count+4 else{throw Problem("Independent video identity mismatch")}
            for sample in [hls,dash] {
                guard let id=queue.enqueue([sample],post:post,album:false,retries:2).first else{throw Problem("Enqueue failed")}
                ids.append(id)
                let end=ContinuousClock.now.advanced(by:.seconds(105))
                while ContinuousClock.now<end {
                    guard let item=queue.rows.first(where:{$0.id==id}) else{throw Problem("Queue item missing")}
                    if item.phase == .failed {throw Problem("Stream failed \(item.message.prefix(85))")}
                    if item.phase == .finished {
                        guard item.progress==1,try Data(contentsOf:item.resultURL)==original,
                              !fm.fileExists(atPath:item.streamFolder.path),
                              try await AVURLAsset(url:item.resultURL).loadTracks(withMediaType:.video).first != nil else{
                            throw Problem("Saved video or cleanup mismatch")
                        }
                        report("PASS: \(item.streamName) original movie bytes, video track, queue completion and scratch cleanup")
                        break
                    }
                    try await Task.sleep(for:.milliseconds(180))
                }
                guard queue.rows.contains(where:{$0.id==id && $0.phase == .finished}) else{throw Problem("Stream timeout")}
            }
            guard scanOK else{throw Problem("WebKit discovery incomplete")}
            // The server closes the first connection after GET and before
            // writing a status line. Check both the queue and the actual disk.
            let lostURL=host.appendingPathComponent("reconnect.jpg")
            let photo=Resource(kind:.image,urls:[lostURL])
            let interrupted=Post(source:lostURL,site:.web,title:"Connection loss",images:[photo])
            guard let dropped=queue.enqueue([photo],post:interrupted,album:false,retries:1).first else{
                throw Problem("Interrupted download enqueue failed")
            }
            ids.append(dropped)
            let limit=ContinuousClock.now.advanced(by:.seconds(100))
            while ContinuousClock.now<limit,queue.rows.contains(where:{$0.id==dropped && $0.active}) {
                try await Task.sleep(for:.milliseconds(150))
            }
            guard let restored=queue.rows.first(where:{$0.id==dropped}),restored.phase == .finished,
                  restored.progress==1,restored.exportFiles.count==1,
                  queue.rows.filter({$0.traceID==interrupted.id}).count==1,
                  Transfer.readAll().filter({$0.traceID==interrupted.id && $0.phase == .finished}).count==1,
                  try Data(contentsOf:restored.resultURL)==Data(contentsOf:root.appendingPathComponent("image.png"))
            else {throw Problem("Connection loss recovery did not persist exactly one original image")}
            let reconnect=RequestTrace.short(interrupted.id)
            let normal=RequestTrace.short(post.id)
            let all=await DiagnosticLog.entries().filter{$0.trace==key || $0.trace==normal || $0.trace==reconnect}
            let restoredLog=all.filter{$0.trace==reconnect}
            guard restoredLog.filter({$0.event == .completed}).count==1,
                  restoredLog.filter({$0.event == .queued}).count==1,
                  restoredLog.filter({$0.event == .response && $0.code==200}).count==1 else{
                throw Problem("Incomplete diagnostic timeline after connection loss")
            }
            report("PASS: dropped connection before status, one queue row, one matching original, one persisted completion")
            guard all.contains(where:{$0.event == .httpFailure && $0.code==503 && $0.task != nil}),
                  all.contains(where:{$0.event == .retry && $0.task != nil}),
                  all.contains(where:{$0.event == .completed && $0.task != nil})
            else {throw Problem("Missing stream retry and completion in diagnostic archive")}
            let archive=try DiagnosticArchive.package(name:"Tide.txt",entries:all)
            guard archive.range(of:Data(token.utf8))==nil,archive.range(of:Data("DO-NOT-EXPORT".utf8))==nil
            else {throw Problem("Unexpected diagnostic field")}
            try archive.write(to:root.appendingPathComponent("DiagnosticsSample.zip"),options:.atomic)
            report("PASS: exported HTTP 503, isolated segment retry and completed transfer in diagnostic archive")
            let group = (0..<12).map { index in
                Resource(kind:.image, urls:[host.appendingPathComponent(
                    index == 10 ? "oversized-error.png" : "queued-\(index).png")])
            }
            let demo=Post(source:url,site:.web,title:"Bounded gallery",images:group)
            let batch=queue.enqueue(group,post:demo,album:false,retries:1)
            ids.append(contentsOf:batch)
            let selected=Set(batch)
            let started=queue.transfers(matching:selected)
            guard batch.count==12,started.filter(\.pendingAdmission).count==4,
                  started.filter({$0.phase == .running}).count==8,
                  let last=queue.transfer(batch[11]),last.pendingAdmission else{
                throw Problem("Gallery was not admitted in bounded order")
            }
            queue.cancel(last)
            let deadline=ContinuousClock.now.advanced(by:.seconds(75))
            while ContinuousClock.now<deadline {
                let rows=queue.transfers(matching:selected)
                guard rows.filter({$0.active && !$0.pendingAdmission}).count<=8 else{
                    throw Problem("Gallery concurrency limit exceeded")
                }
                if !rows.contains(where:\.active) {break}
                try await Task.sleep(for:.milliseconds(100))
            }
            let gallery=Transfer.readAll().filter{selected.contains($0.id)}
            let reference=try Data(contentsOf:root.appendingPathComponent("image.png"))
            guard gallery.count==12,gallery.filter({$0.phase == .finished}).count==10,
                  gallery.first(where:{$0.id==last.id})?.phase == .cancelled,
                  let rejected=gallery.first(where:{$0.id==batch[10]}),rejected.phase == .failed,
                  rejected.responseIssueCode==URLError.Code.dataLengthExceedsMaximum.rawValue,
                  rejected.attempt==0,rejected.exportFiles.isEmpty,queue.canHandoff(selected) else{
                throw Problem("Rejected body, cancellation or gallery handoff mismatch")
            }
            for entry in gallery where entry.phase == .finished {
                guard entry.expectedBytes==Int64(reference.count),try Data(contentsOf:entry.resultURL)==reference else{
                    throw Problem("Original bytes changed while waiting")
                }
            }
            report("PASS: bounded 12-item gallery, 8 active, 4 deferred, 10 intact images, one rejected without retry, one cancelled before registration")
            report("PASS: web transfer suite complete")
            var result=post
            result.title="城市影像 · 夏日特辑"
            let thumbnail=SimulatorProbe.example().images.first?.urls.first
            for i in result.videos.indices {result.videos[i].preview=thumbnail}
            return result
        }catch{
            let detail=(error as? Problem)?.message ?? (error as? StreamIssue)?.rawValue ?? String((error as NSError).code)
            report("FAIL: web transfer fixture "+detail)
            return nil
        }
    }
}
#endif
