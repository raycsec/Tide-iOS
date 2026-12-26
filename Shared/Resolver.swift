import Foundation

typealias Object = [String:Any]
struct Problem: LocalizedError {
    let message: String
    init(_ message:String) { self.message=message }
    var errorDescription:String? { tr(message) }
}
enum Site:String, Codable, CaseIterable {
    case red="小红书", bili="哔哩哔哩", douyin="抖音", weibo="微博", youtube="YouTube", web="网页"
    static func detect(_ u:URL) -> Site {
        let host=u.host?.lowercased() ?? ""
        func isHost(_ d:String)->Bool { host==d || host.hasSuffix("."+d) }
        if isHost("youtube.com") || isHost("youtu.be") || isHost("youtube-nocookie.com") {return .youtube}
        if isHost("xiaohongshu.com") || isHost("rednote.com") || isHost("xhslink.com") || isHost("xhslink.cn") {return .red}
        if isHost("bilibili.com") || isHost("b23.tv") || isHost("bili2233.cn") {return .bili}
        if isHost("douyin.com") || isHost("iesdouyin.com") {return .douyin}
        if isHost("weibo.com") || isHost("weibo.cn") {return .weibo}
        return .web
    }
    var label:String {tr(rawValue)}
    var ref:String? {
        switch self {
        case .bili:return "https://www.bilibili.com/"
        case .red:return "https://www.xiaohongshu.com/"
        case .douyin:return "https://www.douyin.com/"
        case .weibo:return "https://m.weibo.cn/"
        case .youtube:return "https://www.youtube.com/"
        case .web:return nil
        }
    }
}
enum Kind:String,Codable {case image,video,live}
struct SoundTrack:Codable,Hashable {
    var title:String
    var urls:[URL]
}
struct Resource: Codable, Identifiable, Hashable {
    var id=UUID()
    var kind:Kind
    var urls:[URL]
    var audio:[URL]=[]
    var sounds:[SoundTrack]=[]
    var motion:[URL]=[]
    var motionMillis:Int=0
    var preview:URL?=nil
    var w:Int=0
    var h:Int=0
    var rate:Int=0
    var fps:Double?=nil
    var codec:String?=nil
    var tag:String=""
    var key:String=""
    var photoSource:URL?=nil
    var origin:WebOrigin?
    var videoGroup:String?
    var stream:StreamRef?
    var resolution:String {w>0 && h>0 ? "\(w) × \(h)" : tag.isEmpty ? tr("源文件") : tr(tag)}
    var quality:String {
        let extra=[tag==resolution ? "" : tr(tag), fpsLabel,codec ?? "",rate>0 ? String(format:"%.1f Mbps",Double(rate)/1000000):""].filter{!$0.isEmpty}.joined(separator:" · ")
        return resolution+(extra.isEmpty ? "" : " · "+extra)
    }
    var fpsLabel:String {
        guard let fps=fps,fps.isFinite,fps>0 else{return ""}
        let precise=String(format:"%.3f",locale:Locale(identifier:"en_US_POSIX"),fps)
        return precise.replacingOccurrences(of:#"\.?0+$"#,with:"",options:.regularExpression)+" fps"
    }
    var thumb:URL? {preview ?? (kind == .image ? urls.first : nil)}
}
struct Post:Identifiable,Codable {
    var id=UUID()
    var source:URL
    var site:Site
    var title:String
    var author:String=""
    var text:String=""
    var images:[Resource]=[]
    var videos:[Resource]=[]
    var warning:String?=nil
    var avatar:URL?=nil
    var webScan:WebSummary?
    // Optional for old history snapshots. Media filenames and localized
    // fallback titles are useful in Downloads, but are not source captions.
    var generatedTitle: Bool? = nil
    // Keep display warnings out of the original text and old snapshots readable.
    var captionLimited: Bool? = nil
    var hasCaption: Bool {
        func visible(_ value: String) -> Bool {
            value.unicodeScalars.contains {
                !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint && $0.properties.generalCategory != .control
            }
        }
        if visible(text) { return true }
        guard warning == nil, generatedTitle != true else { return false }
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return visible(value) && value != site.label + tr("作品") &&
            !(value == source.lastPathComponent && WebLink.mediaKind(source) != nil)
    }
    var caption: String {
        guard hasCaption else { return "" }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if generatedTitle == true || name.isEmpty || body.hasPrefix(name) { return body }
        return body.isEmpty ? name : name + "\n\n" + body
    }
    var cover:URL? {images.first?.thumb ?? videos.first?.thumb}
    var summary:String { [images.isEmpty ? "" : MediaText.photos(images.count),videos.isEmpty ? "" : clipGroups.count>1 ? fmt("%ld 段视频",clipGroups.count):tr("视频"),hasCaption ? tr("文案") : ""].filter{!$0.isEmpty}.joined(separator:" · ") }
}
extension String {
    func hits(_ regex:String,group:Int=1)->[String] {
        guard let r=try? NSRegularExpression(pattern:regex) else{return []}
        var values = [String]()
        r.enumerateMatches(in: self, range: NSRange(startIndex..., in: self)) { match, _, stop in
            guard !Task.isCancelled, values.count < WebLimits.markupMatches else { stop.pointee = true; return }
            guard let match, group >= 0, group < match.numberOfRanges,
                  let range = Range(match.range(at: group), in: self) else { return }
            values.append(String(self[range]))
        }
        return values
    }
    func one(_ regex: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: regex),
              let match = expression.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: self) else { return "" }
        return String(self[range])
    }
    var cleaned: String {
        PageText.entities(self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var address: URL? {
        guard !isEmpty, utf8.count <= WebLimits.urlBytes else { return nil }
        var value = cleaned
        if value.hasPrefix("//") { value = "https:" + value }
        if value.prefix(7).lowercased() == "http://" { value = "https://" + value.dropFirst(7) }
        guard !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: value), WebLink.isPublic(url) else { return nil }
        return url
    }
}
extension Dictionary where Key==String,Value==Any {
    func str(_ k:String)->String {(self[k] as? String) ?? (self[k] as? NSNumber)?.stringValue ?? ""}
    func num(_ k:String)->Int {
        let value=Int(str(k)) ?? 0
        if k=="width" || k=="height" {return (0...131072).contains(value) ? value:0}
        return value
    }
    func obj(_ k:String)->Object {self[k] as? Object ?? [:]}
    func rows(_ k: String) -> [Object] {
        guard let values = self[k] as? [Any] else { return [] }
        return values.prefix(WebLimits.media).compactMap { $0 as? Object }
    }
    func urls(_ k: String = "url_list") -> [URL] {
        guard let values = self[k] as? [Any] else { return [] }
        return values.prefix(WebLimits.alternatives).compactMap { ($0 as? String)?.address }
    }
}
enum RetryPolicy {
    static let limit=9
    static func count(_ value:Int)->Int {min(limit,max(0,value))}
}
enum VideoProfile {
    static let limits=[0,8640,6480,5400,4320,3240,2880,2160,1440,1080,720,480,360]
    static func label(_ n:Int)->String {
        if n==0 {return "AUTO"}
        let name=[8640:"16K",6480:"12K",5400:"10K",4320:"8K",3240:"6K",2880:"5K",2160:"4K"]
        return (name[n].map{$0+" · "} ?? "")+String(n)+"p"
    }
    static func higher(_ a:Resource,_ b:Resource)->Bool {
        func area(_ item: Resource) -> Int64 {
            guard (1...131072).contains(item.w), (1...131072).contains(item.h) else { return 0 }
            return Int64(item.w) * Int64(item.h)
        }
        let ap = area(a), bp = area(b)
        if ap != bp {return ap>bp}
        if (a.fps ?? 0) != (b.fps ?? 0){return (a.fps ?? 0)>(b.fps ?? 0)}
        return a.rate>b.rate
    }
    static func index(_ list:[Resource],limit:Int)->Int? {
        guard !list.isEmpty else{return nil}
        let known=list.indices.filter{list[$0].w>0 && list[$0].h>0}
        let all=known.isEmpty ? Array(list.indices):known
        var pool=all
        if limit>0 && !known.isEmpty {
            let eligible=known.filter{min(list[$0].w,list[$0].h)<=limit}
            if let minimum=known.map({min(list[$0].w,list[$0].h)}).min(),eligible.isEmpty {
                pool=known.filter{min(list[$0].w,list[$0].h)==minimum}
            } else {pool=eligible}
        }
        return pool.min{higher(list[$0],list[$1])}
    }
}
#if MAIN_APP
/// Only share an in-progress initial document read. Parsing and UUID creation
/// stay per caller. No response or identifier survives the final waiter.
private actor LandingReads {
    static let shared = LandingReads()
    private struct Key: Hashable { let url: URL; let site: Site }
    private struct Read {
        let generation: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Resolver.Page, Error>]
    }
    private var active: [Key: Read] = [:]

    func page(_ url: URL, site: Site) async throws -> Resolver.Page {
        try Task.checkCancellation()
        let key = Key(url: url, site: site), id = UUID()
        if let read = active[key] {
            guard read.waiters.count < 32 else { return try await Resolver.document(url, site: site) }
        } else if active.count >= WebConcurrency.maximum {
            return try await Resolver.document(url, site: site)
        }
        let page: Resolver.Page = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                if Task.isCancelled { waiter.resume(throwing: CancellationError()); return }
                if active[key] != nil {
                    active[key]?.waiters[id] = waiter
                    return
                }
                let task = Task {
                    do {
                        try Task.checkCancellation()
                        let page = try await Resolver.document(url, site: site)
                        finish(key, generation: id, result: .success(page))
                    } catch { finish(key, generation: id, result: .failure(error)) }
                }
                active[key] = Read(generation: id, task: task, waiters: [id: waiter])
            }
        } onCancel: { Task { await self.leave(key, id: id) } }
        try Task.checkCancellation()
        return page
    }

    private func leave(_ key: Key, id: UUID) {
        guard let waiter = active[key]?.waiters.removeValue(forKey: id) else { return }
        if active[key]?.waiters.isEmpty == true { active.removeValue(forKey: key)?.task.cancel() }
        waiter.resume(throwing: CancellationError())
    }

    private func finish(_ key: Key, generation: UUID, result: Result<Resolver.Page, Error>) {
        guard active[key]?.generation == generation, let read = active.removeValue(forKey: key) else { return }
        for waiter in read.waiters.values { waiter.resume(with: result) }
    }
}
#endif


