import Foundation

enum AccountState {
    case offline, checking, signedIn, expired, uncertain
    var text:String {
        switch self {
        case .offline:return tr("网页登录")
        case .checking:return tr("验证中")
        case .signedIn:return tr("已登录")
        case .expired:return tr("登录已失效")
        case .uncertain:return tr("暂无法验证")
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
    static func state(_ site:Site) async ->AccountState {
        let endpoint:String
        let keys=names(site)
        switch site {
        case .bili:endpoint="https://api.bilibili.com/x/web-interface/nav"
        case .red:endpoint="https://edith.xiaohongshu.com/api/sns/web/v2/user/me"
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
        if site == .red || site == .douyin {request.setValue(Resolver.desktop,forHTTPHeaderField:"User-Agent")}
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
        case .red:
            if let guest=data["guest"] as? Bool {
                if guest {return .uncertain}
                return !data.str("user_id").isEmpty || !data.str("userId").isEmpty ? .signedIn:.uncertain
            }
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
