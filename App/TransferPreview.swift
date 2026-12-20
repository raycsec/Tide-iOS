import SwiftUI
import AVFoundation

/// Thumbnails are separate from original assets. No image is ever written to an original URL.
actor RecordCoverStore {
    static let shared=RecordCoverStore()
    private var work=[UUID:Task<UIImage?,Never>]()
    private let memory=NSCache<NSUUID,UIImage>()
    init(){memory.totalCostLimit=18*1024*1024}
    func purge(){memory.removeAllObjects()}
    private func remember(_ image:UIImage,id:UUID){
        memory.setObject(image,forKey:id as NSUUID,cost:Int(image.size.width*image.size.height*4))
    }
    func image(for item:Transfer) async ->UIImage? {
        if let image=memory.object(forKey:item.id as NSUUID){return image}
        if let current=work[item.id] {return await current.value}
        let task=Task.detached(priority:.utility){ () -> UIImage? in
            let disk=item.file("thumbnail.png")
            let fm=FileManager.default
            func still(_ url:URL)async->UIImage? {
                guard fm.fileExists(atPath:url.path) else{return nil}
                return await ImagePipeline.shared.load(url,site:item.site,pixels:280)
            }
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
                let movie=AVURLAsset(url:url)
                let generator=AVAssetImageGenerator(asset:movie)
                generator.appliesPreferredTrackTransform=true
                generator.maximumSize=CGSize(width:300,height:300)
                for seconds in [1.0,0.0] {
                    if Task.isCancelled {return nil}
                    if let frame=try? await generator.image(at:CMTime(seconds:seconds,preferredTimescale:600)) {
                        let image=UIImage(cgImage:frame.image)
                        if fm.fileExists(atPath:item.folder.path) {try? image.pngData()?.write(to:disk,options:.atomic)}
                        return image
                    }
                }
                if let remote=item.asset.preview {return await ImagePipeline.shared.load(remote,site:item.site,pixels:280)}
            }
            return nil
        }
        work[item.id]=task
        let result=await task.value
        work[item.id]=nil
        if let image=result {remember(image,id:item.id)}
        return result
    }
}
struct TransferPreview:View {
    let item:Transfer
    @State private var image:UIImage?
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
            if let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else if !finished {ProgressView().controlSize(.small)}
            else {Image(systemName:symbol).font(.title2).foregroundStyle(Color.tide)}
        }.clipped().overlay(alignment:.bottomLeading){
            if image != nil && item.asset.kind != .image {
                Image(systemName:symbol).font(.system(size:11,weight:.semibold))
                    .foregroundStyle(.white).frame(width:21,height:21)
                    .background(.black.opacity(0.55),in:.circle).padding(5)
            }
        }
        .task(id:item.id.uuidString+item.phase.rawValue) {
            finished=false
            let result=await RecordCoverStore.shared.image(for:item)
            guard !Task.isCancelled else{return}
            image=result;finished=true
        }.accessibilityHidden(true)
    }
}
