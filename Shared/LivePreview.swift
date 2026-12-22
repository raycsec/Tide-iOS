import SwiftUI
import Photos
import PhotosUI
import CryptoKit

struct PreviewPair:Sendable {
    let still:URL
    let clip:URL
    func load(pixels:CGFloat)async->PHLivePhoto? {
        guard !Task.isCancelled else{return nil}
        let (results,pipe)=AsyncStream<PHLivePhoto>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let id=PHLivePhoto.request(withResourceFileURLs:[still,clip],placeholderImage:nil,
                                   targetSize:CGSize(width:pixels,height:pixels),contentMode:.aspectFit){photo,info in
            guard info[PHLivePhotoInfoIsDegradedKey] as? Bool != true else{return}
            if let photo {pipe.yield(photo)}
            pipe.finish()
        }
        let timer=Task {
            do {try await Task.sleep(for:.seconds(8))}catch{return}
            pipe.finish()
        }
        defer {
            timer.cancel()
            pipe.finish()
            PHLivePhoto.cancelRequest(withRequestID:id)
        }
        for await photo in results {return Task.isCancelled ? nil:photo}
        return nil
    }
}

extension Transfer {
    var localPreview:Resource {
        var copy=asset
        copy.urls=[resultURL]
        copy.preview=asset.kind == .video ? asset.preview:resultURL
        copy.audio=[];copy.sounds=[];copy.stream=nil
        copy.motion=asset.kind == .live ? [file("paired.mov")]:[]
        return copy
    }
}