enum Resolver {
    static let mobile="Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static let desktop="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36"
    static func link(_ text:String)->URL? { ShareLinks(text).preferred }
    static func request(_ u:URL,site:Site)->URLRequest {
        var r=URLRequest(url:u,timeoutInterval:20)
        if site == .web {r.httpShouldHandleCookies=false}
        r.setValue((site == .bili || site == .youtube) ? desktop:mobile,forHTTPHeaderField:"User-Agent")
        if site == .red,let host=u.host?.lowercased(),host=="rednote.com" || host.hasSuffix(".rednote.com"){
            r.setValue("https://www.rednote.com/",forHTTPHeaderField:"Referer")
        } else if let ref=site.ref {r.setValue(ref,forHTTPHeaderField:"Referer")}
        return r
    }
    struct Page: Sendable {
        var url:URL
        var body:String
        var mime:String=""
        var json: Object { PageJSON.decode(body) as? Object ?? [:] }
    }
    static func fetch(_ u:URL,site:Site) async throws -> Page {
        guard WebLink.isPublic(u) else { throw Problem("无法解析此链接。") }
        try Task.checkCancellation()
        let req=request(u,site:site)
        let trace=PageRequest(req,stage:"resolver."+site.rawValue)
        return try await trace.perform {
            let (stream,response)=try await URLSession.shared.bytes(for:req, delegate:WebRedirect(sameOrigin:false))
            defer {stream.task.cancel()}
            let final=response.url ?? u
            guard WebLink.isPublic(final) else { throw Problem("无法解析此链接。") }
            let status=(response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                await trace.reject(response,from:stream)
                throw Problem(fmt("平台返回 HTTP %ld，请检查链接或稍后重试。",status))
            }
            let mime=(response.mimeType ?? "").lowercased()
            if mime.hasPrefix("video/") || mime.hasPrefix("image/") {
                trace.response(response)
                return Page(url:final,body:"",mime:mime)
            }
            guard WebNetwork.permitsDocument(mime) else {
                trace.response(response, reason: "page.type")
                throw Problem("无法解析此链接。")
            }
            let data = try await trace.document(stream, reply: response, limit: WebLimits.metadataBytes,
                                                tooLarge: Problem("页面过大，请分享单条作品的链接。"))
            return Page(url: final, body: WebNetwork.decode(data, encoding: response.textEncodingName), mime: mime)
        }
    }
    fileprivate static func document(_ url: URL, site: Site) async throws -> Page {
        if site == .web { return try await WebNetwork.read(url, limit: WebConcurrency.documentBytes, timeout: 15) }
        return try await fetch(url, site: site)
    }
    static func landing(_ url: URL, site: Site, coalesce: Bool) async throws -> Page {
        #if MAIN_APP
        // Platform redirects may enter a signed-in host. Do not share those
        // reads if the shared cookie jar contains any site state.
        if coalesce, WebLink.stream(url) == nil,
           site == .web || HTTPCookieStorage.shared.cookies?.isEmpty != false {
            return try await LandingReads.shared.page(url, site: site)
        }
        #endif
        return try await document(url, site: site)
    }
    static func resolve(_ u:URL,retries:Int=2,preview:Bool=false,origin:String="manual") async throws -> Post {
        guard WebLink.isPublic(u) else { throw Problem("无法解析此链接。") }
        #if MAIN_APP
        let site=Site.detect(u)
        if [.red,.bili,.douyin,.weibo].contains(site){await WebSessions.shared.synchronize(site)}
        #endif
        return try await RequestTrace.resolve(u,from:origin,retries:RetryPolicy.count(retries),preview:preview) {
            #if MAIN_APP
            let firstRead = RequestTrace.attempt == 1 && (origin == "manual" || origin == "clipboard")
            #else
            let firstRead = false
            #endif
            var post=try await load(u,preview:preview,coalesce:firstRead)
            try Task.checkCancellation()
            post.title = PageText.limit(post.title, bytes: 4096)
            post.replaceCaption(.init(post.text, limited: post.captionLimited == true))
            post.author = PageText.limit(post.author, bytes: 1024)
            if post.site != .web {
                post.images = PlatformMedia.unique(post.images)
                post.videos = PlatformMedia.unique(post.videos).sorted(by: VideoProfile.higher)
            }
            guard !post.images.isEmpty || !post.videos.isEmpty || post.hasCaption || post.warning != nil || post.webScan != nil else {throw Problem("页面没有公开的媒体或文案，可能需要登录。")}
            if post.title.isEmpty {
                post.generatedTitle = true
                post.title = post.text.isEmpty ? post.site.label + tr("作品") : String(PageText.limit(post.text,bytes:4096).prefix(36))
            }
            return post
        }
    }
    static func load(_ u:URL,preview:Bool=false,coalesce:Bool=false) async throws -> Post {
        guard WebLink.isPublic(u) else { throw Problem("无法解析此链接。") }
        let site=Site.detect(u)
        let suffix=WebLink.suffix(u)
        if WebLink.movies.contains(suffix) {return Post(source:u,site:site,title:u.lastPathComponent,videos:[Resource(kind:.video,urls:[u],tag:suffix.uppercased())],generatedTitle:true)}
        if WebLink.photos.contains(suffix) {return Post(source:u,site:site,title:u.lastPathComponent,images:[Resource(kind:.image,urls:[u])],generatedTitle:true)}
        if site == .youtube {return try await YouTubeSource.resolve(u,coalesce:coalesce)}
        let page:Page
        do {
            page=try await landing(u,site:site,coalesce:coalesce)
        }
        catch {
            try Task.checkCancellation()
            if site == .bili && u.path.contains("/video/") {return try await bilibili(Page(url:u,body:""))}
            if site == .douyin && (u.path.contains("/video/") || u.path.contains("/note/")) {page=Page(url:u,body:"")}
            else {throw error}
        }
        if site == .web,WebLink.stream(page.url,type:page.mime) != nil {return try await ExpandedWeb.resolve(page)}
        if page.mime.hasPrefix("video/"){return Post(source:u,site:site,title:u.lastPathComponent,videos:[Resource(kind:.video,urls:[page.url])],generatedTitle:true)}
        if page.mime.hasPrefix("image/"){return Post(source:u,site:site,title:u.lastPathComponent,images:[Resource(kind:.image,urls:[page.url])],generatedTitle:true)}
        let dest=Site.detect(page.url)
        let platform=dest == .web ? site:dest
        switch platform {
        case .red:
            if let post=red(page){return post}
        case .douyin:
            if let post=douyin(page){return post}
            let id=page.url.absoluteString.one(#"(?:/(?:video|note|slides)/|modal_id=)(\d{12,22})"#)
            if !id.isEmpty {
                for kind in page.url.path.contains("note") ? ["slides","video"]:["video","slides"] {
                    try Task.checkCancellation()
                    guard let addr=URL(string:"https://www.iesdouyin.com/share/\(kind)/\(id)/"),addr != page.url else{continue}
                    if let html=try? await fetch(addr,site:.douyin),let post=douyin(html){return post}
                }
            }
        case .bili:return try await bilibili(page)
        case .weibo:
            let code=page.url.lastPathComponent
            if let rich=weiboPage(page) {return rich}
            if !code.one(#"^(\d{10,20})$"#).isEmpty,let u=("https://weibo.com/2/detail/"+code).address,
               u != page.url,let share=try? await fetch(u,site:.weibo),let richer=weiboPage(share){return richer}
            if !code.one(#"^([a-zA-Z0-9]{7,24})$"#).isEmpty,
               let a=URL(string:"https://m.weibo.cn/statuses/show?id="+code),
               let reply=try? await fetch(a,site:.weibo),let post=weibo(reply.json.obj("data"),url:page.url){return post}
        case .youtube:return try YouTubeSource.extract(page)
        case .web:return try await ExpandedWeb.resolve(page,preview:preview)
        }
        // Site-specific login walls must not become a gallery of site chrome.
        return generic(page,site:platform)
    }
    static func state(_ text: String, _ marker: String) -> Object {
        PageJSON.state(text, marker: marker) as? Object ?? [:]
    }
    /// Visit explicit data containers before ancillary recommendations.
    /// A page with an unrelated post must never silently select that post.
    static func find(_ input: Any, check: (Object) -> Bool) -> Object? {
        let priority = ["aweme_detail","awemeDetail","item_list","itemList","videoInfoRes","loaderData",
                        "noteData","note_data","note","status","mblog","data","props","pageProps"]
        var remaining = 32_768
        func visit(_ value: Any, depth: Int) -> Object? {
            guard depth < 18, remaining > 0, !Task.isCancelled else { return nil }
            remaining -= 1
            if let row = value as? Object {
                if check(row) { return row }
                for key in priority {
                    if let value = row[key], let result = visit(value, depth: depth + 1) { return result }
                }
                for (key, child) in row where !priority.contains(key) {
                    if remaining <= 0 { break }
                    if ["recommend","recommendList","related","comments","commentList","replies","feed"].contains(key) { continue }
                    if let result = visit(child, depth: depth + 1) { return result }
                }
            } else if let array = value as? [Any] {
                for child in array.prefix(128) {
                    if let result = visit(child, depth: depth + 1) { return result }
                }
            }
            return nil
        }
        return visit(input, depth: 0)
    }

    static func red(_ page: Page) -> Post? {
        var root = state(page.body, "__INITIAL_STATE__")
        if root.isEmpty { root = state(page.body, "__NEXT_DATA__") }
        if root.isEmpty && page.mime.contains("json") { root = page.json }
        let mobile = root.firstObject("noteData","note_data").obj("data").firstObject("noteData","note_data")
        let map = root.obj("note").firstObject("noteDetailMap","note_detail_map")
        let noteID = page.url.lastPathComponent
        let desktop = map.obj(noteID).obj("note")
        func matches(_ value: Object) -> Bool {
            let id = value.firstText("noteId","note_id")
            return id.isEmpty || id == noteID || noteID.one(#"^([a-fA-F0-9]{24})$"#).isEmpty
        }
        var note = !desktop.isEmpty ? desktop : matches(mobile) ? mobile : [:]
        if note.isEmpty {
            guard map.isEmpty else { return nil }
            note = find(root) { item in
                guard matches(item), item["desc"] != nil || item["title"] != nil else { return false }
                return item["imageList"] != nil || item["image_list"] != nil || item["video"] != nil ||
                    item["note_id"] != nil || item["noteId"] != nil
            } ?? [:]
        }
        guard !note.isEmpty else { return nil }
        let user = note.firstObject("user","userInfo","user_info")
        let desc = note.firstText("desc","description","content").replacingOccurrences(of:"[话题]#",with:"#")
        var post = Post(source: page.url, site: .red, title: note.firstText("title","displayTitle","display_title"),
                        author: user.firstText("nickname","nickName","nick_name"), text: desc)
        post.avatar = user.firstText("avatar","image","imageb").address
        let movie = note.obj("video")
        var photos = note.firstRows("imageList","image_list")
        if photos.isEmpty {
            let cover = note.obj("cover").isEmpty ? movie.obj("cover") : note.obj("cover")
            if !cover.isEmpty { photos = [cover] }
        }
        for photo in photos {
            if Task.isCancelled { return nil }
            var images = PlatformMedia.images(photo)
            let original = images.first
            var key = photo.firstText("fileId","file_id")
            if key.isEmpty { key = original?.absoluteString.one(#"sns-webpic-[^/]+/[^/]+/[^/]+/([^!?]+)"#) ?? "" }
            var item = Resource(kind:.image,urls:[],w:photo.num("width"),h:photo.num("height"))
            let live = photo.firstObject("livePhoto","live_photo")
            if !note.protectedMedia, !photo.protectedMedia, !live.protectedMedia {
                // The still URL is not a video fallback when a stream is absent.
                let info = photo["stream"] == nil ? live : photo
                if info["stream"] != nil || info["media"] != nil || info["playAddr"] != nil || info["play_addr"] != nil {
                    PlatformMedia.attachMotion(PlatformMedia.streams(info), to: &item)
                }
            }
            if key.utf8.count <= 1024, !key.one(#"^([a-zA-Z0-9_./~-]+)$"#).isEmpty,
               !key.contains(".."), !key.hasPrefix("/"),
               let source = ("https://sns-img-bd.xhscdn.com/" + key).address, WebLink.accepts(source, as: .image) {
                item.key = key
                item.preview = source
                images.insert(source, at: 0)
            }
            item.urls = PlatformMedia.links(images, as: .image)
            if !item.urls.isEmpty { post.images.append(item) }
        }
        post.images = PlatformMedia.unique(post.images)
        guard !note.protectedMedia, !movie.protectedMedia, !movie.obj("media").protectedMedia else { return post }
        let streams = PlatformMedia.streams(movie)
        for row in streams {
            let links = PlatformMedia.videoURLs(row)
            if links.isEmpty { continue }
            let rate = Int(row.firstText("videoBitrate","video_bitrate","bitrate")) ?? 0
            post.videos.append(Resource(kind: .video, urls: links, preview: post.cover, w: row.num("width"),
                                        h: row.num("height"), rate: rate, fps: row.frames ?? movie.frames, codec: row.encoding))
        }
        let original = movie.obj("consumer").firstText("originVideoKey","origin_video_key")
        if post.videos.isEmpty, !streams.contains(where: \.protectedMedia),
           !movie.obj("media").obj("stream").protectedMedia, !movie.obj("stream").protectedMedia,
           original.utf8.count <= 1024, !original.one(#"^([a-zA-Z0-9_./~-]+)$"#).isEmpty,
           !original.contains(".."), !original.hasPrefix("/"),
           let url = ("https://sns-video-bd.xhscdn.com/" + original).address {
            post.videos = [Resource(kind: .video, urls: [url], preview: post.cover)]
        }
        post.videos = PlatformMedia.unique(post.videos)
        return post
    }

    static func douyin(_ page: Page) -> Post? {
        var root = state(page.body, "_ROUTER_DATA")
        if root.isEmpty, let encoded = page.body.one(#"(?si)id=["']RENDER_DATA["'][^>]*>(.*?)</script>"#).removingPercentEncoding {
            root = PageJSON.decode(encoded) as? Object ?? [:]
        }
        if root.isEmpty { root = state(page.body, "__INITIAL_STATE__") }
        if root.isEmpty && page.mime.contains("json") { root = page.json }
        let expected = page.url.absoluteString.one(#"(?:/(?:video|note|slides)/|modal_id=)(\d{12,22})"#)
        guard let item = find(root, check: { row in
            let id = row.firstText("aweme_id","awemeId")
            guard expected.isEmpty || id == expected || id.isEmpty else { return false }
            if !id.isEmpty, row["desc"] != nil || row["title"] != nil { return true }
            return (!id.isEmpty || row["desc"] != nil) && (row["video"] != nil || row["images"] != nil ||
                row["imagePostInfo"] != nil || row["image_post_info"] != nil)
        }) else { return nil }
        let desc = item.firstText("desc","description","caption")
        let title = item.firstText("title","item_title","itemTitle")
        let user = item.obj("author")
        var post = Post(source: page.url, site: .douyin, title: title,
                        author: user.firstText("nickname","nickName"), text: desc)
        post.avatar = PlatformMedia.images(user.firstObject("avatar_thumb","avatarThumb","avatar_medium","avatarMedium")).first
        var photos = item.rows("images")
        let gallery = item.firstObject("image_post_info","imagePostInfo")
        if photos.isEmpty { photos = gallery.rows("images") }
        for photo in photos {
            if Task.isCancelled { return nil }
            let original = photo.firstObject("origin_image","originImage","display_image","displayImage")
            var candidates = PlatformMedia.images(original) + PlatformMedia.images(photo)
            candidates += PlatformMedia.images(photo.firstObject("download_url_list","downloadUrlList"))
            candidates += photo.urls("download_url_list") + photo.urls("downloadUrlList")
            let links = PlatformMedia.links(candidates, as: .image)
            guard !links.isEmpty else { continue }
            let preview = PlatformMedia.images(photo.obj("thumbnail")).first
            var image = Resource(kind: .image, urls: links, preview: preview,
                                 w: photo.num("width") > 0 ? photo.num("width") : original.num("width"),
                                 h: photo.num("height") > 0 ? photo.num("height") : original.num("height"))
            let motion = photo.firstObject("video","live_photo","livePhoto")
            if !item.protectedMedia && !photo.protectedMedia && !motion.isEmpty {
                PlatformMedia.attachMotion(PlatformMedia.streams(motion), to: &image)
            }
            post.images.append(image)
        }
        post.images = PlatformMedia.unique(post.images)
        let movie = item.obj("video")
        let cover = PlatformMedia.images(movie.firstObject("origin_cover","originCover","cover","dynamic_cover","dynamicCover")).first
        if post.images.isEmpty, let cover { post.images = [Resource(kind: .image, urls: [cover], tag: "封面")] }
        guard !item.protectedMedia, !movie.protectedMedia else { return post }
        var seen = Set<URL>()
        let streams = Array(movie.firstRows("bit_rate","bitRate").prefix(WebLimits.alternatives)) + [movie]
        for stream in streams where !stream.protectedMedia {
            let address = stream.firstObject("play_addr","playAddr","play_addr_h264","playAddrH264","play_addr_265","playAddr265")
            let urls = PlatformMedia.videoURLs(address.isEmpty ? stream : address)
            guard let link = urls.first, seen.insert(link).inserted else { continue }
            SizeHeader.record(link, metadata: stream)
            let size = address.num("width") > 0 ? address : stream.num("width") > 0 ? stream : movie
            let rate = Int(stream.firstText("bit_rate","bitRate","bitrate")) ?? 0
            post.videos.append(Resource(kind: .video, urls: urls, preview: cover ?? post.cover,
                                        w: size.num("width"), h: size.num("height"), rate: rate,
                                        fps: stream.frames ?? address.frames ?? movie.frames, codec: stream.encoding,
                                        tag: stream.firstText("gear_name","gearName")))
        }
        post.videos = PlatformMedia.unique(post.videos)
        return post
    }
    static func weiboPage(_ page: Page) -> Post? {
        let id = page.url.lastPathComponent
        for marker in ["$render_data","__INITIAL_STATE__","__NEXT_DATA__"] {
            guard let root = PageJSON.state(page.body, marker: marker, array: true) else { continue }
            if let status = find(root, check: { row in
                let identity = row.firstText("idstr","id","mid")
                if !identity.isEmpty, !id.isEmpty, identity != id, row.str("bid") != id { return false }
                let media = ["pics","pic_infos","mix_media_info","page_info"].contains { row[$0] != nil }
                return (media || row["text"] != nil || row["text_raw"] != nil) &&
                    (row["user"] != nil || !identity.isEmpty || row["text"] != nil)
            }), let post = weibo(status, url: page.url) { return post }
        }
        if page.mime.contains("json") {
            let root = page.json
            if let post = weibo(root.obj("data").isEmpty ? root : root.obj("data"), url: page.url) { return post }
        }
        // Some share pages only expose an escaped `pics` array.
        let body = page.body.replacingOccurrences(of:"\\\"",with:"\"").replacingOccurrences(of:"\\/",with:"/")
        guard let photos = PageJSON.state(body, marker: "\"pics\"", array: true) as? [Any] else { return nil }
        let pics = photos.prefix(WebLimits.media).compactMap { $0 as? Object }.filter {
            $0.str("url").address?.host?.lowercased().hasSuffix(".sinaimg.cn") == true
        }
        guard !pics.isEmpty, let media = weibo(["pics":pics], url: page.url) else { return nil }
        var post = generic(page, site: .weibo)
        post.images = media.images
        return post
    }

    static func weibo(_ data: Object, url: URL) -> Post? {
        guard !data.isEmpty else { return nil }
        let longText = data.firstObject("longText","long_text")
        var body = longText.firstText("longTextContent","long_text_content")
        if body.isEmpty { body = data.firstText("longTextContent","long_text_content","text_raw","text") }
        let author = data.obj("user")
        var post = Post(source: url, site: .weibo, title: data.obj("title").str("text"),
                        author: author.firstText("screen_name","name"))
        post.replaceCaption(PageText.article(body))
        post.avatar = author.firstText("profile_image_url","avatar_large").address
        func addPhoto(_ pic: Object) {
            guard post.images.count < WebLimits.media else { return }
            let source = pic.firstText("url","pic_url").address
            var links = ["original","largest","large","bmiddle"].compactMap { pic.obj($0).str("url").address }
            if let source {
                if source.host?.lowercased().hasSuffix(".sinaimg.cn") == true,
                   let full = source.absoluteString.replacingOccurrences(of:#"/(?:cmw|wap|mw)[0-9]+/"#,with:"/large/",options:.regularExpression).address {
                    links.append(full)
                }
                links.append(source)
            }
            let candidates = PlatformMedia.links(links, as: .image)
            guard !candidates.isEmpty else { return }
            let large = pic.firstObject("original","largest","large")
            let size = large.obj("geo").isEmpty ? large : large.obj("geo")
            post.images.append(Resource(kind:.image,urls:candidates,preview:source,w:size.num("width"),h:size.num("height")))
        }
        func addMovie(_ info: Object, group: String) {
            guard !data.protectedMedia, !info.protectedMedia, !info.isEmpty else { return }
            let media = info.obj("media_info").isEmpty ? info : info.obj("media_info")
            guard !media.protectedMedia else { return }
            let poster = info.obj("page_pic").str("url").address ?? info.firstText("page_pic","cover_image","cover").address
            var seen = Set<URL>()
            func insert(_ links: [URL], _ row: Object, _ label: String = "") {
                guard post.videos.count < WebLimits.media, let first = links.first, seen.insert(first).inserted else { return }
                let size = row.num("width") > 0 ? row : media
                post.videos.append(Resource(kind: .video, urls: links, preview: poster, w: size.num("width"), h: size.num("height"),
                    rate: row.num("bitrate"), fps: row.frames ?? media.frames, codec: row.encoding, tag: label, videoGroup: group))
            }
            for entry in media.rows("playback_list").prefix(WebLimits.alternatives) where !entry.protectedMedia {
                let row = entry.obj("play_info").isEmpty ? entry : entry.obj("play_info")
                insert(PlatformMedia.videoURLs(row), row, row.firstText("quality_desc","quality"))
            }
            for key in ["mp4_2160p_mp4","mp4_1440p_mp4","mp4_1080p_mp4","mp4_720p_mp4","mp4_hd_url","stream_url_hd","stream_url","mp4_sd_url"] {
                guard let link = media.str(key).address else { continue }
                let label = key.one(#"(\d{3,4}p)"#)
                insert(PlatformMedia.links([link], as: .video), media, label.isEmpty ? (key.contains("hd") ? "高清" : "标清") : label)
            }
            if !seen.isEmpty, let poster, WebLink.accepts(poster, as: .image), post.images.isEmpty {
                post.images.append(Resource(kind:.image,urls:[poster],tag:"封面"))
            }
        }
        let map = data.obj("pic_infos")
        let ids = (data["pic_ids"] as? [String]) ?? map.keys.prefix(WebLimits.media).sorted()
        for id in ids.prefix(WebLimits.media) where !Task.isCancelled { addPhoto(map.obj(id)) }
        for photo in data.rows("pics") where !Task.isCancelled { addPhoto(photo) }
        let mixed = data.obj("mix_media_info").rows("items")
        for (offset, item) in mixed.enumerated() {
            if Task.isCancelled { return nil }
            let row = item.obj("data").isEmpty ? item : item.obj("data")
            switch item.str("type").lowercased() {
            case "pic","image","photo": addPhoto(row)
            case "video" where !item.protectedMedia: addMovie(row, group: "mix-\(offset)")
            default: break
            }
        }
        addMovie(data.obj("page_info"), group: "page")
        post.images = PlatformMedia.unique(post.images)
        post.videos = PlatformMedia.unique(post.videos)
        return post.hasCaption || !post.images.isEmpty || !post.videos.isEmpty ? post : nil
    }
    static func biliDynamic(_ root: Object, url: URL) -> Post? {
        let id = url.lastPathComponent
        guard let item = find(root, check: { row in
            let value = row.firstText("id_str","id")
            return !row.obj("modules").obj("module_dynamic").isEmpty && (value.isEmpty || value == id)
        }) else { return nil }
        let modules = item.obj("modules"), author = modules.obj("module_author")
        let content = modules.obj("module_dynamic")
        let major = content.obj("major")
        let archive = major.obj("archive")
        var post = Post(source: url, site: .bili, title: archive.str("title"), author: author.str("name"),
                        text: content.obj("desc").str("text"))
        post.avatar = author.str("face").address
        for photo in major.obj("draw").rows("items") where !Task.isCancelled {
            let urls = PlatformMedia.images(photo)
            if !urls.isEmpty { post.images.append(Resource(kind:.image,urls:urls,w:photo.num("width"),h:photo.num("height"))) }
        }
        if let cover = archive.str("cover").address { post.images.append(Resource(kind:.image,urls:[cover],tag:"封面")) }
        if post.text.isEmpty { post.text = archive.str("desc") }
        post.images = PlatformMedia.unique(post.images)
        return post.hasCaption || !post.images.isEmpty ? post : nil
    }
    private static func biliPart(_ info: Object, url: URL) -> (number: Int, page: Object)? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let selected = query?.first { $0.name == "p" }
        let number = selected == nil ? "1" : selected?.value ?? ""
        guard number.utf8.allSatisfy({ (48...57).contains($0) }), let part = Int(number), part > 0 else { return nil }
        let pages = info.rows("pages")
        guard !pages.isEmpty else { return part == 1 ? (part, [:]) : nil }
        if pages.contains(where: { $0.num("page") > 0 }) {
            return pages.first { $0.num("page") == part }.map { (part, $0) }
        }
        guard pages.indices.contains(part - 1) else { return nil }
        return (part, pages[part - 1])
    }

    static func bilibili(_ page:Page) async throws -> Post {
        let web=state(page.body,"__INITIAL_STATE__")
        var video=web.obj("videoData")
        let pathID=page.url.path.one(#"(?i)(BV[a-zA-Z0-9]{10})"#)
        let queryID=URLComponents(url:page.url,resolvingAgainstBaseURL:false)?.queryItems?
            .first(where:{$0.name=="bvid"})?.value?.one(#"(?i)^(BV[a-zA-Z0-9]{10})$"#) ?? ""
        let number=pathID.isEmpty ? queryID : pathID
        let av=page.url.path.one(#"(?i)/av(\d+)"#)
        let query=number.isEmpty ? "aid="+av : "bvid="+number
        guard !number.isEmpty || !av.isEmpty else {
            if let dynamic = biliDynamic(web, url: page.url) { return dynamic }
            if let dynamic = biliDynamic(state(page.body, "__INITIAL_SSR_STATE__"), url: page.url) { return dynamic }
            return generic(page,site:.bili)
        }
        if video.isEmpty,let addr=("https://api.bilibili.com/x/web-interface/view?"+query).address {
            video=try await fetch(addr,site:.bili).json.obj("data")
        }
        guard let (part, current) = biliPart(video, url: page.url) else { throw Problem("无法解析此链接。") }
        let cid = (current.isEmpty && part == 1 ? video : current).str("cid")
        var play=state(page.body,"__playinfo__").obj("data")
        guard !video.protectedMedia, !current.protectedMedia, !play.protectedMedia, !play.obj("dash").protectedMedia else {
            throw Problem("该视频受 DRM 保护，无法导出。")
        }
        let embeddedCID = play.str("cid").isEmpty ? video.str("cid") : play.str("cid")
        if part > 1 && (cid.isEmpty || embeddedCID.isEmpty) ||
            (!cid.isEmpty && !embeddedCID.isEmpty && cid != embeddedCID) { play = [:] }
        let loggedIn=HTTPCookieStorage.shared.cookies?.contains(where:{$0.name=="SESSDATA" && $0.domain.hasSuffix("bilibili.com")})==true
        let noTracks=play.obj("dash").rows("video").isEmpty && play.rows("durl").isEmpty
        if !cid.one(#"^([0-9]{1,24})$"#).isEmpty && (loggedIn || noTracks) {
            for fn in [4048,0] {
                try Task.checkCancellation()
                let addr="https://api.bilibili.com/x/player/playurl?\(query)&cid=\(cid)&qn=127&fnval=\(fn)&platform=html5&fourk=1"
                if let u=addr.address,let reply=try? await fetch(u,site:.bili){
                    let alt=reply.json.obj("data")
                    guard !alt.protectedMedia, !alt.obj("dash").protectedMedia else {
                        throw Problem("该视频受 DRM 保护，无法导出。")
                    }
                    if !alt.str("cid").isEmpty && alt.str("cid") != cid { continue }
                    if !alt.obj("dash").rows("video").isEmpty || (noTracks && !alt.rows("durl").isEmpty) {play=alt;break}
                    if !noTracks {break}
                }
            }
        }
        try Task.checkCancellation()
        return biliPost(url:page.url,info:video,play:play)
    }
    static func biliPost(url:URL,info:Object,play:Object)->Post {
        var p=Post(source:url,site:.bili,title:info.str("title"),author:info.obj("owner").str("name"),text:info.str("desc"))
        p.avatar=info.obj("owner").str("face").address
        guard let (_, current) = biliPart(info, url: url) else {
            return Post(source:url,site:.bili,title:"",warning:tr("无法解析此链接。"))
        }
        let partTitle = current.str("part")
        if info.rows("pages").count > 1, !partTitle.isEmpty, partTitle != p.title {
            p.title = [p.title, partTitle].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let covers = [current.firstText("first_frame","firstFrame").address, info.str("pic").address].compactMap { $0 }
        let links = PlatformMedia.links(covers, as: .image)
        let cover = links.first
        if !links.isEmpty { p.images = [Resource(kind:.image,urls:links,tag:"封面")] }
        let dash=play.obj("dash")
        guard !info.protectedMedia, !current.protectedMedia, !play.protectedMedia, !dash.protectedMedia else {
            p.warning = tr("该视频受 DRM 保护，无法导出。")
            return p
        }
        func sound(_ row: Object) -> [URL] {
            guard !row.protectedMedia else { return [] }
            let main = ["baseUrl","base_url","url"].compactMap { row.str($0).address }
            let urls = main + row.urls("backupUrl") + row.urls("backup_url")
            var known = Set<URL>()
            let result = urls.filter { url in
                let suffix = WebLink.suffix(url)
                return (WebLink.accepts(url, as: .video) || ["aac","flac","m4a","mp3"].contains(suffix)) &&
                    WebLink.stream(url) == nil && known.insert(url).inserted
            }
            SizeHeader.record(result.first, metadata: row)
            return Array(result.prefix(32))
        }
        let audios = dash.rows("audio").prefix(WebLimits.alternatives).filter {
            !$0.protectedMedia && ($0.str("codecs").isEmpty || $0.str("codecs").hasPrefix("mp4a"))
        }.sorted { $0.num("bandwidth") > $1.num("bandwidth") }
        let audio = audios.lazy.map(sound).first(where: { !$0.isEmpty }) ?? []
        var sounds:[SoundTrack]=[]
        if !audio.isEmpty {sounds.append(SoundTrack(title:"AAC",urls:audio))}
        let flac=dash.obj("flac").obj("audio")
        for row in ([flac]+dash.obj("dolby").rows("audio")+dash.rows("audio")).prefix(WebLimits.alternatives) {
            let id=row.num("id"), codec=row.str("codecs").lowercased()
            let name=id==30251 || codec.contains("flac") ? "Hi-Res · FLAC" : id==30250 || codec.contains("ec-3") ? "杜比全景声":""
            guard !name.isEmpty,!sounds.contains(where:{$0.title==name}) else{continue}
            let urls = sound(row)
            if !urls.isEmpty { sounds.append(SoundTrack(title:name,urls:urls)) }
        }
        var seen=Set<String>()
        for v in dash.rows("video").prefix(WebLimits.alternatives).sorted(by:{$0.num("bandwidth")>$1.num("bandwidth")}) {
            let codec=v.str("codecs")
            guard !v.protectedMedia,codec.isEmpty || ["avc","hev","hvc","dvhe","dvh1","av01"].contains(where:{codec.hasPrefix($0)}) else{continue}
            let urls=PlatformMedia.videoURLs(v)
            let tag=v.num("id")==126 || codec.hasPrefix("dv") ? "杜比视界" : v.num("id")==125 ? "HDR" : ""
            guard !urls.isEmpty, seen.insert("\(v.num("width"))x\(v.num("height"))\(tag)|\(v.frames ?? 0)|\(v.encoding ?? "")").inserted else{continue}
            p.videos.append(Resource(kind:.video,urls:urls,audio:sounds.first?.urls ?? [],sounds:sounds,preview:cover,w:v.num("width"),h:v.num("height"),rate:v.num("bandwidth"),fps:v.frames,codec:v.encoding,tag:tag))
        }
        if play.rows("durl").count==1, let v=play.rows("durl").first {
            let size = current.obj("dimension").isEmpty ? info.obj("dimension") : current.obj("dimension")
            let urls = PlatformMedia.videoURLs(v)
            if !urls.isEmpty {
                p.videos.append(Resource(kind:.video,urls:urls,preview:cover,w:size.num("width"),h:size.num("height"),fps:v.frames ?? play.frames,tag:"MP4"))
            }
        }
        return p
    }
    static func generic(_ page:Page,site:Site)->Post {
        if site == .web { return ExpandedWeb.extract(page, site: site) }
        var tags=[String:[String]]()
        for tag in page.body.hits(#"(?is)(<meta\b[^>]*>)"#){
            let key=tag.one(#"(?i)(?:property|name)\s*=\s*["']([^"']+)["']"#).lowercased()
            let value=tag.one(#"(?i)content\s*=\s*"([^"]*)""#)
            let s=(value.isEmpty ? tag.one(#"(?i)content\s*=\s*'([^']*)'"#) : value).cleaned
            if !s.isEmpty {tags[key,default:[]].append(s)}
        }
        let title=tags["og:title"]?.first ?? tags["twitter:title"]?.first ?? page.body.one(#"(?si)<title[^>]*>(.*?)</title>"#).cleaned
        let body = tags["og:description"]?.first ?? tags["twitter:description"]?.first ?? tags["description"]?.first ?? ""
        let author = tags["author"]?.first ?? tags["twitter:creator"]?.first ?? ""
        var p=Post(source:page.url,site:site,title:title,author:author,text:body)
        func target(_ s:String)->URL? { WebLink.target(s,at:page.url) }
        var seen=Set<URL>()
        let imageTags = ["og:image","og:image:secure_url","og:image:url","twitter:image","twitter:image:src"]
        for s in imageTags.flatMap({ tags[$0] ?? [] }).prefix(WebLimits.media) {
            if let u=target(s),WebLink.accepts(u, as: .image),seen.insert(u).inserted {p.images.append(Resource(kind:.image,urls:[u]))}
        }
        let src=page.body.hits(#"(?i)<(?:video|source)\b[^>]*?\bsrc=["']([^"']+)["']"#)
        let videoTags = ["og:video:secure_url","og:video","og:video:url","twitter:player:stream"]
        let urls = videoTags.flatMap { tags[$0] ?? [] } + src
        let size: Object = ["width":tags["og:video:width"]?.first ?? "", "height":tags["og:video:height"]?.first ?? "",
                            "fps":tags["og:video:fps"]?.first ?? ""]
        for raw in urls.prefix(WebLimits.alternatives) {
            guard let link = target(raw), WebLink.accepts(link, as: .video), WebLink.stream(link) == nil,
                  seen.insert(link).inserted,
                  WebLink.mediaKind(link) == .video || tags["og:video:type"]?.first == "video/mp4" ||
                    tags["twitter:player:stream:content_type"]?.first == "video/mp4" else { continue }
            let suffix = WebLink.suffix(link)
            p.videos.append(Resource(kind:.video, urls:[link], preview:p.cover, w:size.num("width"), h:size.num("height"),
                                     fps:size.frames, tag:WebLink.movies.contains(suffix) ? suffix.uppercased() : "MP4"))
        }
        return p
    }
}
