import SwiftUI
import Photos
import PhotosUI
import ObjectiveC

/// A PHLivePhoto can read its movie lazily after the request completes.
/// Keep the disk lease for as long as the actual photo is being displayed.
private final class PairLease: Sendable {
    private nonisolated(unsafe) static var association: UInt8 = 0
    let owner: PairCache
    let key: String
    init(owner: PairCache, key: String) { self.owner = owner; self.key = key }
    func attach(to photo: PHLivePhoto) {
        objc_setAssociatedObject(photo, &Self.association, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    deinit {
        let owner = owner, key = key
        Task { await owner.release(key) }
    }
}

struct PreviewPair:Sendable {
    let still:URL
    let clip:URL
    fileprivate var lease: PairLease?
    init(still:URL, clip:URL) { self.still=still; self.clip=clip }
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
        for await photo in results {
            guard !Task.isCancelled else {return nil}
            lease?.attach(to:photo)
            return photo
        }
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
    #if MAIN_APP
    private let root = LocalFiles.pairs
    #else
    // Settings in the main app cannot purge a share extension's private
    // Caches container. Keep these files only while a viewer owns a pair.
    private var workspace: PreviewScratch?
    private var root: URL {
        workspace?.folder ?? URL.cachesDirectory.appendingPathComponent("TidePaired",isDirectory:true)
    }
    private func releaseWorkspaceIfIdle() {
        if leases.isEmpty && flights.isEmpty { workspace = nil }
    }
    #endif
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
    private var leases=[String:(readers:Int, bytes:Int64)]()
    private var removeWhenIdle=Set<String>()
    private static let budget:Int64=256*1024*1024
    private static let countLimit=128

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
            removeIfIdle(key)
        }
    }
    private func complete(_ key:String,_ value:PreviewPair?) {
        guard var job=flights.removeValue(forKey:key) else{return}
        #if !MAIN_APP
        defer {releaseWorkspaceIfIdle()}
        #endif
        inUse-=1
        let cancelled = job.task?.isCancelled == true
        if cancelled, value != nil { removeWhenIdle.insert(key) }
        if cancelled,!job.readers.isEmpty {
            job.task=nil
            flights[key]=job
            if job.urgent {backlog.insert(key,at:0)}else{backlog.append(key)}
        }else{
            for reader in job.readers.values {reader.resume(returning:cancelled ? nil : value)}
        }
        removeIfIdle(key)
        schedule()
        if value != nil || flights.isEmpty {prune()}
    }
    private func cached(_ directory:URL)->PreviewPair? {
        guard canReadRoot(), let bytes = Self.size(directory) else {return nil}
        let key=directory.lastPathComponent
        leases[key]=((leases[key]?.readers ?? 0)+1,bytes)
        var pair=PreviewPair(still:directory.appendingPathComponent("still.jpg"),clip:directory.appendingPathComponent("paired.mov"))
        pair.lease=PairLease(owner:self,key:key)
        return pair
    }
    private static func size(_ directory:URL)->Int64? {
        guard StorageMaintenance.directory(directory),
              let image=StorageMaintenance.Stamp(directory.appendingPathComponent("still.jpg"))?.bytes,
              let video=StorageMaintenance.Stamp(directory.appendingPathComponent("paired.mov"))?.bytes,
              image>0,video>0,image<=Int64(PreviewLimits.still+PreviewLimits.mib),
              video<=Int64(PreviewLimits.motion+2*PreviewLimits.mib) else{return nil}
        return image+video
    }
    fileprivate func release(_ key:String) {
        guard let entry=leases[key] else{return}
        if entry.readers>1 {leases[key]=(entry.readers-1,entry.bytes);return}
        leases[key]=nil
        removeIfIdle(key)
        #if !MAIN_APP
        releaseWorkspaceIfIdle()
        #endif
    }
    private static func key(_ still:URL, _ movie:URL) -> String {
        HistoryItem.hexDigest(still.absoluteString + "\n" + movie.absoluteString)
    }

    // The download has its own completed pair. Retire only the temporary
    // preview for these exact two source URLs, never another work's files.
    func finishedDownload(_ asset: Resource) {
        guard let still = asset.urls.first, let movie = asset.motion.first,
              !still.isFileURL, !movie.isFileURL else { return }
        let key = Self.key(still,movie)
        removeWhenIdle.insert(key)
        removeIfIdle(key)
    }

    private func canReadRoot() -> Bool {
        #if MAIN_APP
        return LocalFiles.accessible(root)
        #else
        return StorageMaintenance.directory(root)
        #endif
    }
    private func removeCache(_ directory: URL) {
        #if MAIN_APP
        guard LocalFiles.ownedPreview(directory, paired: true) else { return }
        #endif
        try? FileManager.default.removeItem(at: directory)
    }
    private func removeIfIdle(_ key: String) {
        guard flights[key] == nil, leases[key] == nil, removeWhenIdle.remove(key) != nil,
              StorageMaintenance.digest(key), StorageMaintenance.directory(root) else { return }
        let directory = root.appendingPathComponent(key,isDirectory:true)
        guard StorageMaintenance.directory(directory) else { return }
        removeCache(directory)
    }

