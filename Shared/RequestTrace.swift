import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Never log a URLRequest, NSError.userInfo, the clipboard, or a full page.
/// Keep protocol diagnostics as fields so JSONL can be filtered without
/// matching translated UI messages. Protect query strings even inside errors.
enum TracePrivacy {
    private static let redactions:[NSRegularExpression] = [
        #"(?i)\b(?:https?|file|data|blob|tide|ftp):[^\s"'<>]+"#,
        #"(?i)(?:^|[\s"'{,&?;])(?:authorization|proxy-authorization|set-cookie|cookie|password|passwd|pwd|sig|sign|auth[_-]?key|item[_-]?id|session(?:id)?|sessdata|bearer|basic|[\w.-]*(?:secret|token|signature|credential|api[_-]?key|csrf|oauth|authkey|ticket))\b["']?\s*(?:[:=]|\s).*$"#,
        #"(?i)\b[\w.+-]+@[\w.-]+\.[a-z]{2,}\b"#,
        #"(?i)(?:^|\s|["'(])/(?:private|var|users|library|tmp|home|system/volumes)/[^\s"')]*"#,
        #"(?:^|[\s"'])#!?/[^\s"']+"#,
        #"[?&][A-Za-z0-9_.-]+=[^\s"']+"#,
        #"(?i)(?:\+?\d[\d -]{9,}\d)|(?:[a-z0-9_+/=-]{32,})"#,
        #"(?i)\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b"#
    ].compactMap {try? NSRegularExpression(pattern:$0)}

    static func text(_ input:String,limit:Int=320)->String {
        var result=String(decoding:input.utf8.prefix(2048),as:UTF8.self)
        result=result.replacingOccurrences(of:"\\/",with:"/")
        if result.contains("%"),let decoded=result.removingPercentEncoding {result=decoded}
        result=result.components(separatedBy:.controlCharacters).joined(separator:" ")
        for pattern in redactions {
            result=pattern.stringByReplacingMatches(in:result,range:NSRange(result.startIndex...,in:result),withTemplate:"[redacted]")
        }
        return String(result.prefix(limit))
    }

