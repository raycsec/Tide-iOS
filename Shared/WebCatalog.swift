import Foundation

enum WebOrigin:String,Codable,Hashable,Sendable,CaseIterable {
    case page, original, background, embed, script, related, dynamic, icon
    var label:String {
        switch self {
        case .page:return tr("页面图片")
        case .original:return tr("原图链接")
        case .background:return tr("背景图")
        case .embed:return tr("弹窗与内嵌")
        case .script:return tr("脚本引用")
        case .related:return tr("关联页面")
        case .dynamic:return tr("动态加载")
        case .icon:return tr("图标")
        }
    }
}

struct WebSummary:Codable,Sendable {
    var documents=1
    var omitted=0
    var protectedStreams=0
    var unresolvedStreams=0
    var related=[URL]()
    var expanded=false
    var dynamic=false
    var linkedGallery:URL?
    // In-memory continuation only. A partially scanned preview must still
    // decode as an ordinary history entry after an upgrade or a restart.
    var pending:[WebDependency]=[]
    var deferred:[Resource]=[]
    // Only valid for this scan. A new resolve can pick up a repaired link.
    // Omit failures and protected addresses from snapshots and intent output.
    var rejected=Set<URL>()
    var hasPending:Bool {!pending.isEmpty || !deferred.isEmpty}
    private enum CodingKeys:String,CodingKey {
        case documents,omitted,protectedStreams,unresolvedStreams,related,expanded,dynamic,linkedGallery
    }
}

struct ClipGroup:Identifiable {
    let id:String
    var choices:[Resource]
    func preferred(limit:Int,manual:UUID?=nil)->Resource? {
        if let manual,let chosen=choices.first(where:{$0.id==manual}) {return chosen}
        return VideoProfile.index(choices,limit:limit).map{choices[$0]}
    }
}

extension Post {
    var clipGroups:[ClipGroup] {
        var groups=[ClipGroup](),lookup=[String:Int]()
        for video in videos {
            let id=video.videoGroup ?? "video"
            if let index=lookup[id] {groups[index].choices.append(video)}
            else {
                lookup[id]=groups.count
                groups.append(ClipGroup(id:id,choices:[video]))
            }
        }
        return groups
    }
}

/// A context-free parser shared by the app, share extension and App Intents.
/// Only explicit HTTP(S) references are resolved. Never guess numbered files.
enum WebLink {
    static let photos:Set<String>=["jpg","jpeg","png","gif","webp","avif","bmp","heic","heif","apng","jpe","jfif","tif","tiff","jxl","ico","svg"]
    static let movies:Set<String>=["mp4","m4v","mov","webm","mkv","ts","avi","mpeg","mpg","m2ts","ogv","3gp"]
    static let manifests:Set<String>=["m3u8","mpd"]
    static func suffix(_ url:URL)->String {url.pathExtension.lowercased()}
    #if DEBUG && targetEnvironment(simulator)
    private static func fixture(_ u:URL)->Bool {
        let args=ProcessInfo.processInfo.arguments
        guard let i=args.firstIndex(of:"-WebTransferProbe"),args.contains("-TideUITest"),
              args.count>i+2,let port=UInt16(args[i+1]),port>1023,let token=UUID(uuidString:args[i+2]) else{return false}
        return u.scheme=="http" && u.user==nil && u.password==nil && u.host=="127.0.0.1" &&
               u.port==Int(port) && u.path.hasPrefix("/"+token.uuidString+"/")
    }
    #endif
    static func isPublic(_ u:URL)->Bool {
        #if DEBUG && targetEnvironment(simulator)
        if fixture(u){return true}
        #endif
        guard u.scheme?.lowercased()=="https",u.user==nil,u.password==nil,
              let h=u.host?.lowercased(),h.contains("."),!h.hasSuffix("."),
              !h.contains(":"),!h.contains("%"),h.utf8.count<=253,
              let end=h.split(separator:".").last,end.first?.isLetter==true,
              !["local","localhost","internal","lan","home","onion","arpa"].contains(String(end))
        else{return false}
        return true
    }
    static func target(_ value:String?,at base:URL)->URL? {
        guard let value,!value.isEmpty,value.utf8.count<=8192 else{return nil}
        var path=value.cleaned
        guard !path.isEmpty,!path.hasPrefix("#"),!path.contains("\0") else{return nil}
        path=path.replacingOccurrences(of:"\\/",with:"/")
            .replacingOccurrences(of:"\\u002F",with:"/",options:.caseInsensitive)
            .replacingOccurrences(of:"\\u0026",with:"&",options:.caseInsensitive)
            .replacingOccurrences(of:"&#x2F;",with:"/",options:.caseInsensitive)
            .replacingOccurrences(of:"&#47;",with:"/").replacingOccurrences(of:"&#38;",with:"&")
        guard !path.contains("\\"),let link=URL(string:path,relativeTo:base)?.absoluteURL,
              var parts=URLComponents(url:link,resolvingAgainstBaseURL:false) else{return nil}
        #if DEBUG && targetEnvironment(simulator)
        if fixture(link) {return link}
        #endif
        if parts.scheme?.lowercased()=="http" {parts.scheme="https"}
        parts.host=parts.host?.lowercased()
        if parts.port==443 {parts.port=nil}
        parts.fragment=nil
        guard let url=parts.url,isPublic(url),url.absoluteString.utf8.count<=8192 else{return nil}
        return url
    }
    static func sameOrigin(_ a:URL,_ b:URL)->Bool {
        a.host?.lowercased()==b.host?.lowercased() && a.scheme==b.scheme && (a.port ?? 443)==(b.port ?? 443)
    }
    static func mediaKind(_ url:URL)->Kind? {
        let ext=suffix(url)
        if photos.contains(ext){return .image}
        if movies.contains(ext) || manifests.contains(ext){return .video}
        return nil
    }
    static func stream(_ url:URL,type:String="")->StreamRef? {
        let t=type.lowercased()
        if suffix(url)=="m3u8" || t.contains("mpegurl"){return StreamRef(kind:.hls)}
        if suffix(url)=="mpd" || t.contains("dash+xml"){return StreamRef(kind:.dash)}
        return nil
    }
}