actor PairCache {
    static let shared=PairCache()
    private let root=URL.cachesDirectory.appendingPathComponent("TidePaired",isDirectory:true)
    private struct Job {
        let resource:Resource
        let site:Site
        var urgent:Bool
        var readers=[UUID:CheckedContinuation<PreviewPair?,Never>]()
        var task:Task<Void,Never>?
    }
    private var flights=[String:Job]()
    private var inUse=0
    private var backlog=[String]()
    private var didPrune=false

    private func schedule() {
        #if MAIN_APP
        let limit=2
        #else
        let limit=1
        #endif
        while inUse<limit,!backlog.isEmpty {
            let key=backlog.removeFirst()
            guard let job=flights[key],job.task==nil else{continue}
            let directory=root.appendingPathComponent(key,isDirectory:true)
            let resource=job.resource,site=job.site
            inUse+=1
            flights[key]?.task=Task(priority:job.urgent ? .userInitiated:.utility){
                let value=await build(resource,site:site,directory:directory)
                complete(key,value)
            }
        }
    }
    private func leave(_ key:String,reader:UUID) {
        guard let waiting=flights[key]?.readers.removeValue(forKey:reader) else{return}
        waiting.resume(returning:nil)
        guard flights[key]?.readers.isEmpty==true else{return}
        if let task=flights[key]?.task {
            // Keep the folder reserved until its writer exits. A new request
            // for the same pair may arrive during the cancellation callback.
            task.cancel()
        } else {
            flights[key]=nil
            backlog.removeAll{$0==key}
        }
    }
    private func complete(_ key:String,_ value:PreviewPair?) {
        guard var job=flights.removeValue(forKey:key) else{return}
        inUse-=1
        if value==nil,job.task?.isCancelled==true,!job.readers.isEmpty {
            job.task=nil
            flights[key]=job
            if job.urgent {backlog.insert(key,at:0)}else{backlog.append(key)}
        }else{
            for reader in job.readers.values {reader.resume(returning:value)}
        }
        schedule()
        if flights.isEmpty {prune()}
    }
    private func cached(_ directory:URL)->PreviewPair? {
        let pair=PreviewPair(still:directory.appendingPathComponent("still.jpg"),clip:directory.appendingPathComponent("paired.mov"))
        let fm=FileManager.default
        guard fm.isReadableFile(atPath:pair.still.path),fm.isReadableFile(atPath:pair.clip.path) else{return nil}
        return pair
    }
    func purge(){prune(all:true)}
    func trim(){prune()}
    private func prune(all:Bool=false) {
        let fm=FileManager.default
        let urls=(try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
        let now=Date()
        let dirs=urls.map{($0,(try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast)}
        var budget=256*1024*1024
        for (u,date) in dirs.sorted(by:{$0.1>$1.1}) {
            guard flights[u.lastPathComponent]==nil,u.lastPathComponent.count==64 else{continue}
            let size=["paired.mov","still.jpg"].reduce(0){total,name in
                total+((try? u.appendingPathComponent(name).resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
            }
            if all || now.timeIntervalSince(date)>24*3600 || size>budget || size==0 {
                try? fm.removeItem(at:u)
            } else {budget-=size}
        }
    }
    private static func get(_ urls:[URL],site:Site,to file:URL) async throws {
        for url in urls.prefix(3) {
            try Task.checkCancellation()
            do {
                let (temp,response)=try await URLSession.shared.download(for:Resolver.request(url,site:site))
                defer {try? FileManager.default.removeItem(at:temp)}
                guard let http=response as? HTTPURLResponse,(200..<300).contains(http.statusCode),
                      !(http.mimeType ?? "").contains("html") else{continue}
                try FileManager.default.moveItem(at:temp,to:file)
                return
            }catch {continue}
        }
        throw Problem("实况视频轨缺失，请重新解析。")
    }
    private func build(_ resource:Resource,site:Site,directory:URL) async ->PreviewPair? {
        guard !Task.isCancelled else{return nil}
        let fm=FileManager.default
        let source=directory.appendingPathComponent("image")
        let video=directory.appendingPathComponent("video")
        let pair=PreviewPair(still:directory.appendingPathComponent("still.jpg"),clip:directory.appendingPathComponent("paired.mov"))
        if fm.fileExists(atPath:pair.still.path) && fm.fileExists(atPath:pair.clip.path) {return pair}
        do {
            try? fm.removeItem(at:directory)
            try fm.createDirectory(at:directory,withIntermediateDirectories:true)
            defer {try? fm.removeItem(at:source);try? fm.removeItem(at:video)}
            async let image:Void=Self.get(resource.urls,site:site,to:source)
            async let clip:Void=Self.get(resource.motion,site:site,to:video)
            _=try await (image,clip)
            try Task.checkCancellation()
            try await Library.pair(source,motion:video,output:pair.still,video:pair.clip)
            return pair
        }catch{
            try? fm.removeItem(at:directory)
            return nil
        }
    }
    func pair(_ resource:Resource,site:Site,full:Bool=false) async -> PreviewPair? {
        guard !Task.isCancelled,let u=resource.urls.first,let v=resource.motion.first else{return nil}
        if u.isFileURL && v.isFileURL {return PreviewPair(still:u,clip:v)}
        guard !u.isFileURL && !v.isFileURL else{return nil}
        if !didPrune {prune();didPrune=true}
        let key=SHA256.hash(data:Data((u.absoluteString+"\n"+v.absoluteString).utf8)).map{String(format:"%02x",$0)}.joined()
        // Reading an existing pair does not consume a network/encoding slot.
        if flights[key]==nil,let file=cached(root.appendingPathComponent(key,isDirectory:true)){return file}
        let reader=UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else{reply.resume(returning:nil);return}
                if flights[key]==nil {
                    flights[key]=Job(resource:resource,site:site,urgent:full)
                    backlog.append(key)
                }
                flights[key]?.readers[reader]=reply
                if full {
                    flights[key]?.urgent=true
                    if flights[key]?.task==nil {
                        backlog.removeAll{$0==key}
                        backlog.insert(key,at:0)
                    }
                }
                schedule()
            }
        } onCancel: {
            Task {await self.leave(key,reader:reader)}
        }
    }
}

private struct NativeLiveView:UIViewRepresentable {
    let photo:PHLivePhoto
    let fill:Bool
    func makeUIView(context:Context)->PHLivePhotoView {
        let v=PHLivePhotoView()
        v.clipsToBounds=true
        v.backgroundColor = .clear
        v.isMuted=false
        return v
    }
    func updateUIView(_ view:PHLivePhotoView,context:Context) {
        if view.livePhoto !== photo {view.livePhoto=photo}
        view.contentMode=fill ? .scaleAspectFill:.scaleAspectFit
    }
    static func dismantleUIView(_ uiView:PHLivePhotoView,coordinator:()) {
        uiView.stopPlayback()
        uiView.livePhoto=nil
    }
}
extension PreviewSource {
    func livePhoto(full: Bool) async -> PHLivePhoto? {
        let pixels: CGFloat = full ? 2500 : 700
        let local = await match()
        guard !Task.isCancelled else { return nil }
        if let asset = local.asset, let live = await AlbumPreview.live(asset, pixels: pixels) {
            return live
        }
        if let file = await local.download(), let clip = file.paired,
           FileManager.default.isReadableFile(atPath: file.main.path),
           FileManager.default.isReadableFile(atPath: clip.path), !Task.isCancelled,
           let live = await PreviewPair(still: file.main, clip: clip).load(pixels: pixels) {
            return live
        }
        // Never re-download both tracks just to animate a scrolling saved cell.
        if let asset = local.asset {
            guard full else { return nil }
            if let live = await AlbumPreview.live(asset, pixels: pixels, cloud: true) { return live }
        }
        guard !Task.isCancelled, let pair = await PairCache.shared.pair(item, site: site, full: full),
              !Task.isCancelled else { return nil }
        return await pair.load(pixels: pixels)
    }
}

struct LiveLayer:View {
    let source:PreviewSource
    @State private var live:PHLivePhoto?
    var body:some View {
        ZStack {
            if let live {
                NativeLiveView(photo:live,fill:true).transition(.opacity)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .task(id:source){
            live=nil
            guard source.isLive else{return}
            do {try await Task.sleep(for:.milliseconds(120))}catch{return}
            let loaded=await source.livePhoto(full:false)
            guard !Task.isCancelled else{return}
            withAnimation(.easeInOut(duration:0.16)){live=loaded}
        }
        .onDisappear{live=nil}
    }
}

struct PhotoTile:View {
    let source:PreviewSource
    var postCover=false
    var body:some View {
        MediaThumbnail(source:source,postCover:postCover)
            .overlay{if source.isLive {LiveLayer(source:source)}}
            .clipped()
    }
}
