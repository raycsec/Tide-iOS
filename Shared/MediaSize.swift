import Photos
import UniformTypeIdentifiers
import Foundation
import SwiftUI

extension Resource {
    var fileComponents:[URL] {
        stream == nil ? [urls.first,audio.first,motion.first].compactMap{$0}:[]
    }
}
actor MediaSize {
    static let shared=MediaSize()
    private let cache=NSCache<NSURL,NSNumber>()
    private var tasks=[URL:Task<Int64?,Never>]()
    private let session:URLSession
    init(){
        cache.countLimit=500
        let cfg=URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest=7
        cfg.timeoutIntervalForResource=12
        cfg.httpMaximumConnectionsPerHost=3
        cfg.urlCache=nil
        cfg.httpCookieStorage=HTTPCookieStorage.shared
        session=URLSession(configuration:cfg)
    }
    func clearCache() { cache.removeAllObjects() }
    func purge(){
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        cache.removeAllObjects()
    }
    func measure(_ url:URL,site:Site) async -> Int64? {
        guard !Task.isCancelled else{return nil}
        if url.isFileURL {return (try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize).map(Int64.init)}
        if let n=SizeHeader.declared(url){return n}
        if let value=cache.object(forKey:url as NSURL){return value.int64Value}
        if let ongoing=tasks[url] {
            let value=await ongoing.value
            return ongoing.isCancelled || Task.isCancelled ? nil : value
        }
        guard tasks.count < 32 else {return nil}
        let connection=session
        let task=Task(priority:.utility) { ()->Int64? in
            for head in [true,false] {
                guard !Task.isCancelled else {return nil}
                var req=Resolver.request(url,site:site)
                req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                req.timeoutInterval=7
                if head {req.httpMethod="HEAD"} else {req.setValue("bytes=0-0",forHTTPHeaderField:"Range")}
                do {
                    let (bytes,r)=try await connection.bytes(for:req)
                    defer {bytes.task.cancel()}
                    guard !Task.isCancelled, let http=r as? HTTPURLResponse else{continue}
                    if let n=SizeHeader.length(http){return n}
                } catch {continue}
            }
            return nil
        }
        tasks[url]=task
        let result=await task.value
        guard tasks[url] == task else { return nil }
        tasks[url]=nil
        if let value=result {cache.setObject(NSNumber(value:value),forKey:url as NSURL)}
        return result
    }
    static func total(_ urls:[URL],site:Site) async -> String {
        var sum:Int64=0
        for url in urls {
            guard !Task.isCancelled,let count=await shared.measure(url,site:site),count>0,count<Int64.max-sum else{return tr("未知")}
            sum+=count
        }
        return sum>0 ? ByteCountFormatter.string(fromByteCount:sum,countStyle:.file):tr("未知")
    }
}
struct FileSizeText:View {
    let sources:[URL]
    let site:Site
    @State private var caption="…"
    var body:some View {
        Text(caption).monospacedDigit().lineLimit(1).task(id:sources){
            caption="…"
            do{try await Task.sleep(for:.milliseconds(140))}catch{return}
            let value=await MediaSize.total(sources,site:site)
            if !Task.isCancelled {caption=value}
        }
    }
}


/// Use the size of the matching saved resource before considering a site probe.
/// Original URLs and file components are still used for a different rendition.
struct PreviewFileSize: View {
    let source: PreviewSource
    var onFormat: ((String) -> Void)? = nil
    @State private var label="…"
    var body:some View {
        Text(label).monospacedDigit().lineLimit(1)
            .task(id:source){
                label="…"
                let value=await source.displayInfo()
                guard !Task.isCancelled else{return}
                label=value.size
                if let format=value.format {onFormat?(format)}
            }
    }
}

extension PreviewSource {
    struct Info {
        var size:String
        var format:String? = nil
        var width:Int = 0
        var height:Int = 0
    }
    // A single already-saved version needs no network inspection, even
    // when its original CDN URL is expired. Do not alter the download choice.
    func soleSavedPhoto() async -> (version:PhotoVersion,size:String)? {
        guard item.kind != .video,item.urls.count==1,let url=item.urls.first,!url.isFileURL else{return nil}
        let info=await displayInfo(localOnly:true)
        guard !Task.isCancelled,let format=info.format,!format.isEmpty else{return nil}
        let w=info.width>0 ? info.width:item.w
        let h=info.height>0 ? info.height:item.h
        guard w>0,h>0 else{return nil}
        return (PhotoVersion(url:url,format:format,w:w,h:h,bytes:nil),info.size)
    }
    func displayInfo(localOnly:Bool=false) async -> Info {
        let local=await match()
        let unknown=Info(size:tr("未知"))
        guard !Task.isCancelled else{return unknown}
        var format:String?
        if let asset=local.asset {
            let parts=PHAssetResource.assetResources(for:asset).filter{[.photo,.pairedVideo,.video].contains($0.type)}
            if let still=parts.first(where:{$0.type == .photo}),
               let ext=UTType(still.uniformTypeIdentifier)?.preferredFilenameExtension {
                format=PhotoVersion.format(ext)
            }
            if #available(iOS 27.0,*) {
                let sizes=parts.compactMap{$0.dataSize}
                if !sizes.isEmpty,sizes.count==parts.count {
                    var n:Int64=0
                    for value in sizes {
                        guard let bytes=Int64(exactly:value),bytes>=0,bytes<=Int64.max-n else {n=0;break}
                        n+=bytes
                    }
                    if n>0 {return Info(size:ByteCountFormatter.string(fromByteCount:n,countStyle:.file),format:format,
                                        width:asset.pixelWidth,height:asset.pixelHeight)}
                }
            }
        }
        if let file=await local.download() {
            let urls=[file.main,file.paired].compactMap{$0}
            if urls.allSatisfy({FileManager.default.isReadableFile(atPath:$0.path)}) {
                let result=await MediaSize.total(urls,site:site)
                let ext=file.main.pathExtension
                if format==nil,item.kind != .video,!ext.isEmpty {format=PhotoVersion.format(ext)}
                return Info(size:result,format:format)
            }
        }
        if let asset=local.asset {
            return Info(size:unknown.size,format:format,width:asset.pixelWidth,height:asset.pixelHeight)
        }
        guard !localOnly else{return unknown}
        do{try await Task.sleep(for:.milliseconds(140))}catch{return unknown}
        return Info(size:await MediaSize.total(item.fileComponents,site:site))
    }
}
