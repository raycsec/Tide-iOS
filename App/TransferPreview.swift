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
    private let memory=NSCache<NSUUID,UIImage>()
    init(){memory.totalCostLimit=18*1024*1024}
    func purge(){epoch=UUID();work.values.forEach{$0.cancel()};work.removeAll();memory.removeAllObjects()}
    private func remember(_ image:UIImage,id:UUID){
        memory.setObject(image,forKey:id as NSUUID,cost:Int(image.size.width*image.size.height*4))
    }
    func image(for item:Transfer) async ->UIImage? {
        // Album covers use AlbumPreview's versioned cache after a fresh
        // access check. A deleted or newly restricted asset must not survive
        // in the unversioned download thumbnail cache.
        let album=item.saved && item.phase == .finished
        if !album,let image=memory.object(forKey:item.id as NSUUID){return image}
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
            if let saved=await still(disk){return saved}
            let videos=item.asset.kind == .video ? [item.resultURL,item.primary] : item.asset.kind == .live ? [item.secondary]:[]
            let available=videos.first{fm.fileExists(atPath:$0.path)}
            if let poster=item.asset.preview {
                if let cached=await ImagePipeline.shared.cached(poster,pixels:640) {return cached}
                if available==nil,let img=await ImagePipeline.shared.load(poster,site:item.site,pixels:280) {return img}
            }
            if let url=available {
                if let image=await PreviewPoster.frame(url,pixels:300), !Task.isCancelled {
                    if fm.fileExists(atPath:item.folder.path) {try? image.pngData()?.write(to:disk,options:.atomic)}
                    return image
                }
                if let remote=item.asset.preview {return await ImagePipeline.shared.load(remote,site:item.site,pixels:280)}
            }
            return nil
        }
        work[key]=task
        let result=await task.value
        guard epoch==ticket else{return nil}
        work[key]=nil
        if !album,let image=result,item.phase == .finished {remember(image,id:item.id)}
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
