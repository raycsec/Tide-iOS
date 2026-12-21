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
    var caption:String {(!text.isEmpty && text.hasPrefix(title)) ? text : [title,text].filter{!$0.isEmpty}.joined(separator:"\n\n")}
    var cover:URL? {images.first?.thumb ?? videos.first?.thumb}
    var summary:String { [images.isEmpty ? "" : fmt("%ld 张图片",images.count),videos.isEmpty ? "" : clipGroups.count>1 ? fmt("%ld 段视频",clipGroups.count):tr("视频"),text.isEmpty ? "" : tr("文案")].filter{!$0.isEmpty}.joined(separator:" · ") }
}
extension String {
    func hits(_ regex:String,group:Int=1)->[String] {
        guard let r=try? NSRegularExpression(pattern:regex) else{return []}
        return r.matches(in:self,range:NSRange(startIndex...,in:self)).compactMap {
            guard group<$0.numberOfRanges,let i=Range($0.range(at:group),in:self) else{return nil}
            return String(self[i])
        }
    }
    func one(_ regex:String)->String {hits(regex).first ?? ""}
    var cleaned:String {
        replacingOccurrences(of:"&amp;",with:"&").replacingOccurrences(of:"&quot;",with:"\"")
        .replacingOccurrences(of:"&#39;",with:"'").replacingOccurrences(of:"&lt;",with:"<").replacingOccurrences(of:"&gt;",with:">")
        .trimmingCharacters(in:.whitespacesAndNewlines)
    }
    var address:URL? {
        var s=cleaned
        if s.hasPrefix("//"){s="https:"+s}
        if s.hasPrefix("http://"){s="https://"+s.dropFirst(7)}
        guard let u=URL(string:s), u.scheme?.lowercased()=="https", u.user==nil,u.password==nil,
              let h=u.host?.lowercased(),h.contains("."),!h.hasSuffix(".local"),!h.hasSuffix(".localhost"),
              h.range(of:#"^[\d.]+$"#,options:.regularExpression)==nil, !h.contains(":") else{return nil}
        return u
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
    func rows(_ k:String)->[Object] {self[k] as? [Object] ?? []}
    func urls(_ k:String="url_list")->[URL] {(self[k] as? [String] ?? []).compactMap{$0.address}}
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
        let ap=Int64(a.w)*Int64(a.h),bp=Int64(b.w)*Int64(b.h)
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
enum Resolver {
    static let mobile="Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static let desktop="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36"
    static func link(_ text:String)->URL? {
        let input=String(text.prefix(65536)).replacingOccurrences(of:#"(?i)(?<![a-z0-9_./:@-])((?:(?:www|m)\.)?(?:youtube\.com|youtu\.be|xhslink\.(?:com|cn)|xiaohongshu\.com|rednote\.com|bilibili\.com|b23\.tv|douyin\.com|v\.douyin\.com|weibo\.com)/)"#,with:"https://$1",options:.regularExpression)
        let links=input.hits(#"(?i)(https?://[a-z0-9._~-]+(?::\d+)?(?:[/?][a-z0-9_./?%&=+#~:@!$*'(),;\[\]\p{L}\p{M}-]*)?)"#)
            .compactMap{$0.trimmingCharacters(in:CharacterSet(charactersIn:".!')")).address}
        return links.first{Site.detect($0) != .web} ?? links.first
    }
    static func request(_ u:URL,site:Site)->URLRequest {
        var r=URLRequest(url:u,timeoutInterval:20)
        if site == .web {r.httpShouldHandleCookies=false}
        r.setValue((site == .bili || site == .youtube) ? desktop:mobile,forHTTPHeaderField:"User-Agent")
        if site == .red,let host=u.host?.lowercased(),host=="rednote.com" || host.hasSuffix(".rednote.com"){
            r.setValue("https://www.rednote.com/",forHTTPHeaderField:"Referer")
        } else if let ref=site.ref {r.setValue(ref,forHTTPHeaderField:"Referer")}
        return r
    }
    struct Page {
        var url:URL
        var body:String
        var mime:String=""
        var json:Object {(try? JSONSerialization.jsonObject(with:Data(body.utf8))) as? Object ?? [:]}
    }
    static func fetch(_ u:URL,site:Site) async throws -> Page {
        let req=request(u,site:site)
        let trace=PageRequest(req,stage:"resolver."+site.rawValue)
        return try await trace.perform {
            let (stream,response)=try await URLSession.shared.bytes(for:req)
            defer {stream.task.cancel()}
            let final=response.url ?? u
            let status=(response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                await trace.reject(response,from:stream)
                throw Problem(fmt("平台返回 HTTP %ld，请检查链接或稍后重试。",status))
            }
            let mime=response.mimeType ?? ""
            if mime.hasPrefix("video/") || mime.hasPrefix("image/") {
                trace.response(response)
                return Page(url:final,body:"",mime:mime)
            }
            var data=Data()
            for try await byte in stream {
                data.append(byte)
                if data.count>6*1024*1024 {
                    trace.response(response,body:data,reason:"page.limit")
                    throw Problem("页面过大，请分享单条作品的链接。")
                }
            }
            trace.response(response,body:data)
            return Page(url:final,body:String(decoding:data,as:UTF8.self),mime:mime)
        }
    }
    static func resolve(_ u:URL,retries:Int=2,preview:Bool=false,origin:String="manual") async throws -> Post {
        #if MAIN_APP
        let site=Site.detect(u)
        if [.red,.bili,.douyin,.weibo].contains(site){await WebSessions.shared.synchronize(site)}
        #endif
        return try await RequestTrace.resolve(u,from:origin,retries:RetryPolicy.count(retries),preview:preview) {
            var post=try await load(u,preview:preview)
            post.images=post.images.filter{!$0.urls.isEmpty}
            post.videos=post.videos.filter{!$0.urls.isEmpty}
            if post.site != .web {post.videos.sort(by:VideoProfile.higher)}
            guard !post.images.isEmpty || !post.videos.isEmpty || !post.text.isEmpty || post.warning != nil || post.webScan != nil else {throw Problem("页面没有公开的媒体或文案，可能需要登录。")}
            if post.title.isEmpty {post.title=String(post.text.prefix(36))}
            if post.title.isEmpty {post.title=post.site.label+tr("作品")}
            return post
        }
    }
    static func load(_ u:URL,preview:Bool=false) async throws -> Post {
        let site=Site.detect(u)
        let suffix=WebLink.suffix(u)
        if WebLink.movies.contains(suffix) {return Post(source:u,site:site,title:u.lastPathComponent,videos:[Resource(kind:.video,urls:[u],tag:suffix.uppercased())])}
        if WebLink.photos.contains(suffix) {return Post(source:u,site:site,title:u.lastPathComponent,images:[Resource(kind:.image,urls:[u])])}
        if site == .youtube {return try await YouTubeSource.resolve(u)}
        let page:Page
        do {
            if site == .web {page=try await WebNetwork.read(u,limit:WebConcurrency.documentBytes,timeout:15)}
            else {page=try await fetch(u,site:site)}
        }
        catch {
            if site == .bili && u.path.contains("/video/") {return try await bilibili(Page(url:u,body:""))}
            if site == .douyin && (u.path.contains("/video/") || u.path.contains("/note/")) {page=Page(url:u,body:"")}
            else {throw error}
        }
        if site == .web,WebLink.stream(page.url,type:page.mime) != nil {return try await ExpandedWeb.resolve(page)}
        if page.mime.hasPrefix("video/"){return Post(source:u,site:site,title:u.lastPathComponent,videos:[Resource(kind:.video,urls:[page.url])])}
        if page.mime.hasPrefix("image/"){return Post(source:u,site:site,title:u.lastPathComponent,images:[Resource(kind:.image,urls:[page.url])])}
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
    static func state(_ s:String,_ marker:String)->Object {
        guard let rg=s.range(of:marker),let start=s[rg.upperBound...].firstIndex(of:"{") else{return [:]}
        let bytes=Array(s[start...].utf8)
        var depth=0,quote=false,escape=false
        for (i,ch) in bytes.enumerated() {
            if escape {escape=false;continue}
            if quote && ch==92 {escape=true;continue}
            if ch==34 {quote.toggle();continue}
            if quote {continue}
            if ch==123 {depth+=1}
            if ch==125 {
                depth-=1
                if depth==0 {
                    let text=String(decoding:bytes[...i],as:UTF8.self).replacingOccurrences(of:#"(?<=:)\s*(?:undefined|NaN|Infinity)(?=\s*[,}\]])"#,with:"null",options:.regularExpression)
                    return (try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? Object ?? [:]
                }
            }
        }
        return [:]
    }
    static func find(_ input:Any,depth:Int=0,check:(Object)->Bool)->Object? {
        guard depth<17 else{return nil}
        if let d=input as? Object {
            if check(d){return d}
            for v in d.values {if let x=find(v,depth:depth+1,check:check){return x}}
        } else if let a=input as? [Any] {
            for v in a.prefix(60){if let x=find(v,depth:depth+1,check:check){return x}}
        }
        return nil
    }
    static func red(_ page:Page)->Post? {
        let root=state(page.body,"__INITIAL_STATE__")
        let mobile=root.obj("noteData").obj("data").obj("noteData")
        let map=root.obj("note").obj("noteDetailMap")
        let desktop=map.obj(page.url.lastPathComponent).obj("note")
        let n = !mobile.isEmpty ? mobile : !desktop.isEmpty ? desktop : find(root){$0["imageList"] != nil && $0["desc"] != nil} ?? [:]
        guard !n.isEmpty else{return nil}
        var p=Post(source:page.url,site:.red,title:n.str("title"),author:n.obj("user").str("nickname"),text:n.str("desc").replacingOccurrences(of:"[话题]#",with:"#"))
        if p.author.isEmpty {p.author=n.obj("user").str("nickName")}
        p.avatar=n.obj("user").str("avatar").address ?? n.obj("user").str("image").address
        for photo in n.rows("imageList") {
            let raw=["urlOriginal","url","urlDefault","urlPre"].map{photo.str($0)}+photo.rows("infoList").map{$0.str("url")}
            var images=raw.compactMap{$0.address}
            let original=images.first
            var key=photo.str("fileId")
            if key.isEmpty {key=original?.absoluteString.one(#"sns-webpic-[^/]+/[^/]+/[^/]+/([^!?]+)"#) ?? ""}
            var item=Resource(kind:.image,urls:[original].compactMap{$0},w:photo.num("width"),h:photo.num("height"))
            let streams=[photo.obj("stream"),photo.obj("livePhoto").obj("media").obj("stream"),photo.obj("live_photo").obj("media").obj("stream")]
            var options:[Object]=[]
            for bucket in streams {
                for value in bucket.values {options += value as? [Object] ?? []}
            }
            options.sort {$0.num("width")*$0.num("height") > $1.num("width")*$1.num("height")}
            for v in options {
                let candidates=[v.str("masterUrl").address,v.str("master_url").address].compactMap{$0}
                SizeHeader.record(candidates.first,metadata:v)
                if item.motion.isEmpty {item.motionMillis=v.num("duration")}
                item.motion += (candidates+v.urls("backupUrls")+v.urls("backup_urls")).filter{$0.pathExtension != "m3u8"}
            }
            if !item.motion.isEmpty {item.tag=item.motionMillis>0 ? String(format:tr("实况 %.1f 秒"),Double(item.motionMillis)/1000):"实况"}
            if !key.one(#"^([a-zA-Z0-9_./~-]+)$"#).isEmpty && !key.contains("..") {
                item.key=key
                let source=("https://sns-img-bd.xhscdn.com/"+key).address
                item.preview=source ?? original
                if let source {images.insert(source,at:0)}
            }
            var seen=Set<URL>()
            item.urls=Array(images.filter{seen.insert($0).inserted}.prefix(12))
            if !item.urls.isEmpty {p.images.append(item)}
        }
        let video=n.obj("video")
        let groups=video.obj("media").obj("stream").isEmpty ? video.obj("stream"):video.obj("media").obj("stream")
        for list in groups.values {
            for row in list as? [Object] ?? [] {
                let urls=([row.str("masterUrl").address].compactMap{$0}+row.urls("backupUrls")).filter{$0.pathExtension != "m3u8"}
                SizeHeader.record(urls.first,metadata:row)
                if !urls.isEmpty {p.videos.append(Resource(kind:.video,urls:urls,preview:p.cover,w:row.num("width"),h:row.num("height"),rate:row.num("videoBitrate"),fps:row.frames ?? video.frames,codec:row.encoding))}
            }
        }
        let orig=video.obj("consumer").str("originVideoKey")
        if p.videos.isEmpty && !orig.isEmpty, let a=("https://sns-video-bd.xhscdn.com/"+orig).address {
            p.videos=[Resource(kind:.video,urls:[a],preview:p.cover)]
        }
        return p
    }
    static func douyin(_ page:Page)->Post? {
        let body=page.body
        var root=state(body,"_ROUTER_DATA")
        if root.isEmpty,let encoded=body.one(#"(?si)id=["']RENDER_DATA["'][^>]*>(.*?)</script>"#).removingPercentEncoding {
            root=(try? JSONSerialization.jsonObject(with:Data(encoded.utf8))) as? Object ?? [:]
        }
        guard let item=find(root,check:{($0["aweme_id"] != nil || $0["desc"] != nil) && ($0["video"] != nil || $0["images"] != nil)}) else{return nil}
        let desc=item.str("desc")
        var p=Post(source:page.url,site:.douyin,title:String(desc.prefix(36)),author:item.obj("author").str("nickname"),text:desc)
        p.avatar=item.obj("author").obj("avatar_thumb").urls().first ?? item.obj("author").obj("avatar_medium").urls().first
        for pic in item.rows("images") {
            var seen=Set<URL>()
            let urls=(pic.obj("origin_image").urls()+pic.urls()+pic.obj("download_url_list").urls()+pic.urls("download_url_list")).filter{seen.insert($0).inserted}
            if !urls.isEmpty {p.images.append(Resource(kind:.image,urls:urls,preview:pic.obj("thumbnail").urls().first,w:pic.num("width"),h:pic.num("height")))}
        }
        let v=item.obj("video")
        let cover=v.obj("cover").urls().first ?? v.obj("origin_cover").urls().first
        var seen=Set<URL>()
        for stream in v.rows("bit_rate")+[v] {
            let a=stream.obj("play_addr")
            let urls=a.urls().filter{$0.pathExtension != "m3u8"}
            SizeHeader.record(urls.first,metadata:a)
            SizeHeader.record(urls.first,metadata:stream)
            if let url=urls.first,seen.insert(url).inserted {
                p.videos.append(Resource(kind:.video,urls:urls,preview:cover,w:a.num("width")>0 ? a.num("width"):v.num("width"),h:a.num("height")>0 ? a.num("height"):v.num("height"),rate:stream.num("bit_rate"),fps:stream.frames ?? a.frames ?? v.frames,codec:stream.encoding,tag:stream.str("gear_name")))
            }
        }
        if p.images.isEmpty,let c=cover {p.images=[Resource(kind:.image,urls:[c],tag:"封面")]}
        return p
    }
    static func weiboPage(_ page:Page)->Post? {
        let body=page.body.replacingOccurrences(of:"\\\"",with:"\"").replacingOccurrences(of:"\\/",with:"/")
        let matches=body.one(#"(?s)"pics"\s*:\s*(\[.*?\])"#)
        guard let pics=(try? JSONSerialization.jsonObject(with:Data(matches.utf8))) as? [Object] else{return nil}
        var p=generic(page,site:.weibo)
        let list=pics.compactMap{pic->Resource? in
            guard let u=pic.str("url").address,u.host?.hasSuffix(".sinaimg.cn")==true else{return nil}
            let full=u.absoluteString.replacingOccurrences(of:#"/(?:cmw|wap|mw)[0-9]+/"#,with:"/large/",options:.regularExpression).address
            return Resource(kind:.image,urls:[full,u].compactMap{$0},preview:u)
        }
        if list.isEmpty {return nil}
        p.images=list
        return p
    }
    static func weibo(_ d:Object,url:URL)->Post? {
        guard !d.isEmpty else{return nil}
        let text=d.str("text").replacingOccurrences(of:"<[^>]+>",with:"",options:.regularExpression).cleaned
        var p=Post(source:url,site:.weibo,title:String(text.prefix(36)),author:d.obj("user").str("screen_name"),text:text)
        p.avatar=d.obj("user").str("profile_image_url").address ?? d.obj("user").str("avatar_large").address
        for pic in d.rows("pics"){
            let large=pic.obj("large"),size=large.obj("geo")
            let urls=[large.str("url").address,pic.str("url").address].compactMap{$0}
            if !urls.isEmpty {p.images.append(Resource(kind:.image,urls:urls,preview:pic.str("url").address,w:size.num("width"),h:size.num("height")))}
        }
        let info=d.obj("page_info"),media=info.obj("media_info")
        for k in ["mp4_1080p_mp4","mp4_720p_mp4","stream_url_hd","stream_url"] {
            if let u=media.str(k).address,!p.videos.contains(where:{$0.urls.first==u}){
                p.videos.append(Resource(kind:.video,urls:[u],preview:info.obj("page_pic").str("url").address,w:media.num("width"),h:media.num("height"),fps:media.frames,tag:k.contains("1080") ? "1080p":k.contains("720") ? "720p":k.contains("hd") ? "高清":"标清"))
            }
        }
        return p
    }
    static func bilibili(_ page:Page) async throws -> Post {
        let web=state(page.body,"__INITIAL_STATE__")
        var video=web.obj("videoData")
        let number=page.url.absoluteString.one(#"(?i)(BV[a-zA-Z0-9]{10})"#)
        let av=page.url.path.one(#"(?i)/av(\d+)"#)
        let query=number.isEmpty ? "aid="+av : "bvid="+number
        guard !number.isEmpty || !av.isEmpty else{return generic(page,site:.bili)}
        if video.isEmpty,let addr=("https://api.bilibili.com/x/web-interface/view?"+query).address {
            video=try await fetch(addr,site:.bili).json.obj("data")
        }
        let part=max(1,Int(page.url.absoluteString.one(#"[?&]p=(\d+)"#)) ?? 1)
        let pages=video.rows("pages")
        let current=pages.indices.contains(part-1) ? pages[part-1] : video
        let cid=current.str("cid")
        var play=state(page.body,"__playinfo__").obj("data")
        let loggedIn=HTTPCookieStorage.shared.cookies?.contains(where:{$0.name=="SESSDATA" && $0.domain.hasSuffix("bilibili.com")})==true
        let noTracks=play.obj("dash").rows("video").isEmpty && play.rows("durl").isEmpty
        if !cid.isEmpty && (loggedIn || noTracks) {
            for fn in [4048,0] {
                let addr="https://api.bilibili.com/x/player/playurl?\(query)&cid=\(cid)&qn=127&fnval=\(fn)&platform=html5&fourk=1"
                if let u=addr.address,let reply=try? await fetch(u,site:.bili){
                    let alt=reply.json.obj("data")
                    if !alt.obj("dash").rows("video").isEmpty || (noTracks && !alt.rows("durl").isEmpty) {play=alt;break}
                    if !noTracks {break}
                }
            }
        }
        if play.num("is_drm")==1 || play.num("drm_type")>0 {throw Problem("该视频受 DRM 保护，无法导出。")}
        return biliPost(url:page.url,info:video,play:play)
    }
    static func biliPost(url:URL,info:Object,play:Object)->Post {
        var p=Post(source:url,site:.bili,title:info.str("title"),author:info.obj("owner").str("name"),text:info.str("desc"))
        p.avatar=info.obj("owner").str("face").address
        let cover=info.str("pic").address
        if let c=cover {p.images=[Resource(kind:.image,urls:[c],tag:"封面")]}
        func sources(_ item:Object)->[URL] {
            let src=[item.str("baseUrl"),item.str("base_url"),item.str("url")].compactMap{$0.address}
            SizeHeader.record(src.first,metadata:item)
            var seen=Set<URL>()
            return (src+item.urls("backupUrl")+item.urls("backup_url")).filter{seen.insert($0).inserted}
        }
        let dash=play.obj("dash")
        let audios=dash.rows("audio").filter{$0.str("codecs").isEmpty || $0.str("codecs").hasPrefix("mp4a")}
        let audio=audios.max{$0.num("bandwidth")<$1.num("bandwidth")}.map(sources) ?? []
        var sounds:[SoundTrack]=[]
        if !audio.isEmpty {sounds.append(SoundTrack(title:"AAC",urls:audio))}
        let flac=dash.obj("flac").obj("audio")
        for row in [flac]+dash.obj("dolby").rows("audio")+dash.rows("audio") {
            let id=row.num("id"), codec=row.str("codecs").lowercased()
            let name=id==30251 || codec.contains("flac") ? "Hi-Res · FLAC" : id==30250 || codec.contains("ec-3") ? "杜比全景声":""
            guard !name.isEmpty,!sounds.contains(where:{$0.title==name}),!sources(row).isEmpty else{continue}
            sounds.append(SoundTrack(title:name,urls:sources(row)))
        }
        var seen=Set<String>()
        for v in dash.rows("video").sorted(by:{$0.num("bandwidth")>$1.num("bandwidth")}) {
            let codec=v.str("codecs")
            guard v.num("drm_type")==0,codec.isEmpty || ["avc","hev","hvc","dvhe","dvh1","av01"].contains(where:{codec.hasPrefix($0)}) else{continue}
            let urls=sources(v)
            let tag=v.num("id")==126 || codec.hasPrefix("dv") ? "杜比视界" : v.num("id")==125 ? "HDR" : ""
            guard !urls.isEmpty, seen.insert("\(v.num("width"))x\(v.num("height"))\(tag)|\(v.frames ?? 0)|\(v.encoding ?? "")").inserted else{continue}
            p.videos.append(Resource(kind:.video,urls:urls,audio:sounds.first?.urls ?? [],sounds:sounds,preview:cover,w:v.num("width"),h:v.num("height"),rate:v.num("bandwidth"),fps:v.frames,codec:v.encoding,tag:tag))
        }
        if play.rows("durl").count==1,let v=play.rows("durl").first,!sources(v).isEmpty {
            let size=info.obj("dimension")
            p.videos.append(Resource(kind:.video,urls:sources(v),preview:cover,w:size.num("width"),h:size.num("height"),fps:v.frames ?? play.frames,tag:"MP4"))
        }
        return p
    }
    static func generic(_ page:Page,site:Site)->Post {
        var tags=[String:[String]]()
        for tag in page.body.hits(#"(?is)(<meta\b[^>]*>)"#){
            let key=tag.one(#"(?i)(?:property|name)\s*=\s*["']([^"']+)["']"#).lowercased()
            let value=tag.one(#"(?i)content\s*=\s*"([^"]*)""#)
            let s=(value.isEmpty ? tag.one(#"(?i)content\s*=\s*'([^']*)'"#) : value).cleaned
            if !s.isEmpty {tags[key,default:[]].append(s)}
        }
        let title=tags["og:title"]?.first ?? page.body.one(#"(?si)<title[^>]*>(.*?)</title>"#).cleaned
        var p=Post(source:page.url,site:site,title:title,text:tags["og:description"]?.first ?? tags["description"]?.first ?? "")
        func target(_ s:String)->URL? {URL(string:s.cleaned,relativeTo:page.url)?.absoluteURL.absoluteString.address}
        var seen=Set<URL>()
        for s in (tags["og:image"] ?? [])+(tags["twitter:image"] ?? []) {
            if let u=target(s),seen.insert(u).inserted {p.images.append(Resource(kind:.image,urls:[u]))}
        }
        let src=page.body.hits(#"(?i)<(?:video|source)\b[^>]*?\bsrc=["']([^"']+)["']"#)
        let urls=(tags["og:video:secure_url"] ?? [])+(tags["og:video"] ?? [])+(tags["og:video:url"] ?? [])+src
        for a in urls {
            if let u=target(a),seen.insert(u).inserted,["mp4","mov","m4v"].contains(u.pathExtension.lowercased()) || tags["og:video:type"]?.first=="video/mp4" {
                p.videos.append(Resource(kind:.video,urls:[u],preview:p.cover,w:Int(tags["og:video:width"]?.first ?? "") ?? 0,h:Int(tags["og:video:height"]?.first ?? "") ?? 0,fps:tags["og:video:fps"]?.first.flatMap{Object(dictionaryLiteral:("fps",$0)).frames},tag:"MP4"))
            }
        }
        return p
    }
}
