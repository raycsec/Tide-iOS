import Foundation
import ImageIO
import UniformTypeIdentifiers
#if MAIN_APP
import UIKit
#endif

struct PhotoVersion:Identifiable,Hashable,Sendable {
    let url:URL
    let format:String
    let w:Int
    let h:Int
    let bytes:Int64?
    var id:URL {url}
    var resolution:String {w>0 && h>0 ? "\(w) × \(h)":tr("未知")}
    var area:Int64 {
        guard (1...131072).contains(w), (1...131072).contains(h) else { return 0 }
        return Int64(w) * Int64(h)
    }
    static let preferences=["AUTO","JPEG","PNG","HEIC","WebP","AVIF","GIF"]
    static func format(_ name:String)->String {
        switch name.lowercased(){
        case "jpeg","jpg","jpe":return "JPEG"
        case "heic","heif":return "HEIC"
        case "webp":return "WebP"
        case "":return tr("未知")
        default:return name.uppercased()
        }
    }
    static func ranked(_ options:[PhotoVersion],preference:String,live:Bool)->[PhotoVersion] {
        let order=options.sorted{$0.area>$1.area}
        let preferred=live ? "JPEG":preference
        if preferred=="AUTO" {return order}
        return order.filter{$0.format==preferred}+order.filter{$0.format != preferred}
    }
    static func resolve(_ item:Resource,versions:[PhotoVersion],preference:String,manual:URL?)->Resource {
        guard item.kind != .video, item.redLimited == nil, let primary=item.urls.first else{return item}
        var image=item
        let live=item.kind == .live || !item.motion.isEmpty
        let sorted=ranked(versions,preference:preference,live:live)
        let exact=sorted.first{$0.url==manual}
        guard var first=exact ?? sorted.first else{return item}
        image.photoSource=item.photoSource ?? primary
        if exact != nil {
            image.urls=[first.url]
            if let count = item.redOriginalCount {
                image.redOriginalCount = item.urls.prefix(count).contains(first.url) ? 1 : 0
            }
        } else if let count = item.redOriginalCount, preference == "AUTO",
                  !live || sorted.contains(where: { $0.format == "JPEG" && item.urls.prefix(count).contains($0.url) }) {
            image.urls = RedPhoto.ranked(item, measured: sorted.map(\.url))
            guard let chosen = sorted.first(where: { $0.url == image.urls.first }) else { return image }
            first = chosen
        } else {
            let known=Set(sorted.map(\.url))
            let more=item.urls.filter{!known.contains($0)}
            image.urls=sorted.map(\.url)+more
            if let count = item.redOriginalCount {
                let originals = Set(item.urls.prefix(count))
                image.redOriginalCount = image.urls.prefix(while: originals.contains).count
            }
            // A CDN can reject byte ranges but serve the full original.
            // Keep that original first if no explicit format matched.
            if !known.contains(primary),!item.key.isEmpty,
               (preference=="AUTO" || first.format != preference),!live {
                image.urls=[primary]+image.urls.filter{$0 != primary}
                return image
            }
        }
        image.codec=first.format
        if first.w>0 && first.h>0 {image.w=first.w;image.h=first.h}
        return image
    }
}

