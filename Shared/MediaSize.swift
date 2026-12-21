import Photos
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
        cfg.httpCookieStorage=HTTPCookieStorage.shared
        session=URLSession(configuration:cfg)
    }
    func purge(){cache.removeAllObjects()}
    func measure(_ url:URL,site:Site) async -> Int64? {
        if let n=SizeHeader.declared(url){return n}
        if let value=cache.object(forKey:url as NSURL){return value.int64Value}
        if let ongoing=tasks[url] {return await ongoing.value}
        let connection=session
        let task=Task(priority:.utility) { ()->Int64? in
            if url.isFileURL {return (try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize).map(Int64.init)}
            for head in [true,false] {
                var req=Resolver.request(url,site:site)
                req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                req.timeoutInterval=7
                if head {req.httpMethod="HEAD"} else {req.setValue("bytes=0-0",forHTTPHeaderField:"Range")}
                do {
                    let (bytes,r)=try await connection.bytes(for:req)
                    defer {bytes.task.cancel()}
                    guard let http=r as? HTTPURLResponse else{continue}
                    if let n=SizeHeader.length(http){return n}
                } catch {continue}
            }
            return nil
        }
        tasks[url]=task
        let result=await task.value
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
    @State private var label="…"
    var body:some View {
        Text(label).monospacedDigit().lineLimit(1)
            .task(id:source){
                let value=await source.displaySize()
                if !Task.isCancelled {label=value}
            }
    }
}

extension PreviewSource {
    func displaySize() async -> String {
        let local=await match()
        guard !Task.isCancelled else{return tr("未知")}
        if let file=local.file {
            let urls=[file.main,file.paired].compactMap{$0}
            if urls.allSatisfy({FileManager.default.isReadableFile(atPath:$0.path)}) {
                return await MediaSize.total(urls,site:site)
            }
        }
        if let asset=local.asset {
            let parts=PHAssetResource.assetResources(for:asset).filter{[.photo,.pairedVideo,.video].contains($0.type)}
            if #available(iOS 27.0,*) {
                let sizes=parts.compactMap{$0.dataSize}
                if !sizes.isEmpty,sizes.count==parts.count {
                    let n=sizes.reduce(Int64(0)){$0+Int64($1)}
                    if n>0 {return ByteCountFormatter.string(fromByteCount:n,countStyle:.file)}
                }
            }
            return tr("未知")
        }
        do{try await Task.sleep(for:.milliseconds(140))}catch{return tr("未知")}
        return await MediaSize.total(item.fileComponents,site:site)
    }
}