struct WebDependency:Hashable,Sendable {
    enum Mode:Hashable,Sendable {case css,script,embed,related}
    let url:URL
    let mode:Mode
    let depth:Int
}

/// Preserve source order and selection IDs when later passes add references.
struct WebCatalog {
    var post:Post
    var info:WebSummary
    private(set) var dependencies=[WebDependency]()
    private var visited=Set<URL>()
    private var photos=[URL:Int]()
    private var clips=[URL:Int]()
    private var pageLinks=Set<URL>()
    private var scope:WebOrigin
    init(_ existing:Post,scope:WebOrigin = .page) {
        post=existing
        info=existing.webScan ?? WebSummary()
        self.scope=scope
        visited.insert(existing.source)
        for (i,r) in existing.images.enumerated() {for u in r.urls {photos[u]=i}}
        for (i,r) in existing.videos.enumerated() {
            for u in r.urls {clips[u]=i}
            if let manifest=r.stream?.master {clips[manifest]=i}
        }
        pageLinks.formUnion(info.related)
        let pending=info.pending
        info.pending.removeAll()
        for doc in pending {dependency(doc.url,mode:doc.mode,depth:doc.depth)}
    }
    init(url:URL) {
        self.init(Post(source:url,site:.web,title:""))
    }
    func result()->Post {
        var p=post
        p.webScan=info
        // The favicon often precedes the actual cover in document order.
        p.images=post.images.filter{$0.origin != .icon}+post.images.filter{$0.origin == .icon}
        return p
    }
    mutating func seedRelated(){
        for link in info.related {dependency(link,mode:.related,depth:1)}
        info.expanded=true
    }
    mutating func dependency(_ url:URL,mode:WebDependency.Mode,depth:Int) {
        guard url != post.source,WebLink.isPublic(url) else{return}
        if mode != .css && !WebLink.sameOrigin(post.source,url) {return}
        if mode == .embed || mode == .related {
            guard url.path.range(of:#"(?i)(^|/)(?:log[-_]?out|sign[-_]?out|delete|unsubscribe|remove|checkout)(?:[./]|$)"#,options:.regularExpression)==nil else{return}
        }
        guard visited.insert(url).inserted else{return}
        dependencies.append(WebDependency(url:url,mode:mode,depth:depth))
    }
    mutating func related(_ url:URL) {
        let directory=post.source.deletingLastPathComponent()
        guard !info.expanded,WebLink.sameOrigin(post.source,url),url != post.source,
              ["html","htm","xhtml","shtml"].contains(WebLink.suffix(url)),
              url.deletingLastPathComponent().standardized.path==directory.standardized.path,
              pageLinks.insert(url).inserted else{return}
        info.related.append(url)
    }
    mutating func linkedImage(_ url:URL) {
        if url.query==nil && pageLinks.contains(url) {info.linkedGallery=url}
    }
    mutating func image(_ urls:[URL],origin:WebOrigin,w:Int=0,h:Int=0) {
        var seen=Set<URL>()
        let choices=urls.filter{!info.rejected.contains($0) && seen.insert($0).inserted && WebLink.mediaKind($0) != .video}
        guard let u=choices.first else{return}
        if let i=choices.compactMap({photos[$0]}).first {
            let previous=post.images[i]
            if choices.count>1 {
                let candidates=choices.filter{photos[$0]==nil || photos[$0]==i}
                let combined=candidates+previous.urls.filter{!seen.contains($0)}
                post.images[i].urls=combined
                for link in post.images[i].urls {photos[link]=i}
            }
            if previous.w==0 && previous.urls.first==u {post.images[i].w=w;post.images[i].h=h}
            if previous.origin == .script && origin != .script {post.images[i].origin=origin}
            return
        }
        let addresses=choices
        for v in addresses {photos[v]=post.images.count}
        let type = scope == .page ? origin:scope
        post.images.append(Resource(kind:.image,urls:addresses,w:w,h:h,origin:type))
    }
    mutating func video(_ u:URL,origin:WebOrigin,group:String?=nil,poster:URL?=nil,meta:Object=[:],type:String="") {
        guard !info.rejected.contains(u),WebLink.mediaKind(u) != .image else{return}
        let poster=poster.flatMap{info.rejected.contains($0) ? nil:$0}
        if let index=clips[u] {
            if let poster,post.videos[index].preview==nil {post.videos[index].preview=poster}
            if let group,post.videos[index].stream==nil {post.videos[index].videoGroup=group}
            if post.videos[index].w==0 && meta.num("width")>0 {
                post.videos[index].w=meta.num("width");post.videos[index].h=meta.num("height")
            }
            if let fps=meta.frames {post.videos[index].fps=fps}
            if let codec=meta.encoding {post.videos[index].codec=codec}
            return
        }
        clips[u]=post.videos.count
        let stream=WebLink.stream(u,type:type)
        let ext=WebLink.suffix(u)
        let label=stream?.label ?? (WebLink.movies.contains(ext) ? ext.uppercased():"")
        let identifier=group ?? u.absoluteString
        post.videos.append(Resource(kind:.video,urls:[u],preview:poster,
            w:meta.num("width"),h:meta.num("height"),rate:max(0,meta.num("bitrate")),
            fps:meta.frames,codec:meta.encoding,tag:label,origin:scope == .page ? origin:scope,
            videoGroup:identifier,stream:stream))
    }
    mutating func reference(_ u:URL,origin:WebOrigin,poster:URL?=nil) {
        switch WebLink.mediaKind(u) {
        case .image:image([u],origin:origin)
        case .video:video(u,origin:origin,poster:poster)
        default:break
        }
    }
    /// Each worker owns its dictionaries. Fold results in document order,
    /// so the fastest CDN cannot change selection order or the cover.
    mutating func merge(_ part:WebCatalog) {
        for r in part.post.images {image(r.urls,origin:r.origin ?? .page,w:r.w,h:r.h)}
        for r in part.post.videos {
            guard let url=r.urls.first else{continue}
            var meta:Object=["width":r.w,"height":r.h,"bitrate":r.rate]
            if let fps=r.fps {meta["fps"]=fps}
            if let codec=r.codec {meta["codecs"]=codec}
            video(url,origin:r.origin ?? .page,group:r.videoGroup,poster:r.preview,meta:meta,
                  type:r.stream?.kind == .hls ? "application/vnd.apple.mpegurl":r.stream?.kind == .dash ? "application/dash+xml":"")
        }
        for ref in part.dependencies {dependency(ref.url,mode:ref.mode,depth:ref.depth)}
        info.documents+=1
    }
    mutating func scan(_ page:Resolver.Page,mode:WebDependency.Mode?=nil,depth:Int=0){
        switch mode {
        case .css:css(page.body,base:page.url,depth:depth)
        case .script:script(page.body,base:post.source)
        default:html(page.body,base:page.url,origin:mode == .related ? .related:mode == .embed ? .embed:.page,depth:depth)
        }
    }
}