    static func fingerprint(_ value:String)->String {
        #if canImport(CryptoKit)
        return SHA256.hash(data:Data(value.utf8)).prefix(8).map{String(format:"%02x",$0)}.joined()
        #else
        return "unavailable"
        #endif
    }
    private static let routeNames:Set<String>=[
        "o","explore","discovery","item","video","videos","share","p","n","v","note","notes","slides",
        "user","profile","index","detail","app","api","v1","v2","v3","v4","sns","web","search","hash",
        "playurl","play","player","x","view","interface","wbi","pagelist","show","statuses","status",
        "watch","shorts","youtubei","embed","cdn","live","image","images","media","stream","audio","vod",
        "download","product","player_api","redirect","manifest","dash","hls","login","404","error","404.html"
    ]
    private static let suffixes:Set<String>=[
        "jpeg","jpg","png","heic","avif","gif","webp","mov","m4s","mp4","ts","m4a","webm","m3u8",
        "mpd","flv","html","htm","php","json","css","js","svg","aac","flac"
    ]
    static func endpoint(_ url:URL?) -> [String:String] {
        guard let url else{return [:]}
        if url.isFileURL {return ["scheme":"file"]}
        let host=(url.host ?? "").lowercased()
        guard ["http","https"].contains(url.scheme?.lowercased() ?? ""),!host.isEmpty else{return [:]}
        let displayHost=host.split(separator:".").map {label in
            label.count>32 ? ":node":String(label)
        }.joined(separator:".")
        let components=url.path.split(separator:"/").prefix(10).map { part -> String in
            let name=part.lowercased()
            if routeNames.contains(name){return name}
            if let ext=name.split(separator:".").last,name.contains("."),suffixes.contains(String(ext)){return ":file."+ext}
            return ":id"
        }
        let path="/"+components.joined(separator:"/")
        var result=["host":text(displayHost,limit:150),"route":path,"scheme":url.scheme ?? "",
                    "source_id":fingerprint(host+url.path)]
        // Only non-sensitive media selectors, never arbitrary parameter names.
        let safe:Set<String>=["quality","qn","fnval","format","fmt","width","height","w","h","fps","codec","itag","page","p"]
        if let query=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems {
            result["query_count"]=String(query.count)
            for it in query.prefix(64) where safe.contains(it.name.lowercased()) {
                let v=(it.value ?? "").lowercased()
                if (v.count<=6 && !v.isEmpty && v.allSatisfy(\.isNumber)) || suffixes.contains(v) {
                    result["query."+it.name.lowercased()]=v
                }
            }
        }
        return result
    }
    /// Only known error landing routes, never the redirect target or form.
    static func landing(_ requested:URL?,_ final:URL?)->[String:String] {
        guard let final,let scheme=final.scheme,["http","https"].contains(scheme) else{return [:]}
        let name=final.lastPathComponent.lowercased()
        guard ["404","404.html","error","login"].contains(name) else{return [:]}
        let items=URLComponents(url:final,resolvingAgainstBaseURL:false)?.queryItems ?? []
        let code=items.first{$0.name.lowercased()=="error_code"}?.value
        var fields=[String:String]()
        if let code,code.utf8.count<=10,let number=Int(code),number != 0 {
            fields["server.error_code"]=String(number)
        }
        guard requested != final || !fields.isEmpty else{return [:]}
        fields["landing"]=name=="login" ? "authentication":"error"
        if let hint=items.first(where:{$0.name.lowercased()=="error_msg"})?.value {
            // The query can include a full share URL, tokens and user IDs.
            // Only a fixed phrase from the same allowlist as HTML may survive.
            let known=response(Data(hint.utf8.prefix(1024)),mime:"text/plain",allowJSON:false)
            fields["server.message"]=known["server.message"]
        }
        return fields
    }
    // Servers and NSError strings can echo arbitrary user text, redirects
    // or credentials. Report fixed phrases only, never their surrounding text.
    private static let messages = [
        "Access Denied","permission denied","Bad Gateway","Unauthorized","Forbidden","Too Many Requests","Not Found",
        "Internal Server Error","Request Timeout","Service Unavailable","Gateway Timeout",
        "登录后查看","当前笔记暂时无法浏览","请在 App 内查看","请在小红书 App 内查看","内容不存在","验证码","访问受限","请求过于频繁",
        "timed out","connection refused","connection was lost","offline","certificate","cancelled",
        "请求超时","网络连接已中断","证书无效","已取消"
    ]
    private static func knownMessage(_ text:String)->String? {
        let matches=messages.filter{text.localizedCaseInsensitiveContains($0)}
        return matches.isEmpty ? nil:matches.joined(separator:" | ")
    }
    static func errorMessage(_ value:String)->String {
        knownMessage(String(decoding:value.utf8.prefix(2048),as:UTF8.self)) ?? "[redacted]"
    }
    private static let statusFields:Set<String>=["code","errno","errcode","error_code","status","status_code","success"]
    private static let statuses:Set<String>=["true","false","ok","success","failure","failed","error"]
    private static func status(_ value:String)->String {
        let raw=value.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if let number=Int32(raw) {return String(number)}
        return statuses.contains(raw) ? raw:"[redacted]"
    }
    static func response(_ sample:Data,mime:String,allowJSON:Bool=true)->[String:String] {
        guard !sample.isEmpty else{return [:]}
        let prefix=Data(sample.prefix(8192))
        var result=[String:String]()
        func extract(_ obj:[String:Any],nested:Bool=false) {
            for name in ["code","errno","errcode","error_code","status","status_code","success","message","msg","reason","error","error_description","error_msg","detail"] {
                if let val=(obj[name] as? NSNumber)?.stringValue ?? (obj[name] as? String) {
                    // Presence matters: PageRequest detects API failures delivered with HTTP 200.
                    result["server."+name]=statusFields.contains(name) ? status(val):errorMessage(val)
                } else if name=="error",!nested,let more=obj[name] as? [String:Any] {
                    extract(more,nested:true)
                }
            }
        }
        if allowJSON,let json=(try? JSONSerialization.jsonObject(with:prefix)) as? [String:Any] {
            extract(json)
        } else if mime.contains("html") || mime.contains("text/plain") {
            let body=String(decoding:prefix,as:UTF8.self)
            // Do not copy arbitrary HTML or a login form into the export.
            result["server.message"]=knownMessage(body)
        }
        return result
    }
}