/// Read a bounded prefix, inspect its actual image type and dimensions and
/// keep only metadata. The original URL is used for the full download.
actor PhotoInspector {
    static let shared=PhotoInspector()
    private struct Flight {
        let id:UUID
        let task:Task<Void,Never>
    }
    private struct Lookup {
        let urls:[URL]
        let site:Site
        let purpose:Purpose
        let deadline:ContinuousClock.Instant
        let signal:AsyncStream<Void>.Continuation
    }
    private enum Purpose:Int {
        case download,visible,warm
        // One deadline per selection, independent of image count or mirrors.
        var budget:Duration {
            switch self {
            case .download:return .milliseconds(350)
            case .visible:return .seconds(2)
            case .warm:return .seconds(4)
            }
        }
    }
    private var results=[URL:PhotoVersion]()
    private var unavailable=[URL:ContinuousClock.Instant]()
    private var flights=[URL:Flight]()
    // A cancelled ImageIO or URLSession read can still own resources.
    // Purging or detaching its last waiter does not release its slot yet.
    private var running=Set<UUID>()
    private var waiting=[UUID:Lookup]()
    private var epoch=UUID()
    private let session:URLSession
    init(){
        let c=URLSessionConfiguration.ephemeral
        c.httpCookieStorage=HTTPCookieStorage.shared
        c.urlCache=nil
        c.httpMaximumConnectionsPerHost=4
        c.timeoutIntervalForRequest=3
        c.timeoutIntervalForResource=5
        session=URLSession(configuration:c)
    }
    func purge(){
        epoch=UUID()
        waiting.values.forEach{$0.signal.finish()}
        waiting.removeAll()
        flights.values.forEach{$0.task.cancel()}
        flights.removeAll()
        results.removeAll()
        unavailable.removeAll()
    }
    private static func eligible(_ item:Resource)->Bool {
        item.kind != .video && item.photoSource==nil && item.urls.count>1
    }
    // Inspect originals across the batch before spending time on every mirror
    // of a single image. Duplicate URLs share both probes and metadata.
    private static func candidates(_ items:[Resource],limit:Int=1024)->[URL] {
        let sources=items.filter(eligible).map(\.urls)
        var seen=Set<URL>(), urls=[URL]()
        for column in 0..<(sources.map(\.count).max() ?? 0) {
            for row in sources where row.indices.contains(column) && seen.insert(row[column]).inserted {
                urls.append(row[column])
                if urls.count == limit { return urls }
            }
        }
        return urls
    }
    // Bound speculative work before building the URL list. Visible cells,
    // the format picker and explicit downloads retain their own budgets.
    static let warmLimit=12
    static func prewarm(_ items:[Resource],site:Site) async {
        guard site != .web,!Task.isCancelled else{return}
        let urls=candidates(Array(items.prefix(warmLimit)),limit:warmLimit)
        await shared.collect(urls,site:site,purpose:.warm)
    }
    static func downloadDeadline()->ContinuousClock.Instant {
        ContinuousClock.now.advanced(by:Purpose.download.budget)
    }
    static func prepared(_ items:[Resource],site:Site,preference:String,
                         until deadline:ContinuousClock.Instant = downloadDeadline())async->[Resource] {
        guard !Task.isCancelled else{return items}
        if ContinuousClock.now < deadline {
            await shared.collect(candidates(items),site:site,purpose:.download,until:deadline)
        }
        guard !Task.isCancelled else{return items}
        return await cachedSelection(items,preference:preference)
    }
    static func cachedSelection(_ items:[Resource],preference:String)async->[Resource] {
        await shared.selected(items,preference:preference)
    }
    private func selected(_ items:[Resource],preference:String)->[Resource] {
        items.map{item in
            guard Self.eligible(item) else{return item}
            let options=item.urls.compactMap{results[$0]}
            return PhotoVersion.resolve(item,versions:options,preference:preference,manual:nil)
        }
    }
    static func inspect(_ item:Resource,site:Site) async -> [PhotoVersion] {
        let urls=item.urls
        await shared.collect(urls,site:site,purpose:.visible)
        return await shared.known(urls)
    }
    /// A background probe is time boxed. Opening the sheet must still offer
    /// versions which were slow or temporarily unavailable during that probe.
    static func complete(_ item:Resource, site:Site, known:[PhotoVersion]) async -> [PhotoVersion] {
        var byURL = [URL:PhotoVersion]()
        for version in known {byURL[version.url]=version}
        let missing=item.urls.filter{byURL[$0]==nil}
        if !missing.isEmpty {
            await shared.collect(missing,site:site,purpose:.visible,retryUnavailable:true)
            for version in await shared.known(missing) {byURL[version.url]=version}
        }
        return item.urls.compactMap{byURL.removeValue(forKey:$0)}
    }
    private func known(_ urls:[URL])->[PhotoVersion] {urls.compactMap{results[$0]}}

    // Called before the preview is downsampled. Never transfer a CGImageSource
    // between actors or infer original dimensions from a resized UIImage.
    static func details(_ source:CGImageSource,for url:URL,bytes:Int?)->PhotoVersion? {
        metadata(source,url:url,bytes:bytes.map(Int64.init) ?? SizeHeader.declared(url))
    }
    func remember(_ version:PhotoVersion){
        guard !Task.isCancelled else {return}
        let url=version.url
        if results[url]?.bytes != nil && version.bytes==nil {return}
        flights.removeValue(forKey:url)?.task.cancel()
        store(version)
        pump()
    }
    private func store(_ version:PhotoVersion) {
        if results.count>=1024,results[version.url]==nil,let old=results.keys.first {
            results[old]=nil
        }
        results[version.url]=version
        unavailable[version.url]=nil
        if let size=version.bytes {SizeHeader.record(version.url,metadata:["size":size])}
    }
    #if MAIN_APP
    @MainActor private static func watch(_ signal:AsyncStream<Void>.Continuation)->NSObjectProtocol? {
        guard UIApplication.shared.applicationState == .active else{return nil}
        return NotificationCenter.default.addObserver(forName:UIApplication.willResignActiveNotification,object:nil,queue:nil){_ in
            signal.finish()
        }
    }
    #endif
    private func collect(_ urls:[URL],site:Site,purpose:Purpose,retryUnavailable:Bool=false,
                         until stop:ContinuousClock.Instant?=nil) async {
        guard !Task.isCancelled,!urls.isEmpty else{return}
        let ticket=epoch
        let now=ContinuousClock.now
        if let stop, stop<=now {return}
        unavailable=unavailable.filter{$0.value>now}
        if retryUnavailable {for url in urls {unavailable[url]=nil}}
        let missing=Array(urls.lazy.filter{self.results[$0]==nil && self.unavailable[$0]==nil}.prefix(1024))
        guard !missing.isEmpty else{return}
        let (stream,signal)=AsyncStream<Void>.makeStream()
        #if MAIN_APP
        var observer:NSObjectProtocol?
        if missing.contains(where:{!$0.isFileURL}) {
            guard let listener=await Self.watch(signal) else{return}
            observer=listener
        }
        defer {if let observer {NotificationCenter.default.removeObserver(observer)}}
        #endif
        guard !Task.isCancelled, ticket == epoch else{return}
        let id=UUID()
        // File reads have no network round trip. A cold ImageIO start may
        // be delayed by system load. Keep the short download budget intact.
        let localRead = purpose == .visible && missing.allSatisfy(\.isFileURL)
        let deadline=stop ?? now.advanced(by:localRead ? .seconds(8):purpose.budget)
        guard deadline>ContinuousClock.now else{return}
        let timer=Task {
            do {try await Task.sleep(until:deadline,clock:.continuous)}catch{return}
            signal.finish()
        }
        waiting[id]=Lookup(urls:missing,site:site,purpose:purpose,deadline:deadline,signal:signal)
        pump()
        // Waiting on an unstructured network task's value would outlive the
        // timeout. Only the completion signal is awaited by the caller.
        for await _ in stream {}
        timer.cancel()
        waiting[id]=nil
        let redundant=flights.keys.filter{url in !waiting.values.contains{$0.urls.contains(url)}}
        for url in redundant {flights.removeValue(forKey:url)?.task.cancel()}
        pump()
    }
    private func pump(){
        for (id,request) in waiting.sorted(by:{$0.value.purpose.rawValue<$1.value.purpose.rawValue}) {
            guard request.deadline>ContinuousClock.now else {
                waiting[id]=nil
                request.signal.finish()
                continue
            }
            var complete=true
            for url in request.urls where results[url]==nil && unavailable[url]==nil {
                complete=false
                let concurrent=request.site == .web ? WebConcurrency.workers:(request.purpose == .warm ? 4:6)
                guard running.count<concurrent else{break}
                if flights[url] != nil {continue}
                let ticket=UUID(),network=session,site=request.site,deadline=request.deadline
                let priority:TaskPriority = request.purpose == .warm ? .utility:.userInitiated
                running.insert(ticket)
                let task=Task.detached(priority:priority){[weak self] in
                    // The resignation notification can end multiple streams
                    // before their independent cleanup callbacks run.
                    var active = true
                    #if MAIN_APP
                    if !url.isFileURL, !Task.isCancelled {
                        active = await MainActor.run { UIApplication.shared.applicationState == .active }
                    }
                    #endif
                    let start = active && !Task.isCancelled && ContinuousClock.now < deadline
                    let value = start ? await Self.read(url,site:site,network:network) : nil
                    await self?.finished(url,ticket:ticket,value:value,skipped:!start || Task.isCancelled,
                                         inactiveOwner:active ? nil : id)
                }
                flights[url]=Flight(id:ticket,task:task)
            }
            if complete {
                waiting[id]=nil
                request.signal.finish()
            }
        }
    }
    private func finished(_ url:URL,ticket:UUID,value:PhotoVersion?,skipped:Bool,inactiveOwner:UUID?){
        running.remove(ticket)
        defer {pump()}
        guard flights[url]?.id==ticket else{return}
        flights[url]=nil
        // A delayed resignation notification must not requeue this lookup.
        // A newer foreground waiter for the same URL still owns its own lookup.
        if let id=inactiveOwner {waiting.removeValue(forKey:id)?.signal.finish()}
        guard !skipped else{return}
        if let value {store(value)}
        else{
            if unavailable.count>=1024,let old=unavailable.keys.first { unavailable[old]=nil }
            unavailable[url]=ContinuousClock.now.advanced(by:.seconds(15))
        }
    }
    private static func read(_ url:URL,site:Site,network:URLSession) async ->PhotoVersion? {
        guard !Task.isCancelled else{return nil}
        let began=RequestTrace.now
        var probe:URLRequest?
        do {
            let source:CGImageSource
            let size:Int64?
            if url.isFileURL {
                guard let src=CGImageSourceCreateWithURL(url as CFURL,nil) else{return nil}
                source=src
                size=(try url.resourceValues(forKeys:[.fileSizeKey]).fileSize).map(Int64.init)
            } else {
                var request=Resolver.request(url,site:site)
                request.timeoutInterval=3
                request.setValue("bytes=0-65535",forHTTPHeaderField:"Range")
                request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                probe=request
                let (stream,reply)=try await network.bytes(for:request)
                defer{stream.task.cancel()}
                guard let http=reply as? HTTPURLResponse,
                      http.statusCode==200 || SizeHeader.partial(http)?.start==0,
                      !(http.mimeType ?? "").contains("html") else{
                    RequestTrace.readFailure(request,reply,stage:"image.variant",reason:"media.invalid",start:began)
                    return nil
                }
                size=SizeHeader.length(http) ?? SizeHeader.declared(url)
                source=CGImageSourceCreateIncremental(nil)
                var data=Data()
                for try await byte in stream {
                    data.append(byte)
                    if data.count==1024 || data.count==4096 || data.count==16384 {
                        try Task.checkCancellation()
                        CGImageSourceUpdateData(source,data as CFData,false)
                        if let version=metadata(source,url:url,bytes:size),version.w>0,version.h>0 {return version}
                    }
                    if data.count>=65536 {break}
                }
                CGImageSourceUpdateData(source,data as CFData,size==Int64(data.count))
            }
            return metadata(source,url:url,bytes:size)
        } catch {
            if let probe {RequestTrace.readFailure(probe,stage:"image.variant",reason:"read",start:began,error:error)}
            return nil
        }
    }
    private static func metadata(_ source:CGImageSource,url:URL,bytes:Int64?)->PhotoVersion? {
        guard let type=CGImageSourceGetType(source) as String?,
              let ext=UTType(type)?.preferredFilenameExtension else{return nil}
        let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
        let width=props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height=props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width>=0,height>=0,width<=131072,height<=131072 else{return nil}
        return PhotoVersion(url:url,format:PhotoVersion.format(ext),w:width,h:height,bytes:bytes)
    }
}
