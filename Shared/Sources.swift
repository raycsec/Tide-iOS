import Foundation

extension Dictionary where Key==String, Value==Any {
    var frames:Double? {
        func number(_ raw:String)->Double? {
            let text=raw.lowercased().replacingOccurrences(of:"fps",with:"").trimmingCharacters(in:.whitespacesAndNewlines)
            guard text.utf8.count <= 48,let value=Double(text),value.isFinite,value>0 else{return nil}
            return value
        }
        for (n,d) in [("frameRateNum","frameRateDen"),("frameRateNumerator","frameRateDenominator"),("fps_num","fps_den"),("frame_rate_num","frame_rate_den")] {
            if let a=number(str(n)),let b=number(str(d)),a/b>0,a/b<=2000{return a/b}
        }
        for k in ["frameRate","frame_rate","avg_frame_rate","avgFrameRate","r_frame_rate","fps","videoFps","video_fps","videoFrameRate"] {
            let raw = str(k)
            guard raw.utf8.count <= 100 else { continue }
            let parts=raw.components(separatedBy:"/")
            if parts.count==2,let n=number(parts[0]),let d=number(parts[1]),n/d>0,n/d<=2000 {return n/d}
            if parts.count==1,let f=number(parts[0]),f<=2000{return f}
            let spec=obj(k)
            if let n=number(spec.str("numerator")),let d=number(spec.str("denominator")),n/d>0,n/d<=2000 {return n/d}
        }
        return nil
    }
    var encoding:String? {
        let raw=[str("codecs"),str("codec"),str("videoCodec"),str("video_codec"),str("mimeType"),str("vcodec")].joined(separator:" ").lowercased()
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
    static func resolve(_ u:URL,coalesce:Bool=false) async throws -> Post {
        guard let link=canonical(u) else{throw Problem("请分享单条 YouTube 视频或 Shorts 链接。")}
        return try extract(await Resolver.landing(link,site:.youtube,coalesce:coalesce))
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
        let micro = data.obj("microformat").obj("playerMicroformatRenderer")
        var p=Resolver.generic(page,site:.youtube)
        func text(_ key: String, fallback: String) -> String {
            let value = meta.str(key)
            if !value.isEmpty { return value }
            let item = micro.obj(fallback)
            if !item.str("simpleText").isEmpty { return item.str("simpleText") }
            return item.rows("runs").prefix(2048).map { $0.str("text") }.joined()
        }
        let title = text("title", fallback: "title")
        let description = text("shortDescription", fallback: "description")
        if !title.isEmpty { p.title = title }
        if !description.isEmpty { p.text = description }
        let author = meta.str("author").isEmpty ? micro.str("ownerChannelName") : meta.str("author")
        if !author.isEmpty { p.author = author }
        let thumbs = (meta.obj("thumbnail").rows("thumbnails") + micro.obj("thumbnail").rows("thumbnails"))
            .prefix(WebLimits.alternatives).filter { row in
                guard let url = row.str("url").address else { return false }
                return WebLink.accepts(url, as: .image)
            }.sorted { $0.num("width") * $0.num("height") > $1.num("width") * $1.num("height") }
        if let thumb = thumbs.first {
            let links = PlatformMedia.links(thumbs.compactMap { $0.str("url").address }, as: .image)
            p.images = [Resource(kind:.image,urls:links,w:thumb.num("width"),h:thumb.num("height"),tag:"封面")]
        }
        func direct(_ f:Object)->URL? {
            guard !f.protectedMedia, let u=f.str("url").address, let host=u.host?.lowercased(),
                  (f.str("mimeType").hasPrefix("audio/mp4") || WebLink.accepts(u, as: .video)),
                  WebLink.stream(u) == nil,
                  host.hasSuffix(".googlevideo.com") || host.hasSuffix(".youtube.com") else{return nil}
            SizeHeader.record(u,metadata:f)
            return u
        }
        let split=streams.rows("adaptiveFormats").prefix(WebLimits.alternatives)
        let sound=split.filter{$0.str("mimeType").hasPrefix("audio/mp4") && direct($0) != nil}
            .max{$0.num("bitrate")<$1.num("bitrate")}.flatMap(direct)
        var seen=Set<URL>()
        p.videos=[]
        if !streams.protectedMedia && !data.protectedMedia {
            for (list,needsAudio) in [(streams.rows("formats").prefix(WebLimits.alternatives),false),(split,true)] {
                for f in list {
                    guard f.str("mimeType").hasPrefix("video/mp4"),let u=direct(f),seen.insert(u).inserted else{continue}
                    if needsAudio && sound==nil {continue}
                    let audio=needsAudio ? [sound].compactMap{$0}:[]
                    p.videos.append(Resource(kind:.video,urls:[u],audio:audio,preview:p.cover,
                        w:f.num("width"),h:f.num("height"),rate:f.num("bitrate"),fps:f.frames,codec:f.encoding))
                }
            }
        }
        let hasCaption = p.hasCaption
        if p.videos.isEmpty {p.warning=tr("此页面没有可直接保存的 MP4。可在 YouTube Studio 下载自己上传的视频。")}
        guard !p.videos.isEmpty || !p.images.isEmpty || hasCaption else{throw Problem(p.warning ?? tr("没有可下载的媒体。"))}
        return p
    }
}


/// Parse only a data literal provided by a page. Do not execute a script.
/// A per-document byte cap alone cannot bound the number of tiny JSON nodes.
enum PageJSON {
    static func decode(_ text: String) -> Any? {
        guard text.utf8.count <= WebLimits.metadataBytes else { return nil }
        return parse(Array(text.utf8), embedded: false)
    }