/// A resolution ID doubles as the Post ID and is persisted with transfers.
/// Child tasks inherit it even when two parsers are active at once.
enum RequestTrace {
    @TaskLocal static var current:UUID?
    @TaskLocal static var linkBatch:[String:String]?
    @TaskLocal static var attempt:Int?
    static func short(_ id:UUID)->String {String(id.uuidString.replacingOccurrences(of:"-",with:"").prefix(16))}
    static var now:TimeInterval {ProcessInfo.processInfo.systemUptime}
    static func elapsed(_ start:TimeInterval)->Int {max(0,Int((now-start)*1000))}

    static func error(_ value:Error)->[String:String] {
        var fields=[String:String]()
        var next:NSError?=value as NSError
        for depth in 0..<4 {
            guard let err=next else{break}
            let p=depth==0 ? "error":"cause\(depth)"
            fields[p+".domain"]=TracePrivacy.text(err.domain,limit:100)
            fields[p+".code"]=String(err.code)
            fields[p+".message"]=TracePrivacy.errorMessage(err.localizedDescription)
            if let reason=err.localizedFailureReason {fields[p+".reason"]=TracePrivacy.errorMessage(reason)}
            if let description=err.userInfo[NSDebugDescriptionErrorKey] as? String {
                fields[p+".debug"]=TracePrivacy.errorMessage(description)
            }
            for key in ["_kCFStreamErrorCodeKey","_kCFStreamErrorDomainKey"] {
                if let n=err.userInfo[key] as? NSNumber {fields[p+"."+key]=n.stringValue}
            }
            next=err.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return fields
    }

    static func http(_ req:URLRequest?,_ reply:URLResponse?=nil)->[String:String] {
        var fields=TracePrivacy.endpoint(req?.url)
        fields["method"]=req?.httpMethod ?? "GET"
        if let req {
            fields["timeout_ms"]=String(Int(min(max(req.timeoutInterval,0),86_400)*1000))
            if let range=req.value(forHTTPHeaderField:"Range"),range.range(of:#"^bytes=[0-9,-]{1,60}$"#,options:.regularExpression) != nil {fields["range"]=range}
        }
        if let response=reply as? HTTPURLResponse {
            fields["status"]=String(response.statusCode)
            fields["mime"]=TracePrivacy.text(response.mimeType ?? "",limit:80)
            fields["content_length"]=String(response.expectedContentLength)
            fields.merge(TracePrivacy.landing(req?.url,response.url)){$1}
            if response.url != req?.url {
                for (k,v) in TracePrivacy.endpoint(response.url) {fields["final."+k]=v}
            }
            for header in ["Accept-Ranges","Content-Range","Content-Encoding","Retry-After","Age","Cache-Control","X-Request-ID","CF-Ray"] {
                if let v=response.value(forHTTPHeaderField:header) {
                    let name="header."+header.lowercased()
                    if header=="X-Request-ID" || header=="CF-Ray" {
                        if v.range(of:#"^[a-fA-F0-9-]{8,64}(?:-[a-zA-Z]{3})?$"#,options:.regularExpression) != nil {fields[name]=v}
                    } else if header=="Content-Range" {
                        if v.range(of:#"(?i)^bytes [0-9*/-]{1,64}$"#,options:.regularExpression) != nil {fields[name]=v}
                    } else {fields[name]=TracePrivacy.text(v,limit:96)}
                }
            }
        }
        return fields
    }
    static func media(_ item:Resource)->[String:String] {
        var fields=["media":item.kind.rawValue,"candidates":String(item.urls.count),"motion_tracks":String(item.motion.count),
                    "audio_tracks":String(item.audio.count)]
        if item.w>0 && item.h>0 {fields["resolution"]="\(item.w)x\(item.h)"}
        if let codec=item.codec {fields["codec"]=TracePrivacy.text(codec,limit:48)}
        if let fps=item.fps,fps.isFinite {fields["fps"]=String(fps)}
        if item.rate>0 {fields["bitrate"]=String(item.rate)}
        if let origin=item.origin {fields["origin"]=origin.rawValue}
        if item.motionMillis>0 {fields["motion_ms"]=String(item.motionMillis)}
        return fields
    }
    static func result(_ post:Post)->[String:String] {
        var fields=TracePrivacy.endpoint(post.source)
        fields["platform"]=post.site.rawValue
        fields["images"]=String(post.images.count)
        fields["live"]=String(post.images.lazy.filter{$0.kind == .live || !$0.motion.isEmpty}.count)
        fields["video_versions"]=String(post.videos.count)
        fields["caption_bytes"]=String(post.text.utf8.count)
        if let s=post.webScan {
            fields["documents"]=String(s.documents)
            fields["omitted"]=String(s.omitted)
            fields["unresolved_streams"]=String(s.unresolvedStreams)
            fields["protected_streams"]=String(s.protectedStreams)
            fields["dynamic"]=String(s.dynamic)
        }
        if let first=post.images.first ?? post.videos.first {for (k,v) in media(first){fields["first."+k]=v}}
        let variants=post.videos.prefix(24).map{v in
            [v.w>0 ? "\(v.w)x\(v.h)":"?", v.fpsLabel,TracePrivacy.text(v.codec ?? "",limit:24),String(v.rate)].filter{!$0.isEmpty}.joined(separator:"/")
        }
        if !variants.isEmpty {fields["video_tracks"]=variants.joined(separator:",")}
        if let warning=post.warning {fields["reason"]=TracePrivacy.text(warning)}
        return fields
    }

    static func readFailure(_ req:URLRequest,_ reply:URLResponse?=nil,stage:String,reason:String,
                            start:TimeInterval,error:Error?=nil,trace:UUID?=nil,
                            file:StaticString=#fileID,line:UInt=#line,function:StaticString=#function) {
        guard DiagnosticLog.isEnabled,!Task.isCancelled,!(error is CancellationError),
              (error as? URLError)?.code != .cancelled else{return}
        var fields=http(req,reply)
        fields["stage"]=stage
        fields["failure"]=reason
        fields["request_id"]=short(UUID())
        let status=(reply as? HTTPURLResponse)?.statusCode
        var code=status
        var event:DiagnosticEvent=status.map{(200..<300).contains($0)}==false ? .httpFailure:.decodingError
        if let error {
            fields.merge(Self.error(error)){$1}
            code=(error as NSError).code
            event = .transportError
        }
        DiagnosticLog.record(event,code:code,elapsedMS:elapsed(start),trace:trace,fields:fields,
                             file:file,line:line,function:function)
    }
    static func action(_ name:String,trace:UUID?=nil,task:UUID?=nil,values:@autoclosure ()->[String:String]=[:],
                       file:StaticString=#fileID,line:UInt=#line,function:StaticString=#function) {
        guard DiagnosticLog.isEnabled else{return}
        var fields=values()
        fields["operation"]=name
        DiagnosticLog.record(.operation,task:task,trace:trace,fields:fields,file:file,line:line,function:function)
    }
    static func resolve(_ url:URL,from origin:String,retries:Int,preview:Bool,load:()async throws->Post) async throws -> Post {
        let id=UUID()
        let start=now
        return try await $current.withValue(id){
            DiagnosticLog.record(.resolve,fields:TracePrivacy.endpoint(url).merging([
                "entry":origin,"platform":Site.detect(url).rawValue,"retry_limit":String(retries),"preview":String(preview)
            ]){$1})
            for index in 0...retries {
                do {
                    try Task.checkCancellation()
                    var post=try await $attempt.withValue(index+1){try await load()}
                    try Task.checkCancellation()
                    post.id=id
                    DiagnosticLog.record(post.warning == nil ? .resolved:.resolveWarning,attempt:index+1,
                        elapsedMS:elapsed(start),count:post.images.count+post.videos.count,fields:result(post))
                    return post
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        DiagnosticLog.record(.resolveCancelled,attempt:index+1,elapsedMS:elapsed(start),fields:Self.error(error))
                        throw CancellationError()
                    }
                    let retry=index<retries
                    DiagnosticLog.record(retry ? .resolveRetry:.resolveFailed,attempt:index+1,code:(error as NSError).code,
                        elapsedMS:elapsed(start),fields:Self.error(error).merging([
                            "platform":Site.detect(url).rawValue,"backoff_ms":String(retry ? (index+1)*350:0)
                        ]){$1})
                    guard retry else{throw error}
                    do {try await Task.sleep(for:.milliseconds((index+1)*350))}
                    catch {DiagnosticLog.record(.resolveCancelled,attempt:index+1,elapsedMS:elapsed(start));throw error}
                }
            }
            throw Problem("无法解析此链接。")
        }
    }
}
