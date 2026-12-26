import Foundation

/// Account payloads can contain credentials. Keep them in memory, out of
/// tracing and disk caches, with the same bound for chunked and gzip bodies.
enum AccountResponse {
    static func collect<Bytes: AsyncSequence>(_ bytes:Bytes,expected:Int64,limit:Int)async throws->Data
    where Bytes.Element==UInt8 {
        try Task.checkCancellation()
        guard limit>0,expected<=Int64(limit) else{throw URLError(.dataLengthExceedsMaximum)}
        var data=Data()
        if expected>0 {data.reserveCapacity(Int(expected))}
        for try await byte in bytes {
            guard data.count<limit else{throw URLError(.dataLengthExceedsMaximum)}
            if data.count & 4095 == 0 {try Task.checkCancellation()}
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    static func read(_ request:URLRequest,using session:URLSession,limit:Int,
                     includeBody:@Sendable (HTTPURLResponse)->Bool={_ in true})async throws->(Data,HTTPURLResponse) {
        try Task.checkCancellation()
        var request=request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        let (stream,response)=try await session.bytes(for:request)
        let task=stream.task
        defer {task.cancel()}
        guard let http=response as? HTTPURLResponse else{throw URLError(.badServerResponse)}
        guard includeBody(http) else{return (Data(),http)}
        return try await withTaskCancellationHandler {
            let data=try await collect(stream,expected:http.expectedContentLength,limit:limit)
            return (data,http)
        } onCancel:{task.cancel()}
    }
}

enum AccountState {
    case offline, checking, signedIn, expired, uncertain
    case guest, challenge, networkError, confirmWeb, foreignHost, syncPending, webOnly
    var text:String {
        switch self {
        case .offline:return tr("网页登录")
        case .checking:return tr("验证中")
        case .signedIn:return tr("已登录")
        case .expired:return tr("登录已失效")
        case .uncertain:return tr("暂无法验证")
        case .guest:return tr("未登录")
        case .challenge:return tr("请完成网页验证")
        case .networkError:return tr("网络异常")
        case .confirmWeb:return tr("请打开网页确认")
        case .foreignHost:return tr("请返回小红书")
        case .webOnly:return tr("网页已登录")
        case .syncPending:return tr("请重新同步")
        }
    }
}
enum AccountCheck {
    static let sites:[Site]=[.red,.bili,.douyin,.weibo]
    // Use the same browser login cookies without persisting account responses.
    // A slow trickle must not keep a verification request alive indefinitely.
    private static let network:URLSession = {
        let config=URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.urlCache=nil
        config.timeoutIntervalForResource=20
        return URLSession(configuration:config)
    }()
    static func names(_ site:Site)->Set<String> {
        switch site{
        case .bili:return ["SESSDATA"]
        case .red:return ["web_session"]
        case .douyin:return ["sessionid","sessionid_ss"]
        case .weibo:return ["SUB"]
        default:return []
        }
    }
    static func state(_ site:Site,force:Bool=false) async ->AccountState {
        #if MAIN_APP
        if site == .red {return await RedPage.check(force:force)}
        #endif
        let endpoint:String
        let keys=names(site)
        switch site {
        case .bili:endpoint="https://api.bilibili.com/x/web-interface/nav"
        case .weibo:endpoint="https://m.weibo.cn/api/config"
        case .douyin:endpoint="https://www.douyin.com/aweme/v1/web/user/profile/self/?aid=6383"
        default:return .offline
        }
        guard let url=URL(string:endpoint),
              let cookies=HTTPCookieStorage.shared.cookies(for:url),
              cookies.contains(where:{keys.contains($0.name) && !$0.value.isEmpty}) else{return .offline}
        var request=Resolver.request(url,site:site)
        request.timeoutInterval=8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        if site == .douyin {request.setValue(Resolver.desktop,forHTTPHeaderField:"User-Agent")}
        // Never log headers, URLs, payloads or messages from account checks.
        let start=RequestTrace.now
        var status:Int?
        func failure(_ category:DiagnosticEvent,_ reason:String,_ error:Error?=nil) {
            guard DiagnosticLog.isEnabled,!Task.isCancelled else{return}
            var info=["platform":site.rawValue,"stage":"account.verify","method":"GET","reason":reason]
            if let status {info["status"]=String(status)}
            if let error {
                let e=error as NSError
                info["error.domain"]=TracePrivacy.text(e.domain)
                info["error.code"]=String(e.code)
            }
            DiagnosticLog.record(category,code:(error as NSError?)?.code ?? status,elapsedMS:RequestTrace.elapsed(start),fields:info)
        }
        do {
            let (data,reply)=try await AccountResponse.read(request,using:network,limit:512*1024) { response in
                response.statusCode==200 && response.url.map(Site.detect)==site
            }
            status=reply.statusCode
            guard let u=reply.url,Site.detect(u)==site else{failure(.apiFailure,"unexpected_origin");return .uncertain}
            if status==401 {failure(.httpFailure,"expired");return .expired}
            guard status==200 else{failure(.httpFailure,"status");return .uncertain}
            guard let body=try JSONSerialization.jsonObject(with:data) as? Object else{
                failure(.decodingError,"invalid_structure");return .uncertain
            }
            let result=read(site,body)
            if result == .expired || result == .uncertain {
                failure(.apiFailure,result == .expired ? "expired":"unknown_status")
            }
            return result
        } catch {
            if status != nil {failure(.decodingError,"json",error)}
            else if (error as? URLError)?.code != .cancelled {failure(.transportError,"network",error)}
            return .uncertain
        }
    }
    static func read(_ site:Site,_ result:Object)->AccountState {
        let data=result.obj("data")
        switch site {
        case .bili:
            if result.num("code") == -101 {return .expired}
            if let login=data["isLogin"] as? Bool {return login ? .signedIn:.expired}
        case .douyin:
            if result.str("status_code")=="0",!result.obj("user").str("uid").isEmpty,result.obj("user").str("uid") != "0" {return .signedIn}
            if result.str("status_code")=="8" {return .uncertain}
        case .weibo:
            if let login=data["login"] as? Bool {return login ? .signedIn:.expired}
        default:break
        }
        return .uncertain
    }
}

enum RedSite {
    static let domestic=URL(string:"https://www.xiaohongshu.com/explore")!
    static let international=URL(string:"https://www.rednote.com/explore")!
    static let key="red.lastVerifiedSite"
    static var entry:URL {
        UserDefaults.standard.string(forKey:key)=="rednote.com" ? international:domestic
    }
    static func family(_ raw:String)->String? {
        let host=raw.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))
        for domain in ["xiaohongshu.com","rednote.com"] where host==domain || host.hasSuffix("."+domain) {return domain}
        return nil
    }
    static func label(_ address:URL)->String {
        family(address.host ?? "")=="rednote.com" ? tr("国际版 rednote"):tr("中国大陆 +86")
    }
    static func permits(_ url:URL)->Bool {
        url.scheme?.lowercased()=="https" && url.user==nil && url.password==nil &&
        (url.port==nil || url.port==443) && family(url.host ?? "") != nil
    }
    static func accepts(_ url:URL)->Bool {
        guard permits(url),let host=url.host?.lowercased(),let family=family(host) else{return false}
        return host==family || host=="www."+family
    }
    static func record(_ url:URL){
        guard accepts(url),let family=family(url.host ?? "") else{return}
        UserDefaults.standard.set(family,forKey:key)
    }
    static func result(_ signal:String,at address:URL)->AccountState {
        guard accepts(address) else{return .foreignHost}
        switch signal {
        case "member":return .signedIn
        case "guest":return .guest
        case "challenge":return .challenge
        default:return .confirmWeb
        }
    }
}
