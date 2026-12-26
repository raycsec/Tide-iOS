import AVKit
import SwiftUI
import UniformTypeIdentifiers
import Combine

// AVFoundation asks for the byte ranges it needs. Preserve the site's request headers
// for both tracks and never forward a session cookie as a manually constructed header.
private final class PreviewLoader:NSObject,AVAssetResourceLoaderDelegate,@unchecked Sendable {
    private let queue=DispatchQueue(label:"app.raysec.tide.preview")
    private let urls:[URL]
    private let site:Site
    private let sound:Bool
    private var reads=[ObjectIdentifier:Task<Void,Never>]()
    private let connection:URLSession
    init(_ urls:[URL],site:Site,sound:Bool,connection:URLSession){
        self.urls=urls;self.site=site;self.sound=sound;self.connection=connection
    }
    func asset()->AVURLAsset {
        let proxy=URL(string:"tide-range://"+UUID().uuidString+(sound ? "/track.m4a":"/track.mp4"))!
        let asset=AVURLAsset(url:proxy)
        asset.resourceLoader.setDelegate(self,queue:queue)
        return asset
    }
    func resourceLoader(_ resourceLoader:AVAssetResourceLoader,shouldWaitForLoadingOfRequestedResource r:AVAssetResourceLoadingRequest)->Bool {
        let id=ObjectIdentifier(r)
        reads[id]=Task{[weak self] in
            guard let self=self else{return}
            defer {self.queue.async{self.reads[id]=nil}}
            do {
                try await self.provide(r)
                if !Task.isCancelled && !r.isCancelled {r.finishLoading()}
            } catch {
                if !Task.isCancelled && !r.isCancelled {r.finishLoading(with:error)}
            }
        }
        return true
    }
    func resourceLoader(_ resourceLoader:AVAssetResourceLoader,didCancel r:AVAssetResourceLoadingRequest){
        reads.removeValue(forKey:ObjectIdentifier(r))?.cancel()
    }
    func cancel(){queue.async{self.reads.values.forEach{$0.cancel()};self.reads.removeAll()}}
    private func part(start:Int64,end:Int64)async throws->(Data,Int64) {
        for url in urls.prefix(3){
            try Task.checkCancellation()
            var r=Resolver.request(url,site:site)
            r.timeoutInterval=10
            r.setValue("bytes=\(start)-\(end)",forHTTPHeaderField:"Range")
            r.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            let began=RequestTrace.now
            let stage=sound ? "preview.audio.range":"preview.video.range"
            do {
                let (stream,response)=try await connection.bytes(for:r)
                defer{stream.task.cancel()}
                guard let http=response as? HTTPURLResponse,
                      let range=SizeHeader.partial(http), range.start == start,
                      range.end == min(range.total - 1, end) else{
                    RequestTrace.readFailure(r,response,stage:stage,reason:"range.invalid",start:began)
                    continue
                }
                let count=Int(range.end-start+1)
                var chunk=Data();chunk.reserveCapacity(count)
                for try await byte in stream {
                    chunk.append(byte)
                    if chunk.count>=count {break}
                }
                if chunk.count==count {return (chunk,range.total)}
                RequestTrace.readFailure(r,response,stage:stage,reason:"range.incomplete",start:began)
            }catch {
                RequestTrace.readFailure(r,stage:stage,reason:"range.transport",start:began,error:error)
                continue
            }
        }
        throw Problem("视频无法读取。")
    }
    private func provide(_ r:AVAssetResourceLoadingRequest)async throws {
        let data=r.dataRequest
        let start=max(0,data?.requestedOffset ?? 0)
        var offset=max(start,data?.currentOffset ?? 0)
        let requestCount=max(0,Int64(data?.requestedLength ?? 2))
        let throughEnd=data?.requestsAllDataToEndOfResource==true
        var stop=throughEnd ? Int64.max:min(Int64.max-start,requestCount)+start
        if r.contentInformationRequest != nil && data==nil {stop=2}
        var length:Int64?
        while offset<stop {
            try Task.checkCancellation()
            let (part,total)=try await self.part(start:offset,end:offset+min(512*1024,stop-offset)-1)
            guard !part.isEmpty, length == nil || length == total else {throw Problem("视频无法读取。")}
            length=total
            if let info=r.contentInformationRequest {
                info.contentLength=total
                info.contentType=sound ? UTType.mpeg4Audio.identifier:UTType.mpeg4Movie.identifier
                info.isByteRangeAccessSupported=true
            }
            if r.isCancelled || Task.isCancelled {return}
            data?.respond(with:part)
            if data==nil {break}
            offset+=Int64(part.count)
            stop=min(stop,total)
        }
    }
}

