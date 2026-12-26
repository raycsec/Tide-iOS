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
    // A metadata excerpt may be extended by the same document during this scan.
    // Do not infer this from the length of a saved or structured article.
    var captionIsExcerpt = false
    var supplementalBytes = 0
    var manifestReads = 0
    var fetched = Set<URL>()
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

/// Limits apply to one parse, including documents discovered by the parser.
/// A large legitimate gallery may contain many short, distinct addresses.
enum WebLimits {
    static let urlBytes = 8192
    static let alternatives = 256
    static let references = media * 3
    static let markupMatches = 32_768
    static let dependencyDepth = 6
    static let metadataBytes = 6 * 1024 * 1024
    static let captionBytes = 256 * 1024
    #if MAIN_APP || !canImport(UIKit)
    static let media = 16_384
    static let dependencies = 256
    static let addressBudget = 12 * 1024 * 1024
    static let supplementalBudget = 48 * 1024 * 1024
    static let manifests = 128
    #else
    static let media = 4096
    static let dependencies = 96
    static let addressBudget = 3 * 1024 * 1024
    static let supplementalBudget = 12 * 1024 * 1024
    static let manifests = 32
    #endif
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
              u.absoluteString.utf8.count <= WebLimits.urlBytes,
              u.port.map({ (1...65535).contains($0) }) ?? true,
              let h=u.host?.lowercased(),h.contains("."),!h.hasSuffix("."),!h.hasPrefix("."),!h.contains(".."),
              !h.contains(":"),!h.contains("%"),h.utf8.count<=253,
              let end=h.split(separator:".").last,end.first?.isLetter==true,
              !["local","localhost","internal","lan","home","onion","arpa"].contains(String(end))
        else{return false}
        return true
    }
    /// Explicit media attributes may point to extensionless CDN endpoints.
    /// Exclude obvious nonmedia targets and conflicting file types early.
    static func accepts(_ url: URL, as kind: Kind) -> Bool {
        guard isPublic(url) else { return false }
        let ext = suffix(url)
        if photos.contains(ext) { return kind != .video }
        if movies.contains(ext) || manifests.contains(ext) { return kind == .video }
        return !nonMedia.contains(ext)
    }
    private static let nonMedia: Set<String> = [
        "html", "htm", "xhtml", "shtml", "css", "js", "mjs", "json", "xml", "txt", "pdf",
        "zip", "rar", "7z", "tar", "gz", "exe", "dmg", "apk", "ipa", "plist", "woff", "woff2",
        "mp3", "aac", "wav", "flac", "ogg", "m4a", "vtt", "srt"
    ]
    static func target(_ value:String?,at base:URL)->URL? {
        guard let value,!value.isEmpty,value.utf8.count<=WebLimits.urlBytes else{return nil}
        var path=value.cleaned
        guard !path.isEmpty,!path.hasPrefix("#"),path.rangeOfCharacter(from:.controlCharacters)==nil else{return nil}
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
        guard let url=parts.url,isPublic(url) else{return nil}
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
    var structuredBody = false
    var structuredTitle = false
    private(set) var dependencies=[WebDependency]()
    private var visited=Set<URL>()
    private var photos=[URL:Int]()
    private var clips=[URL:Int]()
    private var pageLinks=Set<URL>()
    private var scope:WebOrigin
    private var addressBytes = 0
    private var streamCount = 0

    private mutating func reserve(_ url: URL) -> Bool {
        let size = url.absoluteString.utf8.count
        guard addressBytes + size <= WebLimits.addressBudget,
              photos.count + clips.count < WebLimits.references else {
            info.omitted += 1
            return false
        }
        addressBytes += size
        return true
    }
    private var full: Bool {
        post.images.count + post.videos.count >= WebLimits.media
    }
    init(_ existing:Post,scope:WebOrigin = .page) {
        post=existing
        info=existing.webScan ?? WebSummary()
        self.scope=scope
        visited.insert(existing.source)
        visited.formUnion(info.fetched)
        for (i,r) in existing.images.enumerated() {for u in r.urls {photos[u]=i; addressBytes += u.absoluteString.utf8.count}}
        for (i,r) in existing.videos.enumerated() {
            for u in r.urls {clips[u]=i; addressBytes += u.absoluteString.utf8.count}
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
        guard !visited.contains(url) else { return }
        guard (1...WebLimits.dependencyDepth).contains(depth),
              visited.count <= WebLimits.dependencies else {
            info.omitted += 1
            return
        }
        visited.insert(url)
        dependencies.append(WebDependency(url:url,mode:mode,depth:depth))
    }
    mutating func related(_ url:URL) {
        let directory=post.source.deletingLastPathComponent()
        guard !info.expanded,WebLink.sameOrigin(post.source,url),url != post.source,
              ["html","htm","xhtml","shtml"].contains(WebLink.suffix(url)),
              url.deletingLastPathComponent().standardized.path==directory.standardized.path,
              WebLink.isPublic(url), !pageLinks.contains(url) else{return}
        guard pageLinks.count < WebLimits.dependencies else { info.omitted += 1; return }
        pageLinks.insert(url)
        info.related.append(url)
    }
    mutating func linkedImage(_ url:URL) {
        if url.query==nil && pageLinks.contains(url) {info.linkedGallery=url}
    }
    mutating func image(_ urls:[URL],origin:WebOrigin,w:Int=0,h:Int=0) {
        guard !Task.isCancelled else { return }
        var seen = Set<URL>()
        let choices = urls.prefix(WebLimits.alternatives).filter {
            !info.rejected.contains($0) && seen.insert($0).inserted && WebLink.accepts($0, as: .image)
        }
        guard let first = choices.first else { return }
        let width = (0...131072).contains(w) ? w : 0, height = (0...131072).contains(h) ? h : 0
        // Distinct lazy images frequently share one placeholder or small
        // fallback. Only a primary URL can establish that two rows match.
        var match = photos[first]
        if match == nil {
            for candidate in choices.dropFirst() {
                if let index = photos[candidate], post.images[index].urls.first == candidate {
                    match = index
                    break
                }
            }
        }
        if let index = match {
            let previous = post.images[index]
            if choices.count > 1 && previous.urls.count < WebLimits.alternatives {
                var extras = WebLimits.alternatives - previous.urls.count
                var ranked = [URL]()
                for link in choices {
                    if photos[link] == index { ranked.append(link) }
                    else if photos[link] == nil && extras > 0 && reserve(link) {
                        photos[link] = index
                        extras -= 1
                        ranked.append(link)
                    }
                }
                post.images[index].urls = ranked + previous.urls.filter { !seen.contains($0) }
            }
            if previous.w == 0 && previous.urls.first == first {
                post.images[index].w = width
                post.images[index].h = height
            }
            if previous.origin == .script && origin != .script { post.images[index].origin = origin }
            return
        }
        guard !full else { info.omitted += 1; return }
        var addresses = [URL]()
        for url in choices where photos[url] == nil {
            guard reserve(url) else { break }
            photos[url] = post.images.count
            addresses.append(url)
        }
        guard !addresses.isEmpty else { return }
        let type = scope == .page ? origin:scope
        post.images.append(Resource(kind:.image,urls:addresses,w:width,h:height,origin:type))
    }
    func videoGroup(for url: URL) -> String? {
        guard let index = clips[url] else { return nil }
        return post.videos[index].videoGroup ?? url.absoluteString
    }
    mutating func video(_ u:URL,origin:WebOrigin,group:String?=nil,poster:URL?=nil,meta:Object=[:],type:String="") {
        guard !Task.isCancelled, !info.rejected.contains(u), WebLink.accepts(u, as: .video),
              !meta.protectedMedia else { return }
        let mime = type.lowercased()
        guard !mime.hasPrefix("audio/"), !mime.hasPrefix("image/"), !mime.contains("html"),
              !mime.contains("json"), mime != "application/pdf" else { return }
        let poster = poster.flatMap { info.rejected.contains($0) || !WebLink.accepts($0, as: .image) ? nil : $0 }
        if let index=clips[u] {
            if let poster,post.videos[index].preview==nil {post.videos[index].preview=poster}
            // A later standalone script reference adds no evidence that a
            // previously grouped rendition belongs to a different video.
            if let group, group != u.absoluteString, post.videos[index].stream == nil,
               post.videos[index].videoGroup == u.absoluteString {
                post.videos[index].videoGroup = group
            }
            if post.videos[index].w==0 && meta.num("width")>0 {
                post.videos[index].w=meta.num("width");post.videos[index].h=meta.num("height")
            }
            if let fps=meta.frames {post.videos[index].fps=fps}
            if let codec=meta.encoding {post.videos[index].codec=codec}
            return
        }
        let stream=WebLink.stream(u,type:type)
        guard !full, stream == nil || streamCount + info.manifestReads < WebLimits.manifests else {
            info.omitted += 1
            return
        }
        guard reserve(u) else { return }
        if stream != nil { streamCount += 1 }
        clips[u]=post.videos.count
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
        info.omitted += part.info.omitted
        info.documents += 1
    }
    mutating func scan(_ page:Resolver.Page,mode:WebDependency.Mode?=nil,depth:Int=0){
        switch mode {
        case .css:css(page.body,base:page.url,depth:depth)
        case .script:script(page.body,base:post.source)
        default:
            let mime = page.mime.lowercased().split(separator: ";").first ?? ""
            if mime.contains("json") {
                if let data = PageJSON.decode(page.body) { schema(data, at: page.url, includeText: depth == 0) }
            } else if mime == "text/plain" || mime == "text/markdown" {
                if depth == 0 { post.replaceCaption(.init(page.body)) }
            } else if depth == 0, mime.isEmpty || mime == "application/octet-stream",
                      ["txt", "md", "markdown"].contains(WebLink.suffix(page.url)) {
                // Some file hosts do not send text/plain. Keep this fallback
                // limited to text files, excluding binary and HTML responses.
                let excerpt = PageText.Body(page.body)
                let text = excerpt.text
                if text.hasPrefix("<") {
                    html(page.body, base: page.url, origin: .page, depth: depth)
                } else if !text.unicodeScalars.contains(where: {
                    $0.value == 0xFFFD || ($0.value < 32 && $0.value != 9 && $0.value != 10 && $0.value != 13)
                }) { post.replaceCaption(excerpt) }
            } else {
                html(page.body,base:page.url,origin:mode == .related ? .related:mode == .embed ? .embed:.page,depth:depth)
            }
        }
    }
}
