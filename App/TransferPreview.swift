import SwiftUI

/// Only 300 px local movie frames enter this encoder. Album and network
/// previews never become persistent copies in a transfer folder.
enum RecordThumbnail {
    typealias Encoded = (data: Data, type: StorageMaintenance.Thumbnail)

    static func encode(_ frame: UIImage) -> Encoded? {
        guard !Task.isCancelled, let bitmap = frame.cgImage,
              (1...300).contains(bitmap.width), (1...300).contains(bitmap.height) else { return nil }
        if bitmap.width * bitmap.height > 4096, opaque(bitmap),
           let data = frame.jpegData(compressionQuality: 0.82), !data.isEmpty,
           data.count <= StorageMaintenance.Thumbnail.limit { return (data, .jpeg) }
        guard let data = frame.pngData(), !data.isEmpty,
              data.count <= StorageMaintenance.Thumbnail.limit else { return nil }
        return (data, .png)
    }

    // AVAssetImageGenerator can return uniformly opaque BGRA. Alpha support
    // alone does not mean the frame contains transparent pixels.
    private static func opaque(_ bitmap: CGImage) -> Bool {
        switch bitmap.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        case .alphaOnly: return false
        default: break
        }
        let width = bitmap.width, height = bitmap.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return false }
        context.setBlendMode(.copy)
        context.draw(bitmap, in: CGRect(x: 0, y: 0, width: width, height: height))
        return withExtendedLifetime(context) {
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            for offset in stride(from: 3, to: width * height * 4, by: 4) where bytes[offset] != 255 { return false }
            return true
        }
    }
}

/// Thumbnails are separate from original assets. No image is ever written to an original URL.
actor RecordCoverStore {
    static let shared=RecordCoverStore()
    private struct Key:Hashable,Sendable {
        let id:UUID
        let generation:UUID
        let completed:Bool
        let album:Bool
        let version:String
    }
    private let work = PreviewWorkQueue<Key, UIImage>(limit: 4)
    private var epoch=UUID()
    private let memory=NSCache<NSString,UIImage>()
    private var addedBytes=0
    private var addedCount=0
    private var trimming=false
    private var lowSpace=false
    private var pressureTrim=false
    init(){memory.totalCostLimit=18*1024*1024;memory.countLimit=128}
    func purge() async {
        epoch=UUID()
        memory.removeAllObjects()
        await work.cancelAll()
    }
    private func remember(_ image:UIImage,key:NSString){
        let cost=image.cgImage.map{$0.bytesPerRow*$0.height} ?? Int(image.size.width*image.size.height*image.scale*image.scale*4)
        if cost<=memory.totalCostLimit {memory.setObject(image,forKey:key,cost:cost)}
    }
    // Commit on this actor so purge() fences off all previous writers. Check
    // the disk budget during long sessions as well as on the next launch.
    private func store(_ encoded:RecordThumbnail.Encoded, for item:Transfer, ticket:UUID,
                       movie:URL, stamp:StorageMaintenance.Stamp) async {
        guard ticket==epoch,!Task.isCancelled else{return}
        let id=item.id, generation=item.generation
        guard let promised=await MainActor.run(body:{ () -> Int64? in
            let center=Transfers.shared
            guard center.transfer(id,generation:generation) != nil else{return nil}
            return center.monitor.reserved
        }) else{return}
        guard ticket==epoch,!Task.isCancelled else{return}
        let budget=LocalStorage.thumbnailBudget(promised:promised)
        guard budget.writable else {
            // Sweep once on entering critical pressure. Repeated scrolls
            // should neither repopulate disk nor schedule a fresh walk.
            if budget.bytes==0,!lowSpace {lowSpace=true;pressureTrim=true;scheduleTrim()}
            return
        }
        lowSpace=false
        guard StorageMaintenance.writeThumbnail(encoded.data,as:encoded.type,for:movie,stamp:stamp) else{return}
        addedBytes+=encoded.data.count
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
        guard !Task.isCancelled else{return nil}
        // Album covers use AlbumPreview's versioned cache after a fresh
        // access check. A deleted or newly restricted asset must not survive
        // in the unversioned download thumbnail cache.
        let album=item.saved && item.phase == .finished
        let persistent = !album && item.phase == .finished
        let version = persistent ? Self.localVersion(item) : ""
        let cacheKey:NSString? = persistent
            ? (item.id.uuidString+item.generation.uuidString+version) as NSString : nil
        if let cacheKey,let image=memory.object(forKey:cacheKey){return image}
        let key=Key(id:item.id,generation:item.generation,completed:item.phase == .finished,album:album,version:version)
        let ticket=epoch
        let result=await work.value(for:key) { [self] in
            let fm=FileManager.default
            func still(_ url:URL)async->UIImage? {
                guard fm.fileExists(atPath:url.path) else{return nil}
                return await ImagePipeline.shared.load(url,site:item.site,pixels:280)
            }
            if item.phase == .finished, item.saved,
               let asset=await PreviewSource(item).match().asset,
               let image=await AlbumPreview.image(asset,pixels:320) {return image}
            guard !Task.isCancelled else{return nil}
            if item.asset.kind != .video {
                if let image=await still(item.primary){return image}
                if item.asset.kind == .live,let image=await still(item.resultURL){return image}
            }
            guard !Task.isCancelled else{return nil}
            let videos=item.asset.kind == .video ? [item.resultURL,item.primary] : item.asset.kind == .live ? [item.secondary]:[]
            let available=StorageMaintenance.thumbnailSource(videos)
            if let (movie, stamp)=available {
                for file in StorageMaintenance.thumbnailCandidates(for:movie,stamp:stamp) {
                    if let saved=await still(file), StorageMaintenance.Stamp(movie)==stamp {return saved}
                }
            }
            let poster=item.asset.preview
            if let poster,let cached=await ImagePipeline.shared.existingPreview([poster],site:item.site) {
                return cached
            }
            if let (url, stamp)=available {
                if let image=await PreviewPoster.frame(url,pixels:300), !Task.isCancelled,
                   StorageMaintenance.Stamp(url)==stamp {
                    // A clock correction can leave the movie dated in the
                    // future. Such a poster would be stale at the first read.
                    if stamp.permitsThumbnail(), let encoded=RecordThumbnail.encode(image) {
                        await self.store(encoded,for:item,ticket:ticket,movie:url,stamp:stamp)
                    }
                    return image
                }
            }
            guard !Task.isCancelled else{return nil}
            if let poster,!item.asset.urls.contains(poster),item.asset.photoSource != poster {
                return await ImagePipeline.shared.load(poster,site:item.site,pixels:280)
            }
            return nil
        }
        guard !Task.isCancelled,epoch==ticket else{return nil}
        if let cacheKey,let image=result {remember(image,key:cacheKey)}
        return result
    }

    private static func localVersion(_ item: Transfer) -> String {
        let first = item.asset.kind == .video ? item.resultURL : item.primary
        if let stamp = StorageMaintenance.Stamp(first) { return stamp.cacheKey(first) }
        if item.asset.kind == .live {
            for url in [item.resultURL, item.secondary] {
                if let stamp = StorageMaintenance.Stamp(url) { return stamp.cacheKey(url) }
            }
        } else if first != item.primary, let stamp = StorageMaintenance.Stamp(item.primary) {
            return stamp.cacheKey(item.primary)
        }
        return ""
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
