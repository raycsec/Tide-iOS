import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PhotoVersion:Identifiable,Hashable,Sendable {
    let url:URL
    let format:String
    let w:Int
    let h:Int
    let bytes:Int64?
    var id:URL {url}
    var resolution:String {w>0 && h>0 ? "\(w) × \(h)":tr("未知")}
    var area:Int64 {Int64(w)*Int64(h)}
    static let preferences=["AUTO","JPEG","PNG","HEIC","WebP","AVIF","GIF"]
    static func format(_ name:String)->String {
        switch name.lowercased(){
        case "jpeg","jpg","jpe":return "JPEG"
        case "heic","heif":return "HEIC"
        case "webp":return "WebP"
        case "":return tr("未知")
        default:return name.uppercased()
        }
    }
    static func ranked(_ options:[PhotoVersion],preference:String,live:Bool)->[PhotoVersion] {
        let order=options.sorted{$0.area>$1.area}
        let preferred=live ? "JPEG":preference
        if preferred=="AUTO" {return order}
        return order.filter{$0.format==preferred}+order.filter{$0.format != preferred}
    }
    static func resolve(_ item:Resource,versions:[PhotoVersion],preference:String,manual:URL?)->Resource {
        guard item.kind != .video,let primary=item.urls.first else{return item}
        var image=item
        let live=item.kind == .live || !item.motion.isEmpty
        let sorted=ranked(versions,preference:preference,live:live)
        let exact=sorted.first{$0.url==manual}
        guard let first=exact ?? sorted.first else{return item}
        image.photoSource=item.photoSource ?? primary
        if exact != nil {
            image.urls=[first.url]
        } else {
            let known=Set(sorted.map(\.url))
            let more=item.urls.filter{!known.contains($0)}
            image.urls=sorted.map(\.url)+more
            // A CDN can reject byte ranges but serve the full original.
            // Keep that original first if no explicit format matched.
            if !known.contains(primary),!item.key.isEmpty,
               (preference=="AUTO" || first.format != preference),!live {
                image.urls=[primary]+image.urls.filter{$0 != primary}
                return image
            }
        }
        image.codec=first.format
        if first.w>0 && first.h>0 {image.w=first.w;image.h=first.h}
        return image
    }
}

/// Read a bounded prefix, inspect its actual image type and dimensions and
/// keep only metadata. The original URL is used for the full download.
actor PhotoInspector {
    static let shared=PhotoInspector()
    private var results=[URL:PhotoVersion]()
    private var flights=[URL:Task<PhotoVersion?,Never>]()
    private let session:URLSession
    init(){
        let c=URLSessionConfiguration.ephemeral
        c.httpCookieStorage=HTTPCookieStorage.shared
        c.httpMaximumConnectionsPerHost=4
        c.timeoutIntervalForRequest=5
        c.timeoutIntervalForResource=8
        session=URLSession(configuration:c)
    }
    func purge(){
        flights.values.forEach{$0.cancel()}
        flights.removeAll();results.removeAll()
    }
    static func prepared(_ items:[Resource],site:Site,preference:String)async->[Resource] {
        var output=items
        var pending=items.indices.filter {i in
            let item=items[i]
            return item.kind != .video && item.photoSource==nil && item.urls.count>1
        }.makeIterator()
        await withTaskGroup(of:(Int,Resource).self){group in
            func choose(_ i:Int) async ->(Int,Resource) {
                let list=await inspect(items[i],site:site)
                return (i,PhotoVersion.resolve(items[i],versions:list,preference:preference,manual:nil))
            }
            for _ in 0..<4 {
                if let i=pending.next(){group.addTask{await choose(i)}}
            }
            for await (i,pic) in group {
                output[i]=pic
                if !Task.isCancelled,let j=pending.next(){group.addTask{await choose(j)}}
            }
        }
        return output
    }
    static func inspect(_ item:Resource,site:Site) async -> [PhotoVersion] {
        let urls=Array(item.urls.prefix(16))
        return await withTaskGroup(of:PhotoVersion?.self){group in
            var found=[URL:PhotoVersion]()
            var pending=urls.makeIterator()
            for _ in 0..<3 {
                if let url=pending.next(){group.addTask{await shared.read(url,site:site)}}
            }
            for await value in group {
                if let value {found[value.url]=value}
                if !Task.isCancelled,let url=pending.next(){group.addTask{await shared.read(url,site:site)}}
            }
            return urls.compactMap{found[$0]}
        }
    }
    private func read(_ url:URL,site:Site) async->PhotoVersion? {
        if let value=results[url]{return value}
        if let flight=flights[url]{return await flight.value}
        guard !Task.isCancelled else{return nil}
        let network=session
        let task=Task.detached(priority:.utility){() ->PhotoVersion? in
            do {
                let source:CGImageSource
                let size:Int64?
                if url.isFileURL {
                    guard let src=CGImageSourceCreateWithURL(url as CFURL,nil) else{return nil}
                    source=src
                    size=(try url.resourceValues(forKeys:[.fileSizeKey]).fileSize).map(Int64.init)
                } else {
                    var request=Resolver.request(url,site:site)
                    request.timeoutInterval=5
                    request.setValue("bytes=0-65535",forHTTPHeaderField:"Range")
                    request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                    let (stream,reply)=try await network.bytes(for:request)
                    defer{stream.task.cancel()}
                    guard let http=reply as? HTTPURLResponse,[200,206].contains(http.statusCode),
                          !(http.mimeType ?? "").contains("html") else{return nil}
                    size=SizeHeader.length(http)
                    source=CGImageSourceCreateIncremental(nil)
                    var data=Data()
                    for try await byte in stream {
                        data.append(byte)
                        if data.count==4096 || data.count==16384 {
                            CGImageSourceUpdateData(source,data as CFData,false)
                            if let p=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                               p[kCGImagePropertyPixelWidth] != nil,p[kCGImagePropertyPixelHeight] != nil {break}
                        }
                        if data.count>=65536 {break}
                    }
                    CGImageSourceUpdateData(source,data as CFData,size==Int64(data.count))
                }
                guard let type=CGImageSourceGetType(source) as String?,
                      let ext=UTType(type)?.preferredFilenameExtension else{return nil}
                let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
                let width=props?[kCGImagePropertyPixelWidth] as? Int ?? 0
                let height=props?[kCGImagePropertyPixelHeight] as? Int ?? 0
                guard width>=0,height>=0,width<=131072,height<=131072 else{return nil}
                return PhotoVersion(url:url,format:PhotoVersion.format(ext),w:width,h:height,bytes:size)
            } catch {return nil}
        }
        flights[url]=task
        let value=await task.value
        flights[url]=nil
        if let value,!task.isCancelled {
            if results.count>=512 {results.removeAll(keepingCapacity:true)}
            results[url]=value
            if let size=value.bytes {SizeHeader.record(url,metadata:["size":size])}
        }
        return value
    }
}