    static func state(_ text: String, marker: String, array: Bool = false) -> Any? {
        guard !marker.isEmpty, let range = text.range(of: marker) else { return nil }
        let tail = text[range.upperBound...].utf8
        guard let start = tail.prefix(1024).firstIndex(where: { $0 == 123 || (array && $0 == 91) })
        else { return nil }
        return parse(Array(tail[start...].prefix(WebLimits.metadataBytes)), embedded: true)
    }

    private static func parse(_ input: [UInt8], embedded: Bool) -> Any? {
        var bytes = input
        var depth = 0, nodes = 0, quoted = false, escaped = false
        var end = bytes.endIndex, closed = false, afterColon = false
        var i = 0
        while i < bytes.count {
            if i & 16383 == 0, Task.isCancelled { return nil }
            let b = bytes[i]
            i += 1
            if quoted {
                if escaped { escaped = false }
                else if b == 92 { escaped = true }
                else if b == 34 { quoted = false }
                continue
            }
            if b == 32 || b == 9 || b == 10 || b == 13 { continue }
            if b == 34 { quoted = true }
            else if b == 123 || b == 91 {
                depth += 1
                nodes += 1
                if depth > 48 || nodes > 65_536 { return nil }
            } else if b == 125 || b == 93 {
                depth -= 1
                if depth < 0 { return nil }
                if depth == 0, embedded { end = i; closed = true; break }
            } else if b == 44 {
                nodes += 1
                if nodes > 262_144 { return nil }
            } else if embedded, afterColon, b == 117 || b == 78 || b == 73 {
                // Convert JS-only sentinels outside strings. A user's text
                // may legitimately contain “:undefined,” or “:NaN,”.
                let word = b == 117 ? "undefined" : b == 78 ? "NaN" : "Infinity"
                let start = i - 1
                if bytes[start...].starts(with: word.utf8) {
                    i = start + word.utf8.count
                    if word == "NaN" {
                        // Replace the three bytes with a valid JSON token.
                        bytes[start] = 48; bytes[start+1] = 32; bytes[start+2] = 32
                    } else {
                        for j in start..<i { bytes[j] = 32 }
                        for (offset, byte) in "null".utf8.enumerated() { bytes[start+offset] = byte }
                    }
                }
            }
            afterColon = b == 58
        }
        guard !Task.isCancelled, !quoted, depth == 0, !embedded || closed else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(bytes[..<end]))
    }
}

