import SwiftUI

/// Thumbnails are separate from original assets. No image is ever written to an original URL.
actor RecordCoverStore {
    static let shared=RecordCoverStore()
    private struct Key:Hashable {
        let id:UUID
        let generation:UUID
        let completed:Bool
    }
    private var work=[Key:Task<UIImage?,Never>]()
    private var epoch=UUID()
    private let memory=NSCache<NSString,UIImage>()
    private var addedBytes=0
    private var addedCount=0
    private var trimming=false
    private var lowSpace=false
    private var pressureTrim=false
    init(){memory.totalCostLimit=18*1024*1024;memory.countLimit=128}
    func purge(){epoch=UUID();work.values.forEach{$0.cancel()};work.removeAll();memory.removeAllObjects()}
    private func remember(_ image:UIImage,key:NSString){
        let cost=image.cgImage.map{$0.bytesPerRow*$0.height} ?? Int(image.size.width*image.size.height*image.scale*image.scale*4)
        if cost<=memory.totalCostLimit {memory.setObject(image,forKey:key,cost:cost)}
    }
    // Commit on this actor so purge() fences off all previous writers. Check
    // the disk budget during long sessions as well as on the next launch.
    private func store(_ data:Data,for item:Transfer,ticket:UUID) async {
        guard ticket==epoch,!Task.isCancelled,!data.isEmpty,data.count<=1024*1024 else{return}
        let promised=await MainActor.run {Transfers.shared.monitor.reserved}
        guard ticket==epoch,!Task.isCancelled else{return}
        let budget=LocalStorage.thumbnailBudget(promised:promised)
        guard budget.writable else {
            // Sweep once on entering critical pressure. Repeated scrolls
            // should neither repopulate disk nor schedule a fresh walk.
            if budget.bytes==0,!lowSpace {lowSpace=true;pressureTrim=true;scheduleTrim()}
            return
        }
        lowSpace=false
        guard StorageMaintenance.directory(Space.root),StorageMaintenance.directory(item.folder) else{return}
        do {try data.write(to:item.file("thumbnail.png"),options:.atomic)} catch {return}
        addedBytes+=data.count
        addedCount+=1
        scheduleTrim()
    }
    private func scheduleTrim() {
        guard !trimming,pressureTrim || addedBytes>=1024*1024 || addedCount>=32 else{return}
        addedCount=0;addedBytes=0;pressureTrim=false;trimming=true
        Task {
            let context=await LocalStorage.thumbnailContext()
            await Task.detached(priority:.utility) {LocalStorage.trimThumbnails(all:false,context:context)}.value
            trimming=false
            scheduleTrim()
        }
    }
    func image(for item:Transfer) async ->UIImage? {
        // Album covers use AlbumPreview's versioned cache after a fresh
        // access check. A deleted or newly restricted asset must not survive
        // in the unversioned download thumbnail cache.
        let album=item.saved && item.phase == .finished
        let cacheKey:NSString? = !album && item.phase == .finished
            ? (item.id.uuidString+item.generation.uuidString) as NSString : nil
        if let cacheKey,let image=memory.object(forKey:cacheKey){return image}
        let key=Key(id:item.id,generation:item.generation,completed:item.phase == .finished)
        if let current=work[key] {return await current.value}
        let ticket=epoch
        let task=Task.detached(priority:.userInitiated){ () -> UIImage? in
            let disk=item.file("thumbnail.png")
            let fm=FileManager.default
            func still(_ url:URL)async->UIImage? {
                guard fm.fileExists(atPath:url.path) else{return nil}
                return await ImagePipeline.shared.load(url,site:item.site,pixels:280)
            }
            if item.phase == .finished, item.saved,
               let asset=await PreviewSource(item).match().asset,
               let image=await AlbumPreview.image(asset,pixels:320) {return image}
            if item.asset.kind != .video {
                if let image=await still(item.primary){return image}
                if item.asset.kind == .live,let image=await still(item.resultURL){return image}
            }
            if let stamp=StorageMaintenance.Stamp(disk),stamp.bytes<=1024*1024,let saved=await still(disk){return saved}
            let videos=item.asset.kind == .video ? [item.resultURL,item.primary] : item.asset.kind == .live ? [item.secondary]:[]
            let available=videos.first{fm.fileExists(atPath:$0.path)}
            let poster=item.asset.preview
            if let poster,let cached=await ImagePipeline.shared.existingPreview([poster],site:item.site) {
                return cached
            }
            if let url=available {
                if let image=await PreviewPoster.frame(url,pixels:300), !Task.isCancelled {
                    if let data=image.pngData() {await self.store(data,for:item,ticket:ticket)}
                    return image
                }
            }
            if let poster,!item.asset.urls.contains(poster),item.asset.photoSource != poster {
                return await ImagePipeline.shared.load(poster,site:item.site,pixels:280)
            }
            return nil
        }
        work[key]=task
        let result=await task.value
        guard epoch==ticket else{return nil}
        work[key]=nil
        if let cacheKey,let image=result {remember(image,key:cacheKey)}
        return result
    }
}
struct TransferPreview:View {
    let item:Transfer
    @State private var image:UIImage?
    @State private var displayed:UUID?
    @State private var finished=false
    private var symbol:String {
        switch item.asset.kind {
        case .image:return "photo"
        case .live:return "livephoto"
        case .video:return "play.fill"
        }
    }
    var body:some View {
        Color.well.overlay {
            if displayed==item.id,let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else if !finished {PreviewWait()}
            else {Image(systemName:symbol).font(.title2).foregroundStyle(Color.tide)}
        }.clipped().overlay(alignment:.bottomLeading){
            if displayed==item.id && image != nil && item.asset.kind != .image {
                Image(systemName:symbol).font(.system(size:11,weight:.semibold))
                    .foregroundStyle(.white).frame(width:21,height:21)
                    .background(.black.opacity(0.55),in:.circle).padding(5)
            }
        }
        .task(id:item.id.uuidString+item.phase.rawValue+item.generation.uuidString) {
            finished=false
            let result=await RecordCoverStore.shared.image(for:item)
            guard !Task.isCancelled else{return}
            displayed=item.id;image=result;finished=true
        }.accessibilityHidden(true)
    }
}