    // Purge defers deleting these folders until the last reader or writer exits.
    func occupiedKeys()->Set<String> {Set(leases.keys).union(flights.keys)}
    func purge(){
        backlog.removeAll()
        for key in Array(flights.keys) {
            guard var job=flights.removeValue(forKey:key) else{continue}
            for reader in job.readers.values {reader.resume(returning:nil)}
            job.readers.removeAll()
            // The writer still owns this key until its temporary files close.
            if let task=job.task {task.cancel();flights[key]=job}
        }
        removeWhenIdle.formUnion(leases.keys)
        prune(all:true)
    }
    // A storage cleanup may run while another scene is playing a Live Photo.
    // Keep builders running and release occupied pairs when readers leave.
    func purgeUnused() {
        removeWhenIdle.formUnion(leases.keys)
        removeWhenIdle.formUnion(flights.keys)
        prune(all:true)
    }
    func trim(){prune()}
    private func prune(all:Bool=false) {
        guard canReadRoot() else{return}
        let fm=FileManager.default
        let urls=(try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
        let now=Date()
        let dirs=urls.map{($0,(try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast)}
        let available = DownloadBudget.freeBytes(at: root)
        let limit = available == nil ? Self.budget :
            StorageMaintenance.cacheAllowance(free: available, reserve: DownloadBudget.reserve, divisor: 12)
        var budget=limit-leases.values.reduce(0){$0+$1.bytes}
        var remaining=Self.countLimit-leases.count
        if budget<0 || remaining<0 {removeWhenIdle.formUnion(leases.keys)}
        for (u,date) in dirs.sorted(by:{$0.1>$1.1}) {
            let key=u.lastPathComponent
            guard flights[key]==nil,leases[key]==nil,StorageMaintenance.digest(key),
                  StorageMaintenance.directory(u) else{continue}
            let age=now.timeIntervalSince(date)
            guard !all,remaining>0,age<=24*3600,age >= -86400,
                  let size=Self.size(u),size<=budget,
                  (try? fm.contentsOfDirectory(atPath:u.path).count)==2 else{
                removeCache(u)
                continue
            }
            budget-=size
            remaining-=1
        }
    }
    private static func get(_ urls:[URL],site:Site,to file:URL,limit:Int,quota:PreviewQuota) async throws->Int {
        for url in urls.prefix(3) {
            try Task.checkCancellation()
            do {
                return try await PreviewLimits.fetch(Resolver.request(url,site:site),session:PreviewLimits.mediaSession,
                                                     to:file,limit:limit,quota:quota)
            }catch let issue as PreviewLimits.Issue where issue == .oversized || issue == .noSpace {
                throw issue
            }catch {try Task.checkCancellation()}
        }
        throw Problem("实况视频轨缺失，请重新解析。")
    }
    private func build(_ resource:Resource,site:Site,directory:URL) async ->PreviewPair? {
        guard !Task.isCancelled else{return nil}
        let fm=FileManager.default
        let source=directory.appendingPathComponent("image")
        let video=directory.appendingPathComponent("video")
        let pair=PreviewPair(still:directory.appendingPathComponent("still.jpg"),clip:directory.appendingPathComponent("paired.mov"))
        if let hit=cached(directory) {return hit}
        guard leases[directory.lastPathComponent]==nil,leases.count<Self.countLimit,
              leases.values.reduce(Int64(0),{$0+$1.bytes})<Self.budget else{return nil}
        #if MAIN_APP
        do { try LocalFiles.prepare(root) } catch { return nil }
        #else
        do { try StorageMaintenance.ensureDirectory(root) } catch { return nil }
        #endif
        do {
            removeCache(directory)
            guard !fm.fileExists(atPath: directory.path) else { return nil }
            try fm.createDirectory(at:directory,withIntermediateDirectories:false)
            defer {try? fm.removeItem(at:source);try? fm.removeItem(at:video)}
            let quota=PreviewQuota()
            defer {withExtendedLifetime(quota) {}}
            async let image=Self.get(resource.urls,site:site,to:source,limit:PreviewLimits.still,quota:quota)
            async let clip=Self.get(resource.motion,site:site,to:video,limit:PreviewLimits.motion,quota:quota)
            let sizes=try await (image,clip)
            try Task.checkCancellation()
            try quota.charge(sizes.0+sizes.1+2*PreviewLimits.mib,at:pair.clip,forceCheck:true)
            try await Library.pair(source,motion:video,output:pair.still,video:pair.clip)
            try Task.checkCancellation()
            guard let result=cached(directory) else{throw PreviewLimits.Issue.invalid}
            return result
        }catch{
            removeCache(directory)
            return nil
        }
    }
    func pair(_ resource:Resource,site:Site,full:Bool=false,cachedOnly:Bool=false) async -> PreviewPair? {
        guard !Task.isCancelled,let u=resource.urls.first,let v=resource.motion.first else{return nil}
        if u.isFileURL && v.isFileURL {return PreviewPair(still:u,clip:v)}
        guard !u.isFileURL && !v.isFileURL else{return nil}
        #if MAIN_APP
        if !didPrune {prune();didPrune=true}
        #else
        // Remove only digest-named pairs left by previous versions. Cold
        // grid cells never allocate a workspace or start a movie download.
        if !didPrune {prune(all:true);didPrune=true}
        if workspace == nil {
            guard !cachedOnly, let area = try? PreviewScratch() else {return nil}
            workspace = area
        }
        defer {releaseWorkspaceIfIdle()}
        #endif
        let key=Self.key(u,v)
        // Reading an existing pair does not consume a network/encoding slot.
        if flights[key]==nil,let file=cached(root.appendingPathComponent(key,isDirectory:true)){return file}
        // Grid cells can reuse a full-screen request but must not create a
        // second full-resolution image and movie download while scrolling.
        if cachedOnly, flights[key]?.readers.isEmpty != false {return nil}
        guard flights[key] != nil || flights.count<32 else{return nil}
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
        guard !Task.isCancelled, let pair = await PairCache.shared.pair(item, site: site, full: full, cachedOnly: !full),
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
    var thumbnailPixels=640
    var body:some View {
        MediaThumbnail(source:source,postCover:postCover,thumbnailPixels:thumbnailPixels)
            .overlay{if source.isLive {LiveLayer(source:source)}}
            .clipped()
    }
}