@MainActor final class PreviewPlayer:ObservableObject {
    let player=AVPlayer()
    private let connection:URLSession
    init(connection:URLSession = PreviewLimits.rangeSession) {self.connection=connection}
    var bufferingLocally:Bool {scratch != nil}
    @Published var loading=true
    @Published var message=""
    @Published var issue=""
    private var loaders=[PreviewLoader]()
    private var observation:NSKeyValueObservation?
    private var worker:Task<Void,Never>?
    private var timeout:Task<Void,Never>?
    private var identity=UUID()
    private var scratch:PreviewScratch?
    func stop(){
        identity=UUID()
        worker?.cancel();worker=nil
        timeout?.cancel();timeout=nil
        observation=nil
        player.pause();player.replaceCurrentItem(with:nil)
        loaders.forEach{$0.cancel()};loaders=[]
        scratch=nil
    }
    func play(_ source:PreviewSource) {
        stop()
        let ticket=identity
        loading=true;issue="";message=tr("正在载入视频…")
        worker=Task { [weak self] in
            let match=await source.match()
            guard !Task.isCancelled,self?.identity==ticket else{return}
            // Do not build a potentially large queue index while a playable
            // item is available from Photos on the device.
            if let asset=match.asset,let movie=await AlbumPreview.video(asset) {
                guard !Task.isCancelled,self?.identity==ticket else{return}
                self?.install(movie,ticket:ticket,deadline:.seconds(12)){[weak self] in
                    self?.resolveBackup(source,match:match,allowCloud:false)
                }
            }else if !Task.isCancelled,self?.identity==ticket {
                self?.resolveBackup(source,match:match,allowCloud:true)
            }
        }
    }
    private func resolveBackup(_ source:PreviewSource,match:PreviewSource.Match,allowCloud:Bool) {
        stop()
        let ticket=identity
        loading=true
        worker=Task { [weak self] in
            let url=await match.download()?.main
            guard !Task.isCancelled,self?.identity==ticket else{return}
            let local=url.flatMap{FileManager.default.isReadableFile(atPath:$0.path) ? $0:nil}
            if allowCloud,local==nil,let asset=match.asset,let movie=await AlbumPreview.video(asset,cloud:true) {
                guard !Task.isCancelled,self?.identity==ticket else{return}
                self?.install(movie,ticket:ticket,deadline:.seconds(25)){[weak self] in
                    self?.playBackup(source,local:nil)
                }
            }else if !Task.isCancelled,self?.identity==ticket {
                self?.playBackup(source,local:local)
            }
        }
    }
    private func playBackup(_ source:PreviewSource,local:URL?) {
        guard let local else{play(source.item,site:source.site);return}
        stop()
        loading=true;issue=""
        install(AVPlayerItem(url:local),ticket:identity,deadline:.seconds(12)){[weak self] in
            self?.play(source.item,site:source.site)
        }
    }
    private func install(_ item:AVPlayerItem,ticket:UUID,deadline:Duration?=nil,failed:@escaping ()->Void) {
        if let deadline {
            timeout?.cancel()
            timeout=Task { [weak self] in
                do {try await Task.sleep(for:deadline)}catch{return}
                guard !Task.isCancelled,self?.loading==true,self?.identity==ticket else{return}
                failed()
            }
        }
        observation=item.observe(\.status,options:[.initial,.new]){[weak self] item,_ in
            let status=item.status
            Task { @MainActor in
                guard let self,self.identity==ticket else{return}
                if status == .readyToPlay {
                    self.loading=false;self.timeout?.cancel();self.player.play()
                } else if status == .failed {
                    let err=item.error as NSError?
                    DiagnosticLog.record(.decodingError,code:err?.code,fields:["stage":"preview.avplayer"].merging(
                        err.map{RequestTrace.error($0)} ?? [:]){$1})
                    failed()
                }
            }
        }
        player.replaceCurrentItem(with:item)
    }
    func play(_ resource:Resource,site:Site,buffer:Bool=false) {
        stop()
        let ticket=identity
        loading=true;issue=""
        message=tr(buffer ? "正在缓存预览…":"正在载入视频…")
        let local=resource.urls.first?.isFileURL==true
        let canBuffer = !buffer && !local && resource.stream==nil &&
            !(site == .web && ["webm","mkv","ts","avi","mpeg","m2ts","ogv"].contains(resource.urls.first?.pathExtension.lowercased() ?? ""))
        func failed() {
            guard self.identity==ticket else{return}
            if canBuffer {self.play(resource,site:site,buffer:true)}
            else {
                self.stop();self.loading=false
                self.issue=site == .web ? tr("当前格式无法预览，可下载后用其他播放器打开。"):tr("预览失败，请切换清晰度或重新解析。")
            }
        }
        timeout=Task{
            do {try await Task.sleep(for:.seconds(buffer || resource.stream != nil ? 75 : 18))}
            catch {return}
            if !Task.isCancelled && self.loading {failed()}
        }
        worker=Task {
            do {
                guard !Task.isCancelled,self.identity==ticket else{return}
                let source:AVAsset
                guard let u=resource.urls.first else{throw Problem("视频无法读取。")}
                if local {source=AVURLAsset(url:u)}
                else if let stream=resource.stream {
                    if stream.kind == .hls {
                        source=AVURLAsset(url:stream.audio==nil ? u:stream.master ?? u)
                    }else{
                        let area=try PreviewScratch()
                        scratch=area
                        defer {withExtendedLifetime(area) {}}
                        source=try await StreamPreview.dash(resource,area:area,session:bufferSession)
                    }
                }else if buffer {
                    let area=try PreviewScratch()
                    scratch=area
                    defer {withExtendedLifetime(area) {}}
                    let dir=area.folder
                    let movie=dir.appendingPathComponent("preview.mp4")
                    let audio=dir.appendingPathComponent("sound.m4a")
                    let client=bufferSession
                    async let picture=Self.download(resource.urls,site:site,file:movie,session:client,
                                                    limit:PreviewLimits.movie,quota:area.quota)
                    async let sound=Self.download(resource.audio,site:site,file:audio,session:client,
                                                  limit:PreviewLimits.audio,quota:area.quota)
                    let sizes=try await (picture,sound)
                    try Task.checkCancellation()
                    if resource.audio.isEmpty {source=AVURLAsset(url:movie)}
                    else {
                        let out=dir.appendingPathComponent("preview.mov")
                        try area.quota.charge(sizes.0 + sizes.1 + 2 * PreviewLimits.mib, at:out, forceCheck:true)
                        try await Library.merge(movie,audio:audio,out:out)
                        try? FileManager.default.removeItem(at:movie)
                        try? FileManager.default.removeItem(at:audio)
                        source=AVURLAsset(url:out)
                    }
                } else if site == .web && resource.audio.isEmpty {source=AVURLAsset(url:u)}
                else {
                    let v=PreviewLoader(resource.urls,site:site,sound:false,connection:connection)
                    self.loaders=[v]
                    let movie=v.asset()
                    if resource.audio.isEmpty {source=movie}
                    else {
                        let audio=PreviewLoader(resource.audio,site:site,sound:true,connection:connection)
                        self.loaders.append(audio)
                        let mix=AVMutableComposition()
                        let tracks:[(AVURLAsset,AVMediaType)]=[(movie,.video),(audio.asset(),.audio)]
                        for (asset,kind) in tracks {
                            guard let from=try await asset.loadTracks(withMediaType:kind).first,
                                  let dest=mix.addMutableTrack(withMediaType:kind,preferredTrackID:kCMPersistentTrackID_Invalid)
                            else{throw Problem("视频无法读取。")}
                            let range=try await from.load(.timeRange)
                            try dest.insertTimeRange(range,of:from,at:.zero)
                            if kind == .video {dest.preferredTransform=try await from.load(.preferredTransform)}
                        }
                        source=mix
                    }
                }
                guard !Task.isCancelled,self.identity==ticket else{return}
                let item=AVPlayerItem(asset:source)
                if resource.stream?.kind == .hls {
                    item.preferredPeakBitRate=Double(max(0,resource.rate))
                    if resource.w>0,resource.h>0 {item.preferredMaximumResolution=CGSize(width:resource.w,height:resource.h)}
                }
                self.install(item,ticket:ticket,failed:failed)
            }catch{if !Task.isCancelled {
                DiagnosticLog.record(.decodingError,code:(error as NSError).code,
                    fields:RequestTrace.error(error).merging(["stage":"preview.video","buffer":String(buffer),"platform":site.rawValue]){$1})
                failed()
            }}
        }
    }
    private var bufferSession:URLSession {
        connection === PreviewLimits.rangeSession ? PreviewLimits.mediaSession : connection
    }
    private nonisolated static func download(_ urls:[URL],site:Site,file:URL,session:URLSession,
                                             limit:Int,quota:PreviewQuota) async throws -> Int {
        guard !urls.isEmpty else{return 0}
        for url in urls.prefix(3){
            try Task.checkCancellation()
            let request=Resolver.request(url,site:site)
            let began=RequestTrace.now
            do {
                return try await PreviewLimits.fetch(request,session:session,to:file,limit:limit,quota:quota)
            } catch let issue as PreviewLimits.Issue where issue == .noSpace || issue == .oversized {
                throw issue
            } catch {
                try Task.checkCancellation()
                RequestTrace.readFailure(request,stage:"preview.buffer",reason:"read",start:began,error:error)
                continue
            }
        }
        throw Problem("视频无法读取。")
    }
}
struct MoviePreview:View {
    let source:PreviewSource
    @StateObject private var model=PreviewPlayer()
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if model.issue.isEmpty {
                    VideoPlayer(player:model.player)
                        .opacity(model.loading ? 0:1)
                    if model.loading {
                        MediaThumbnail(source:source,showsProgress:false).opacity(0.50).accessibilityHidden(true)
                        PreviewWait().tint(.white).accessibilityLabel(model.message)
                    }
                }else{
                    ContentUnavailableView {
                        Label("视频无法读取。",systemImage:"exclamationmark.triangle")
                    }description:{Text(model.issue)}actions:{
                        Button("重试",systemImage:"arrow.clockwise"){model.play(source)}.buttonStyle(PhotoControlStyle(inset:18))
                    }
                }
            }.navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.cancellationAction){Button("关闭",systemImage:"xmark"){dismiss()}}}
        }.preferredColorScheme(.dark)
        .onAppear{model.play(source)}
        .onDisappear{model.stop()}
    }
}
