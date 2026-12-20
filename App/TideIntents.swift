import Foundation
import AppIntents
import Photos

enum TideOutput:String,AppEnum {
    case caption,title,body,source,links,json
    static var typeDisplayRepresentation:TypeDisplayRepresentation="输出内容"
    static var caseDisplayRepresentations:[Self:DisplayRepresentation]=[
        .caption:"标题和正文",.title:"仅标题",.body:"仅正文",
        .source:"作品链接",.links:"媒体链接",.json:"JSON"
    ]
}
enum TideSelection:String,AppEnum {
    case all,images,live,video
    static var typeDisplayRepresentation:TypeDisplayRepresentation="媒体类型"
    static var caseDisplayRepresentations:[Self:DisplayRepresentation]=[
        .all:"全部媒体",.images:"静态图片",.live:"实况照片",.video:"视频"
    ]
}

private enum IntentResolver {
    static func link(_ input:String)throws->URL {
        guard let url=Resolver.link(input) else {throw Problem("没有识别到有效链接")}
        return url
    }
    static func resolve(_ input:String)async throws->Post {
        let retries=Space.defaults.object(forKey:"retries") as? Int ?? 2
        let post=try await Resolver.resolve(link(input),retries:retries)
        try Task.checkCancellation()
        await MainActor.run {HistoryItem.record(post)}
        return post
    }
}

struct ImportLink:AppIntent {
    static var title:LocalizedStringResource="用拾流打开链接"
    static var supportedModes:IntentModes { .foreground(.immediate) }
    @Parameter(title:"分享内容") var link:String
    @MainActor func perform() async throws -> some IntentResult {
        Incoming.shared.url=try IntentResolver.link(link)
        return .result()
    }
}

struct ResolveTideLink:AppIntent {
    static var title:LocalizedStringResource="解析分享链接"
    static var description=IntentDescription("从分享文字识别作品，将选定内容返回给下一个动作。")
    @Parameter(title:"分享内容") var link:String
    @Parameter(title:"输出内容",default:.caption) var output:TideOutput
    func perform()async throws -> some IntentResult & ReturnsValue<String> {
        let post=try await IntentResolver.resolve(link)
        return .result(value:try ShortcutMedia.text(post,field:output.rawValue))
    }
}

struct QueueTideMedia:AppIntent {
    static var title:LocalizedStringResource="下载作品媒体"
    static var description=IntentDescription("按拾流中的偏好加入下载队列，返回新增任务数。")
    @Parameter(title:"分享内容") var link:String
    @Parameter(title:"媒体类型",default:.all) var selection:TideSelection
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<Int> {
        let post=try await IntentResolver.resolve(link)
        let config=Space.defaults
        let items=ShortcutMedia.select(post,kind:selection.rawValue,videoLimit:config.integer(forKey:"video"))
        guard !items.isEmpty else {throw Problem("作品中没有所选类型的媒体。")}
        let prepared=await PhotoInspector.prepared(items,site:post.site,preference:config.string(forKey:"photoPreference") ?? "AUTO")
        try Task.checkCancellation()
        let toAlbum=config.object(forKey:"album") as? Bool ?? true
        if toAlbum && PHPhotoLibrary.authorizationStatus(for:.addOnly) == .notDetermined {
            guard await Library.prepare() else{throw Problem("请在设置中允许添加照片，或关闭保存到相册。")}
        }
        let ids=Transfers.shared.enqueue(prepared,post:post,album:toAlbum,retries:config.object(forKey:"retries") as? Int ?? 2)
        return .result(value:ids.count)
    }
}

struct TideShortcuts:AppShortcutsProvider {
    static var appShortcuts:[AppShortcut] {
        AppShortcut(intent:ImportLink(),phrases:["用\(.applicationName)预览链接"],shortTitle:"预览链接",systemImageName:"eye")
        AppShortcut(intent:ResolveTideLink(),phrases:["用\(.applicationName)解析链接"],shortTitle:"解析分享链接",systemImageName:"link")
        AppShortcut(intent:QueueTideMedia(),phrases:["用\(.applicationName)下载作品"],shortTitle:"下载作品媒体",systemImageName:"arrow.down.circle")
    }
}
