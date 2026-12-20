import Foundation

enum AccountState {
    case offline, checking, signedIn, expired, uncertain
    case guest, challenge, networkError, confirmWeb, mainlandOnly, syncPending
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
        case .mainlandOnly:return tr("请返回国内站")
        case .syncPending:return tr("请重新同步")
        }
    }
}
enum AccountCheck {
    static let sites:[Site]=[.red,.bili,.douyin,.weibo]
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
        if site == .red {return await MainlandPage.check(force:force)}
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
        do {
            let (data,reply)=try await URLSession.shared.data(for:request)
            guard let http=reply as? HTTPURLResponse,let u=http.url,Site.detect(u)==site else{return .uncertain}
            if http.statusCode==401{return .expired}
            guard http.statusCode==200,let body=try JSONSerialization.jsonObject(with:data) as? Object else{return .uncertain}
            return read(site,body)
        } catch {return .uncertain}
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

enum MainlandSite {
    static let entry=URL(string:"https://www.xiaohongshu.com/explore")!
    static func accepts(_ url:URL)->Bool {
        guard url.scheme?.lowercased()=="https",url.user==nil,url.password==nil,
              url.port==nil || url.port==443,let host=url.host?.lowercased() else{return false}
        return host=="www.xiaohongshu.com" || host=="xiaohongshu.com"
    }
    static func result(_ signal:String,at address:URL)->AccountState {
        guard accepts(address) else{return .mainlandOnly}
        switch signal {
        case "member":return .signedIn
        case "guest":return .guest
        case "challenge":return .challenge
        default:return .confirmWeb
        }
    }
}
