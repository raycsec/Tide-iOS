import Foundation
func tr(_ key:String)->String {
    Bundle.main.localizedString(forKey:key,value:key,table:nil)
}
func fmt(_ key:String,_ args:CVarArg...)->String {
    String(format:tr(key),locale:Locale.current,arguments:args)
}

enum MediaText {
    static func photos(_ n:Int)->String { n==1 ? tr("1 张图片"):fmt("%ld 张图片",n) }
    static func live(_ n:Int)->String { n==1 ? tr("1 张实况"):fmt("%ld 张实况",n) }
    static func videos(_ n:Int)->String { n==1 ? tr("1 段视频"):fmt("%ld 段视频",n) }
    static func repeats(_ n:Int)->String { n==1 ? tr("合并重复 1 项"):fmt("合并重复 %ld 项",n) }
    static func summary(photos:Int,live:Int,videos:Int,text:Bool=false)->String {
        var parts=[String]()
        if photos>0 {parts.append(Self.photos(photos))}
        if live>0 {parts.append(Self.live(live))}
        if videos>0 {parts.append(videos==1 ? tr("视频"):Self.videos(videos))}
        if text {parts.append(tr("文案"))}
        return parts.joined(separator:" · ")
    }
}

/// Safe descriptions for the queue, ActivityKit and local notifications.
/// Only transport codes are eligible. Never pass localized NSError messages
/// (potentially including signed URLs or file paths) to a public surface.
enum TransferIssueLabel {
    static func network(_ code: URLError.Code?) -> String {
        switch code {
        case .timedOut: return tr("连接超时")
        case .networkConnectionLost: return tr("网络连接中断")
        case .notConnectedToInternet: return tr("网络未连接")
        case .cannotConnectToHost: return tr("无法连接服务器")
        case .cannotFindHost, .dnsLookupFailed: return tr("域名解析失败")
        case .dataNotAllowed, .internationalRoamingOff: return tr("当前网络受限")
        case .cancelled: return tr("系统已取消传输")
        case .backgroundSessionWasDisconnected: return tr("后台会话已断开")
        case .backgroundSessionInUseByAnotherProcess: return tr("后台会话正被使用")
        case .userAuthenticationRequired: return tr("需要登录")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return tr("安全连接失败")
        case .cannotWriteToFile: return tr("写入失败，请检查剩余空间。")
        case .cannotCreateFile, .cannotMoveFile: return tr("无法写入文件")
        case .dataLengthExceedsMaximum: return tr("文件超过大小上限")
        case .cannotDecodeContentData: return tr("文件返回不完整。")
        case .badServerResponse, .cannotParseResponse: return tr("服务器响应异常")
        default: return tr("网络异常")
        }
    }

    static func http(_ status: Int) -> String {
        switch status {
        case 401: return tr("需要登录")
        case 403: return tr("服务器拒绝访问")
        case 404, 410: return tr("资源不存在或已过期")
        case 408, 504: return tr("连接超时")
        case 412, 416: return tr("分段信息已失效")
        case 429: return tr("请求过于频繁")
        case 500...599: return tr("服务器暂时不可用")
        case 200...299: return tr("返回内容不是媒体")
        default: return tr("服务器响应异常")
        }
    }

    static func reason(for code: Int?) -> String? {
        guard let code else { return nil }
        if (400...599).contains(code) { return http(code) }
        guard code < 0 else { return nil }
        let urlError: URLError.Code? = URLError.Code(rawValue: code)
        return urlError.map { network($0) }
    }
}