extension Dictionary where Key == String, Value == Any {
    func firstText(_ keys: String...) -> String {
        for key in keys {
            let value = str(key).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return ""
    }
    func firstObject(_ keys: String...) -> Object {
        for key in keys {
            if let value = self[key] as? Object, !value.isEmpty { return value }
        }
        return [:]
    }
    func firstRows(_ keys: String...) -> [Object] {
        for key in keys {
            let values = rows(key)
            if !values.isEmpty { return values }
        }
        return []
    }
    var protectedMedia: Bool {
        if ["is_drm", "isDrm", "drm_type", "drmType", "is_encrypted", "isEncrypted"].contains(where: {
            num($0) > 0 || str($0).lowercased() == "true"
        }) { return true }
        return ["licenseInfos", "drmFamilies", "signatureCipher", "cipher", "drmInfo", "drm_info"]
            .contains { self[$0] != nil && !(self[$0] is NSNull) }
    }
}

/// Only explicit export markers count. A filename, caption or arbitrary
/// tracking token containing the word "watermark" is not a sufficient signal.
enum MediaWatermark {
    static func flagged(_ row: Object) -> Bool {
        for key in ["watermark", "waterMark", "hasWatermark", "hasWaterMark", "has_watermark",
                    "isWatermark", "isWaterMark", "is_watermark", "watermarkType", "watermark_type",
                    "withWatermark", "with_watermark", "withWaterMark"] where row[key] != nil {
            if row.num(key) > 0 || row.str(key).lowercased() == "true" { return true }
        }
        return false
    }

    static func flagged(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/playwm/") || path.contains("!watermark") || path.contains("!water_mark") { return true }
        guard let query = url.query?.lowercased(),
              query.contains("watermark") || query.contains("water_mark") || query.contains("wm=") else { return false }
        let decoded = query.removingPercentEncoding ?? query
        if decoded.hasPrefix("watermark/") || decoded.contains("|watermark/") ||
            decoded.contains("/watermark,") || decoded.contains("/watermark/") { return true }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            let key = $0.name.lowercased()
            let value = $0.value?.lowercased()
            return ["watermark", "water_mark", "with_watermark", "wm"].contains(key) &&
                (value == "1" || value == "true" || value == "yes")
        } ?? false
    }
}

enum PlatformMedia {
    static func links(_ candidates: [URL], as kind: Kind) -> [URL] {
        var seen = Set<URL>(), output = [URL]()
        for url in candidates {
            guard !Task.isCancelled, output.count < 32 else { break }
            if WebLink.accepts(url, as: kind), WebLink.stream(url) == nil, !MediaWatermark.flagged(url),
               seen.insert(url).inserted {
                output.append(url)
            }
        }
        return output
    }

    static func images(_ row: Object) -> [URL] {
        guard !MediaWatermark.flagged(row) else { return [] }
        var source = ["urlOriginal","url_original","url","urlDefault","url_default","urlPre","url_pre","src"]
            .compactMap { row.str($0).address }
        source += row.urls("url_list") + row.urls("urlList")
        source += row.firstRows("infoList","info_list").prefix(WebLimits.alternatives).compactMap { $0.str("url").address }
        return links(source, as: .image)
    }

    static func streams(_ video: Object) -> [Object] {
        guard !video.protectedMedia, !video.obj("media").protectedMedia else { return [] }
        let nested = video.obj("media").obj("stream")
        let bucket = nested.isEmpty ? video.obj("stream") : nested
        guard !bucket.protectedMedia else { return [] }
        var rows = [Object]()
        for key in bucket.keys.prefix(32).sorted() {
            rows += bucket.rows(key).prefix(WebLimits.alternatives - rows.count)
            if rows.count >= WebLimits.alternatives { break }
        }
        if rows.isEmpty { rows = Array(video.rows("stream").prefix(WebLimits.alternatives)) }
        if rows.isEmpty, video["stream"] == nil, video.obj("media")["stream"] == nil { rows = [video] }
        return rows
    }

