import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Auxiliary requests do not inherit cookies, HTTP credentials or request
/// headers from platform sessions. Redirects cannot switch to a local URL.
final class WebRedirect:NSObject,URLSessionTaskDelegate {
    let sameOrigin:Bool
    init(sameOrigin:Bool){self.sameOrigin=sameOrigin}
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {
        guard let url=request.url,WebLink.isPublic(url),let original=task.originalRequest?.url,
              !sameOrigin || WebLink.sameOrigin(original,url) else{completionHandler(nil);return}
        completionHandler(request)
    }
}
/// A single allowance is shared by all linked documents and playlists
/// in a scan. No large allocation depends on a server-supplied length.
final class WebReadBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int
    init(consumed: Int) { bytes = max(0, min(WebLimits.supplementalBudget, consumed)) }
    var consumed: Int {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }
    var remaining: Int { WebLimits.supplementalBudget - consumed }
    func charge(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count >= 0 else { return false }
        guard count <= WebLimits.supplementalBudget - bytes else {
            bytes = WebLimits.supplementalBudget
            return false
        }
        bytes += count
        return true
    }
}

enum WebNetwork {
    private static func anonymous(_ strict:Bool)->URLSession {
        let cfg=URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage=nil;cfg.urlCache=nil;cfg.urlCredentialStorage=nil
        cfg.httpShouldSetCookies=false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost=WebConcurrency.maximum
        cfg.timeoutIntervalForRequest=8;cfg.timeoutIntervalForResource=16
        return URLSession(configuration:cfg,delegate:WebRedirect(sameOrigin:strict),delegateQueue:nil)
    }
    private static let client=anonymous(false)
    private static let strict=anonymous(true)

