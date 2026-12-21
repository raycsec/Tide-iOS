import SwiftUI
import Photos
import PhotosUI
import CryptoKit

struct PreviewPair:Sendable {
    let still:URL
    let clip:URL
    func load(pixels:CGFloat)async->PHLivePhoto? {
        await withCheckedContinuation{continuation in
            PHLivePhoto.request(withResourceFileURLs:[still,clip],placeholderImage:nil,
                                targetSize:CGSize(width:pixels,height:pixels),contentMode:.aspectFit){photo,info in
                if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true {return}
                continuation.resume(returning:photo)
            }
        }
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
    private var flights=[String:Task<PreviewPair?,Never>]()
    private var inUse=0
    private var backlog=[CheckedContinuation<Void,Never>]()
    private var didPrune=false
    private func acquire()async {
        #if MAIN_APP
        let limit=2
        #else
        let limit=1
        #endif
        if inUse<limit {inUse+=1;return}
        await withCheckedContinuation{backlog.append($0)}
    }
    private func release(){
        if !backlog.isEmpty {backlog.removeFirst().resume()}
        else {inUse-=1}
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
        await acquire()
        defer {release()}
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
            try await Library.pair(source,motion:video,output:pair.still,video:pair.clip)
            return pair
        }catch{
            try? fm.removeItem(at:directory)
            return nil
        }
    }
    func pair(_ resource:Resource,site:Site) async -> PreviewPair? {
        guard let u=resource.urls.first,let v=resource.motion.first else{return nil}
        if u.isFileURL && v.isFileURL {return PreviewPair(still:u,clip:v)}
        guard !u.isFileURL && !v.isFileURL else{return nil}
        if !didPrune {prune();didPrune=true}
        let key=SHA256.hash(data:Data((u.absoluteString+"\n"+v.absoluteString).utf8)).map{String(format:"%02x",$0)}.joined()
        if let job=flights[key]{return await job.value}
        let directory=root.appendingPathComponent(key,isDirectory:true)
        let job=Task{await self.build(resource,site:site,directory:directory)}
        flights[key]=job
        let pair=await job.value
        flights[key]=nil
        if flights.isEmpty {prune()}
        return pair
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
        if let file = local.file, let clip = file.paired,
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
        guard !Task.isCancelled, let pair = await PairCache.shared.pair(item, site: site),
              !Task.isCancelled else { return nil }
        return await pair.load(pixels: pixels)
    }
}

struct LiveLayer:View {
    let source:PreviewSource
    var fill=true
    var full=false
    @State private var live:PHLivePhoto?
    @State private var ready=false
    @State private var attempt=0
    @State private var failed=false
    private struct Key:Equatable {
        let source:PreviewSource
        let attempt:Int
    }
    var body:some View {
        ZStack {
            if let live=live {
                NativeLiveView(photo:live,fill:fill).opacity(ready ? 1:0)
                    .onAppear{withAnimation(.easeInOut(duration:0.16)){ready=true}}
            } else if full && failed {
                Button("重新加载",systemImage:"arrow.clockwise"){attempt+=1}.buttonStyle(.glass)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .task(id:Key(source:source,attempt:attempt)){
            ready=false;live=nil;failed=false
            guard source.isLive else{return}
            if !full {try? await Task.sleep(for:.milliseconds(120))}
            guard !Task.isCancelled else{return}
            let loaded=await source.livePhoto(full:full)
            guard !Task.isCancelled else{return}
            live=loaded;failed=loaded==nil
        }
        .onDisappear{ready=false;live=nil}
    }
}

struct PhotoTile:View {
    let source:PreviewSource
    var body:some View {
        MediaThumbnail(source:source)
            .overlay{if source.isLive {LiveLayer(source:source)}}
            .clipped()
    }
}
