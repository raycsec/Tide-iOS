import Foundation

extension Dictionary where Key==String, Value==Any {
    var frames:Double? {
        for k in ["fps","frameRate","frame_rate","videoFps","video_fps","avg_frame_rate","frameRateNum"] {
            let parts=str(k).split(separator:"/")
            guard let first=parts.first,let n=Double(first) else{continue}
            let divisor=parts.count==2 ? (Double(parts[1]) ?? 0):1
            guard divisor>0 else{continue}
            let f=n/divisor
            if f.isFinite,f>0,f<=1000 {return f}
        }
        return nil
    }
    var encoding:String? {
        let raw=[str("codecs"),str("codec"),str("videoCodec"),str("mimeType"),str("vcodec")].joined(separator:" ").lowercased()
        if raw.contains("av01") || raw.contains("av1"){return "AV1"}
        if raw.contains("hev") || raw.contains("hvc") || raw.contains("265") || raw.contains("dvh") {return "HEVC"}
        if raw.contains("avc") || raw.contains("264"){return "H.264"}
        if raw.contains("vp9") || raw.contains("vp09"){return "VP9"}
        return nil
    }
}
enum YouTubeSource {
    static func canonical(_ u:URL)->URL? {
        guard Site.detect(u) == .youtube else{return nil}
        let path=u.pathComponents.filter{$0 != "/"}
        var id=URLComponents(url:u,resolvingAgainstBaseURL:false)?.queryItems?.first{$0.name=="v"}?.value
        if u.host?.lowercased()=="youtu.be" {id=path.first}
        else if path.count>=2,["shorts","embed","live","v"].contains(path[0]) {id=path[1]}
        guard let id=id,id.range(of:#"^[a-zA-Z0-9_-]{11}$"#,options:.regularExpression) != nil else{return nil}
        return URL(string:"https://www.youtube.com/watch?v="+id)
    }
    static func resolve(_ u:URL) async throws -> Post {
        guard let link=canonical(u) else{throw Problem("请分享单条 YouTube 视频或 Shorts 链接。")}
        return try extract(await Resolver.fetch(link,site:.youtube))
    }
    static func extract(_ page:Resolver.Page)throws->Post {
        var data=Resolver.state(page.body,"ytInitialPlayerResponse =")
        if data.isEmpty {data=Resolver.state(page.body,"ytInitialPlayerResponse")}
        let status=data.obj("playabilityStatus").str("status")
        if !status.isEmpty && status != "OK" {
            let info=data.obj("videoDetails")
            let reason=tr("这个视频需要登录或受限，请在 YouTube 查看。")
            return Post(source:page.url,site:.youtube,title:info.str("title").isEmpty ? "YouTube":info.str("title"),author:info.str("author"),warning:reason)
        }
        let meta=data.obj("videoDetails")
        let streams=data.obj("streamingData")
        var p=Resolver.generic(page,site:.youtube)
        if !meta.str("title").isEmpty {p.title=meta.str("title")}
        p.author=meta.str("author")
        if !meta.str("shortDescription").isEmpty {p.text=meta.str("shortDescription")}
        if let thumb=meta.obj("thumbnail").rows("thumbnails").last,let url=thumb.str("url").address {
            p.images=[Resource(kind:.image,urls:[url],w:thumb.num("width"),h:thumb.num("height"),tag:"封面")]
        }
        func direct(_ f:Object)->URL? {
            guard f["signatureCipher"]==nil, f["cipher"]==nil, f["drmFamilies"]==nil,
                  f["licenseInfos"]==nil,let u=f.str("url").address,let host=u.host?.lowercased(),
                  host.hasSuffix(".googlevideo.com") || host.hasSuffix(".youtube.com") else{return nil}
            SizeHeader.record(u,metadata:f)
            return u
        }
        let split=streams.rows("adaptiveFormats")
        let sound=split.filter{$0.str("mimeType").hasPrefix("audio/mp4") && direct($0) != nil}
            .max{$0.num("bitrate")<$1.num("bitrate")}.flatMap(direct)
        var seen=Set<URL>()
        p.videos=[]
        if streams["licenseInfos"]==nil {
            for (list,needsAudio) in [(streams.rows("formats"),false),(split,true)] {
                for f in list {
                    guard f.str("mimeType").hasPrefix("video/mp4"),let u=direct(f),seen.insert(u).inserted else{continue}
                    if needsAudio && sound==nil {continue}
                    let audio=needsAudio ? [sound].compactMap{$0}:[]
                    p.videos.append(Resource(kind:.video,urls:[u],audio:audio,preview:p.cover,
                        w:f.num("width"),h:f.num("height"),rate:f.num("bitrate"),fps:f.frames,codec:f.encoding))
                }
            }
        }
        if p.videos.isEmpty {p.warning=tr("此页面没有可直接保存的 MP4。可在 YouTube Studio 下载自己上传的视频。")}
        guard !p.videos.isEmpty || !p.images.isEmpty || !p.text.isEmpty else{throw Problem(p.warning ?? tr("没有可下载的媒体。"))}
        return p
    }
}
enum ExpandedWeb {
    static func extract(_ page:Resolver.Page,site:Site)->Post {
        var post=Resolver.generic(page,site:site)
        let body=page.body
        var seen=Set((post.images+post.videos).flatMap(\.urls))
        func target(_ value:String)->URL? {
            guard !value.isEmpty else{return nil}
            return URL(string:value.cleaned,relativeTo:page.url)?.absoluteURL.absoluteString.address
        }
        func add(_ raw:String,meta:Object=[:],kind:Kind?=nil) {
            guard let u=target(raw),seen.insert(u).inserted else{return}
            let ext=u.pathExtension.lowercased()
            let image=["png","jpg","jpeg","webp","avif","heic","gif"].contains(ext)
            let video=["mp4","m4v","mov"].contains(ext)
            if (image || kind == .image) && post.images.count<80 {
                post.images.append(Resource(kind:.image,urls:[u],w:meta.num("width"),h:meta.num("height")))
            } else if (video || kind == .video) && !["m3u8","mpd"].contains(ext) && post.videos.count<32 {
                post.videos.append(Resource(kind:.video,urls:[u],preview:post.cover,w:meta.num("width"),h:meta.num("height"),rate:meta.num("bitrate"),fps:meta.frames,codec:meta.encoding))
            }
        }
        func schema(_ input:Any,depth:Int) {
            guard depth<10 else{return}
            if let record=input as? Object {
                let type=record.str("@type").lowercased()
                if type=="videoobject" || type=="imageobject" {
                    if post.title.isEmpty {post.title=record.str("name")}
                    if post.text.isEmpty {post.text=record.str("description")}
                    add(record.str("thumbnailUrl"),kind:.image)
                    add(record.str("contentUrl"),meta:record,kind:type=="videoobject" ? .video:.image)
                }
                for key in ["@graph","mainEntity","associatedMedia","image","video","itemListElement","item"] {
                    if let x=record[key] {schema(x,depth:depth+1)}
                }
            } else if let list=input as? [Any] {
                for x in list.prefix(80){schema(x,depth:depth+1)}
            }
        }
        for json in body.hits(#"(?is)<script[^>]+type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#).prefix(12) {
            if let x=try? JSONSerialization.jsonObject(with:Data(json.utf8)){schema(x,depth:0)}
        }
        for link in body.hits(#"(?is)<a\s[^>]*?href\s*=\s*["']([^"']+)["'][^>]*>"#).prefix(250) {add(link)}
        for img in body.hits(#"(?is)(<img\s[^>]*>)"#).prefix(80) {
            let candidates=img.one(#"(?i)\bsrcset\s*=\s*["']([^"']+)["']"#).split(separator:",")
                .map{$0.split(whereSeparator:\.isWhitespace)}
            if let best=candidates.max(by:{width($0)<width($1)})?.first {add(String(best));continue}
            let w=Int(img.one(#"(?i)\bwidth=["']?(\d+)"#)) ?? 0
            let h=Int(img.one(#"(?i)\bheight=["']?(\d+)"#)) ?? 0
            if w>=480 || h>=480 || img.contains("data-original") {
                add(img.one(#"(?i)(?:data-original|data-src|src)\s*=\s*["']([^"']+)["']"#),meta:["width":w,"height":h])
            }
        }
        return post
    }
    private static func width(_ src:[Substring])->Double {
        guard src.count>1 else{return 0}
        return Double(src[1].dropLast()) ?? 0
    }
}