    static func decode(_ data:Data,encoding:String?)->String {
        if let body=String(data:data,encoding:.utf8) {return body}
        let charset=encoding ?? String(decoding:data.prefix(2048),as:UTF8.self)
            .one(#"(?i)charset\s*=\s*["']?([A-Za-z0-9_\-]+)"#)
        let fallback:String.Encoding
        switch charset.lowercased().replacingOccurrences(of:"_",with:"-") {
        case "shift-jis","windows-31j","sjis","cp932":fallback = .shiftJIS
        case "euc-jp":fallback = .japaneseEUC
        case "gb2312","gbk","gb18030":fallback=String.Encoding(rawValue:0x80000632)
        case "big5","big-5":fallback=String.Encoding(rawValue:0x80000A03)
        case "utf-16","utf-16le":fallback = .utf16LittleEndian
        default:fallback = .windowsCP1252
        }
        return String(data:data,encoding:fallback) ?? String(decoding:data,as:UTF8.self)
    }

    static func permitsDocument(_ mime: String) -> Bool {
        let type = mime.lowercased()
        return type.isEmpty || type.hasPrefix("text/") || type.contains("mpegurl") ||
            type.contains("json") || type.contains("xml") || type.contains("javascript") ||
            type == "application/octet-stream" || type == "application/x-mpegurl"
    }

    static func read(_ url:URL,limit:Int=3_145_728,timeout:TimeInterval=8,localOnly:Bool=false,budget:WebReadBudget?=nil)async throws->Resolver.Page {
        guard WebLink.isPublic(url) else{throw StreamIssue.invalid}
        if let budget, budget.remaining == 0 { throw StreamIssue.tooLarge }
        try Task.checkCancellation()
        var req=Resolver.request(url,site:.web)
        req.timeoutInterval=timeout
        let trace=PageRequest(req,stage:localOnly ? "web.sameOrigin":"web.document")
        return try await trace.perform {
            let (bytes,reply)=try await (localOnly ? strict:client).bytes(for:req)
            defer {bytes.task.cancel()}
            guard let http=reply as? HTTPURLResponse,let final=http.url,WebLink.isPublic(final) else{throw StreamIssue.invalid}
            guard (200...299).contains(http.statusCode) else{await trace.reject(http,from:bytes);throw Problem(TransferIssueText.status(http.statusCode))}
            let mime=(http.mimeType ?? "").lowercased()
            if mime.hasPrefix("image/") || (mime.hasPrefix("video/") && !mime.contains("mpegurl")) {
                trace.response(http)
                return Resolver.Page(url:final,body:"",mime:mime)
            }
            guard permitsDocument(mime) else {
                trace.response(http, reason: "page.type")
                throw Problem("无法解析此链接。")
            }
            let data = try await trace.document(bytes, reply: http, limit: limit, tooLarge: StreamIssue.tooLarge, budget: budget)
            return Resolver.Page(url:final,body:decode(data,encoding:http.textEncodingName),mime:mime)
        }
    }
    /// Only the identity key explicitly published for this VOD is requested.
    /// No browser state, redirects to a different origin, or on-disk caching.
    static func identity(_ locator:URL)async throws->Data {
        guard WebLink.isPublic(locator) else{throw StreamIssue.missingKey}
        var req=Resolver.request(locator,site:.web)
        req.timeoutInterval=10
        let (bytes,reply)=try await strict.bytes(for:req)
        defer{bytes.task.cancel()}
        guard (reply as? HTTPURLResponse)?.statusCode==200,
              reply.expectedContentLength == -1 || reply.expectedContentLength==16 else{throw StreamIssue.missingKey}
        var key=Data()
        for try await byte in bytes {
            guard key.count<16 else{throw StreamIssue.missingKey}
            key.append(byte)
        }
        guard key.count==16 else{throw StreamIssue.missingKey}
        return key
    }

    static func header(_ url:URL,offset:Int,site:Site = .web)async throws->(data:Data,total:Int)? {
        guard offset>=0,offset<Int.max-131072,WebLink.isPublic(url) else{return nil}
        var req=Resolver.request(url,site:site)
        req.timeoutInterval=4
        req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        req.setValue("bytes=\(offset)-\(offset+131071)",forHTTPHeaderField:"Range")
        let (stream,response)=try await client.bytes(for:req)
        defer{stream.task.cancel()}
        guard let http=response as? HTTPURLResponse,let range=SizeHeader.partial(http),
              range.start==offset,range.end<offset+131072,let length=Int(exactly:range.total) else{return nil}
        SizeHeader.record(url,metadata:["size":length])
        var data=Data()
        for try await byte in stream {
            guard data.count<131072 else{return nil}
            data.append(byte)
        }
        guard data.count==Int(range.end-range.start+1) else{return nil}
        return (data,length)
    }

    /// Verify one published original, never the whole rendition list. Reuse
    /// the range proof for the transfer and cancel even if Range is ignored.
    static func redOriginalMissing(_ url: URL) async -> Bool {
        guard WebLink.isPublic(url), !Task.isCancelled, SizeHeader.rangeProof(url) == nil else { return false }
        var request = Resolver.request(url, site: .red)
        request.timeoutInterval = 3
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await client.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { return false }
            switch http.statusCode {
            case 401, 403, 404, 410, 451: return true
            case 200, 206:
                let mime = http.mimeType?.lowercased() ?? ""
                if mime.hasPrefix("image/") || mime.contains("html") || mime.contains("json") ||
                    mime.contains("xml") || mime.contains("mpegurl") { return true }
                if let length = SizeHeader.length(http) { SizeHeader.record(url, metadata: ["size": length]) }
                return false
            default: return false
            }
        } catch {
            // A transient network error is not evidence that the original is gone.
            return false
        }
    }

    /// Remove only definitive failures. Many CDNs disallow HEAD while a GET
    /// with the same URL works, so a 403, timeout or 405 is not grounds to drop.
    static func check(_ url:URL,kind:Kind) async->Bool? {
        guard WebLink.isPublic(url),!Task.isCancelled else{return nil}
        var req=Resolver.request(url,site:.web)
        req.httpMethod="HEAD";req.timeoutInterval=5
        let trace=PageRequest(req,stage:"web.verify")
        do {
            let (_,r)=try await trace.perform {try await client.data(for:req)}
            trace.response(r)
            guard let response=r as? HTTPURLResponse else{return nil}
            switch response.statusCode {
            case 410,404:return false
            case 200...299:
                let type=response.mimeType?.lowercased() ?? ""
                if type.hasPrefix(kind == .image ? "image/":"video/") {
                    if let n=SizeHeader.length(response) {SizeHeader.record(url,metadata:["size":n])}
                    return true
                }
                if type.contains("mpegurl") || type.contains("dash+xml") { return kind == .video }
                if type.hasPrefix("image/") || type.hasPrefix("video/") || type.hasPrefix("audio/") ||
                    type.contains("html") || type.contains("json") || type == "application/pdf" { return false }
                return nil
            default:return nil
            }
        }catch{return nil}
    }
}

private enum TransferIssueText {
    static func status(_ value:Int)->String {
        fmt("平台返回 HTTP %ld，请检查链接或稍后重试。",value)
    }
}
