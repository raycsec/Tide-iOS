import Foundation

/// A rendition descriptor is safe to keep in history. Segment keys and key
/// responses are never included in the public result or App Intents output.
struct StreamRef:Codable,Hashable,Sendable {
    enum Format:String,Codable {case hls,dash}
    var kind:Format
    var master:URL?
    var audio:URL?
    var videoID:String?
    var audioID:String?
    var label:String {kind == .hls ? "HLS":"DASH"}
    var rendition:String {[videoID,audioID,audio?.absoluteString].compactMap{$0}.joined(separator:"|")}
}
enum StreamIssue:String,LocalizedError {
    case protected="该视频受 DRM 保护，无法导出。"
    case unsupported="不支持这个流的加密方式。"
    case live="直播尚未结束，仅支持点播下载。"
    case invalid="播放列表无效或已过期。"
    case tooLarge="播放列表过大，请选择较短的视频。"
    case malformed="分片不完整，请重新下载。"
    case missingKey="无法读取播放列表声明的密钥。"
    case failed="分片解密失败，请重新解析。"
    case conversion="无法合并当前流格式。"
    var errorDescription:String? {tr(rawValue)}
}
struct StreamSlice:Codable,Hashable,Sendable {
    struct Interval:Codable,Hashable,Sendable {
        var offset:Int64
        var count:Int64
        var last:Int64 {offset+(count-1)}
        init?(_ start:Int64,_ n:Int64){
            guard start>=0,n>0,n<=Int64.max-start else{return nil}
            offset=start;count=n
        }
    }
    struct Protection:Codable,Hashable,Sendable {
        let locator:URL
        let iv:Data
    }
    let url:URL
    var range:Interval?=nil
    var protection:Protection?=nil
    var isInit=false
}
struct StreamPlan:Codable,Sendable {
    var video:[StreamSlice]
    var sound:[StreamSlice]=[]
    var count:Int {video.count+sound.count}
    subscript(_ i:Int)->StreamSlice {i<video.count ? video[i]:sound[i-video.count]}
    static let maximum=16384
    func validated()throws->Self {
        guard !video.isEmpty,count<=Self.maximum else{throw StreamIssue.tooLarge}
        var total=0
        for index in 0..<count {
            let slice=self[index]
            total+=slice.url.absoluteString.utf8.count+(slice.protection?.locator.absoluteString.utf8.count ?? 0)
            guard total<=12*1024*1024 else{throw StreamIssue.tooLarge}
            guard WebLink.isPublic(slice.url) else{throw StreamIssue.invalid}
            if let p=slice.protection {guard WebLink.isPublic(p.locator),p.iv.count==16 else{throw StreamIssue.invalid}}
            if let r=slice.range {guard StreamSlice.Interval(r.offset,r.count) != nil else{throw StreamIssue.invalid}}
        }
        return self
    }
}