    static func attachMotion(_ rows: [Object], to item: inout Resource) {
        let ordered = rows.prefix(WebLimits.alternatives).sorted {
            $0.num("width") * $0.num("height") > $1.num("width") * $1.num("height")
        }
        for row in ordered where !row.protectedMedia {
            let address = row.firstObject("play_addr","playAddr")
            let urls = videoURLs(address.isEmpty ? row : address)
            guard !urls.isEmpty else { continue }
            if item.motion.isEmpty { item.motionMillis = max(0, row.num("duration")) }
            item.motion = links(item.motion + urls, as: .video)
            if item.motion.count == 32 { break }
        }
        if !item.motion.isEmpty {
            item.tag = item.motionMillis > 0 ? String(format: tr("实况 %.1f 秒"), Double(item.motionMillis)/1000) : "实况"
        }
    }

    static func videoURLs(_ row: Object, includeFlagged: Bool = false) -> [URL] {
        guard includeFlagged || !MediaWatermark.flagged(row) else { return [] }
        let mime = row.firstText("mime_type","mimeType","contentType").lowercased()
        guard !row.protectedMedia, !mime.contains("mpegurl"), !mime.contains("dash+xml"),
              !mime.hasPrefix("image/"), !mime.hasPrefix("audio/"), !mime.contains("html"),
              !mime.contains("json") else { return [] }
        let main = ["masterUrl","master_url","baseUrl","base_url","url","playUrl","play_url"]
            .compactMap { row.str($0).address }
        var urls = main
        for key in ["url_list","urlList","backupUrls","backup_urls","backupUrl","backup_url"] {
            urls += row.urls(key)
            if let single = row.str(key).address { urls.append(single) }
        }
        let candidates = links(urls, as: .video)
        SizeHeader.record(candidates.first, metadata: row)
        return candidates
    }

    private struct Identity: Hashable {
        let url: URL
        let width: Int
        let height: Int
        let fps: Double?
        let codec: String?
        let track: String?
    }
    static func unique(_ candidates: [Resource]) -> [Resource] {
        var output = [Resource](), known = [Identity: Int]()
        for var item in candidates.prefix(WebLimits.media) {
            if Task.isCancelled { break }
            guard let url = item.urls.first, WebLink.accepts(url, as: item.kind) else { continue }
            if item.stream == nil && WebLink.stream(url) != nil { continue }
            let movie = item.kind == .video
            let key = Identity(url: url, width: movie ? item.w : 0, height: movie ? item.h : 0,
                               fps: movie ? item.fps : nil, codec: movie ? item.codec : nil,
                               track: item.stream?.rendition)
            if let index = known[key] {
                // A preview or marked image can never enter a normal retry list.
                if item.redLimited != nil || output[index].redLimited != nil {
                    if item.redLimited != nil { output[index] = item }
                    continue
                }
                if output[index].motion.isEmpty && !item.motion.isEmpty {
                    output[index].motion = item.motion
                    output[index].motionMillis = item.motionMillis
                    output[index].tag = item.tag
                }
                if output[index].preview == nil { output[index].preview = item.preview }
                if output[index].urls.count < 32 {
                    output[index].urls = links(output[index].urls + item.urls, as: item.kind)
                }
                continue
            }
            if let preview = item.preview, !WebLink.accepts(preview, as: .image) { item.preview = nil }
            if !item.motion.isEmpty { item.motion = links(item.motion, as: .video) }
            item.tag = PageText.limit(item.tag, bytes: 128)
            item.rate = max(0, item.rate)
            known[key] = output.count
            output.append(item)
        }
        return output
    }
}
