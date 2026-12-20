import Foundation

extension Dictionary where Key==String, Value==Any {
    var frames:Double? {
        func number(_ raw:String)->Double? {
            let text=raw.lowercased().replacingOccurrences(of:"fps",with:"").trimmingCharacters(in:.whitespacesAndNewlines)
            guard let value=Double(text),value.isFinite,value>0 else{return nil}
            return value
        }
        for (n,d) in [("frameRateNum","frameRateDen"),("frameRateNumerator","frameRateDenominator"),("fps_num","fps_den"),("frame_rate_num","frame_rate_den")] {
            if let a=number(str(n)),let b=number(str(d)),a/b>0,(a/b).isFinite{return a/b}
        }
        for k in ["frameRate","frame_rate","avg_frame_rate","avgFrameRate","r_frame_rate","fps","videoFps","video_fps","videoFrameRate"] {
            let parts=str(k).components(separatedBy:"/")
            if parts.count==2,let n=number(parts[0]),let d=number(parts[1]),(n/d).isFinite,n/d>0 {return n/d}
            if parts.count==1,let f=number(parts[0]){return f}
            let spec=obj(k)
            if let n=number(spec.str("numerator")),let d=number(spec.str("denominator")),(n/d).isFinite,n/d>0 {return n/d}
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