enum HLS {
    private static let pattern=try! NSRegularExpression(pattern:#"(?i)([A-Z0-9-]+)\s*=\s*("[^"]*"|[^,\n\r]+)"#)
    static func fields(_ s:String)->[String:String] {
        var map=[String:String]()
        let text=s as NSString
        for m in pattern.matches(in:s,range:NSRange(location:0,length:text.length)){
            let key=text.substring(with:m.range(at:1)).uppercased()
            let value=text.substring(with:m.range(at:2)).trimmingCharacters(in:.whitespaces)
            map[key]=value.hasPrefix("\"") && value.hasSuffix("\"") ? String(value.dropFirst().dropLast()):value
        }
        return map
    }
    static func lines(_ text:String)throws->[String] {
        let rows=text.trimmingCharacters(in:CharacterSet(charactersIn:"\u{feff} \t\r\n"))
            .split(whereSeparator:\.isNewline).map{$0.trimmingCharacters(in:.whitespaces)}.filter{!$0.isEmpty}
        guard rows.first=="#EXTM3U" else{throw StreamIssue.invalid}
        guard rows.count<=150000 else{throw StreamIssue.tooLarge}
        return rows
    }
    private static func checkProtection(_ fields:[String:String])throws {
        let method=fields["METHOD"]?.uppercased()
        if method=="NONE"{return}
        guard (fields["KEYFORMAT"] ?? "identity").lowercased()=="identity",
              fields["URI"]?.lowercased().hasPrefix("skd:") != true else{throw StreamIssue.protected}
        guard method=="AES-128" else{throw StreamIssue.unsupported}
    }

    /// One independent movie may have several video variants. Only playlists
    /// with all media segments available can be saved as a finite file.
    static func variants(_ page:Resolver.Page,seed:Resource)throws->[Resource] {
        let rows=try lines(page.body)
        var sounds=[String:URL]()
        var pending:[String:String]?
        var outputs=[Resource](),seen=Set<URL>()
        var isMaster=false
        for line in rows {
            if line.hasPrefix("#EXT-X-SESSION-KEY:") || line.hasPrefix("#EXT-X-KEY:") {
                try checkProtection(fields(line))
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let f=fields(line)
                if f["TYPE"]=="AUDIO",let id=f["GROUP-ID"],let u=WebLink.target(f["URI"],at:page.url),
                   sounds[id]==nil || f["DEFAULT"]=="YES" {
                    sounds[id]=u
                }
            }
        }
        for line in rows {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {pending=fields(line);isMaster=true;continue}
            guard !line.hasPrefix("#"),let f=pending else{continue}
            pending=nil
            guard let u=WebLink.target(line,at:page.url),seen.insert(u).inserted,u != page.url else{continue}
            let codec=f["CODECS"] ?? ""
            let meta:Object=["codecs":codec,"fps":f["FRAME-RATE"] ?? ""]
            if f["RESOLUTION"]==nil && meta.encoding==nil && codec.lowercased().hasPrefix("mp4a"){continue}
            let dimensions=(f["RESOLUTION"] ?? "").lowercased().components(separatedBy:"x")
            var v=seed;v.id=UUID();v.urls=[u]
            v.stream=StreamRef(kind:.hls,master:page.url,audio:f["AUDIO"].flatMap{sounds[$0]})
            if dimensions.count==2 {
                let sizes:Object=["width":dimensions[0],"height":dimensions[1]]
                v.w=sizes.num("width");v.h=sizes.num("height")
            }
            v.rate=max(0,Int(f["AVERAGE-BANDWIDTH"] ?? f["BANDWIDTH"] ?? "") ?? 0)
            v.fps=meta.frames ?? v.fps;v.codec=meta.encoding ?? v.codec
            v.tag="HLS"
            outputs.append(v)
            guard outputs.count<=128 else{throw StreamIssue.tooLarge}
        }
        if isMaster {
            guard !outputs.isEmpty else{throw StreamIssue.invalid}
            return outputs.sorted(by:VideoProfile.higher)
        }
        _=try media(page)
        var single=seed
        single.urls=[page.url];single.stream=StreamRef(kind:.hls)
        single.tag=rows.contains(where:{$0.hasPrefix("#EXT-X-KEY:") && $0.contains("AES-128")}) ? "HLS · AES-128":"HLS"
        return [single]
    }
    private static func explicitIV(_ value:String)throws->Data {
        guard value.lowercased().hasPrefix("0x"),(3...34).contains(value.count) else{throw StreamIssue.invalid}
        let digits=String(repeating:"0",count:34-value.count)+value.dropFirst(2)
        var data=Data()
        var rest=digits[...]
        while !rest.isEmpty {
            guard let b=UInt8(rest.prefix(2),radix:16) else{throw StreamIssue.invalid}
            data.append(b);rest=rest.dropFirst(2)
        }
        return data
    }
    static func sequenceIV(_ sequence:UInt64)->Data {
        var be=sequence.bigEndian
        return Data(repeating:0,count:8)+withUnsafeBytes(of:&be){Data($0)}
    }
    private static func interval(_ text:String?,for url:URL,previous:StreamSlice?)throws->StreamSlice.Interval? {
        guard let text else{return nil}
        let bits=text.split(separator:"@",omittingEmptySubsequences:false)
        guard (1...2).contains(bits.count),let n=Int64(bits[0]),n>0 else{throw StreamIssue.invalid}
        let start:Int64
        if bits.count==2,let value=Int64(bits[1]) {start=value}
        else if bits.count==1,let p=previous,p.url==url,let r=p.range {start=r.last+1}
        else {throw StreamIssue.invalid}
        guard let r=StreamSlice.Interval(start,n) else{throw StreamIssue.invalid}
        return r
    }
    static func media(_ page:Resolver.Page)throws->[StreamSlice] {
        let rows=try lines(page.body)
        guard rows.contains("#EXT-X-ENDLIST") else{throw StreamIssue.live}
        var seq:UInt64=0,locator:URL?,iv:Data?,pendingRange:String?
        var slices=[StreamSlice]()
        var map:StreamSlice?
        for line in rows {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                guard let value=UInt64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) else{throw StreamIssue.invalid}
                seq=value
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let f=fields(line)
                try checkProtection(f)
                if f["METHOD"]=="NONE" {locator=nil;iv=nil;continue}
                guard let raw=f["URI"],!raw.lowercased().hasPrefix("http://"),
                      let url=WebLink.target(raw,at:page.url) else{throw StreamIssue.missingKey}
                locator=url;iv=try f["IV"].map(explicitIV)
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange=String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let f=fields(line)
                guard let u=WebLink.target(f["URI"],at:page.url) else{throw StreamIssue.invalid}
                var initPart=StreamSlice(url:u,range:try interval(f["BYTERANGE"],for:u,previous:map),isInit:true)
                if let locator {
                    guard let iv else{throw StreamIssue.invalid}
                    initPart.protection = .init(locator:locator,iv:iv)
                }
                if let map, map != initPart {throw StreamIssue.conversion}
                if map==nil {slices.append(initPart);map=initPart}
            } else if line=="#EXT-X-GAP" || line.hasPrefix("#EXT-X-SKIP:") || line=="#EXT-X-I-FRAMES-ONLY" {
                throw StreamIssue.invalid
            } else if !line.hasPrefix("#") {
                guard let url=WebLink.target(line,at:page.url),seq<UInt64.max else{throw StreamIssue.invalid}
                let range=try interval(pendingRange,for:url,previous:slices.last)
                let key=locator.map{StreamSlice.Protection(locator:$0,iv:iv ?? sequenceIV(seq))}
                slices.append(StreamSlice(url:url,range:range,protection:key))
                seq+=1;pendingRange=nil
                if slices.count>StreamPlan.maximum {throw StreamIssue.tooLarge}
            }
        }
        guard slices.contains(where:{!$0.isInit}),pendingRange==nil else{throw StreamIssue.invalid}
        return slices
    }
}
