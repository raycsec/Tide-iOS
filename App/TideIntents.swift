import Foundation
import AppIntents
import Photos
import SwiftUI
import UIKit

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

enum IntentResolver {
    static func link(_ input:String)throws->URL {
        guard let url=Resolver.link(input) else {throw Problem("没有识别到有效链接")}
        return url
    }
    static func resolve(_ input:String)async throws->Post {
        let retries=Space.defaults.object(forKey:"retries") as? Int ?? 2
        DiagnosticLog.record(.resolve)
        let post:Post
        let url=try link(input)
        do {
            let initial=try await Resolver.resolve(url,retries:retries)
            post=try await ExpandedWeb.gallery(initial,enabled:Space.defaults.object(forKey:"web.gallery") as? Bool ?? true)
        }
        catch {
            if !Task.isCancelled {DiagnosticLog.record(.resolveFailed,code:(error as? URLError)?.code.rawValue)}
            throw error
        }
        try Task.checkCancellation()
        await MainActor.run {HistoryItem.record(post,input:url)}
        return post
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct ImportLink:AppIntent {
    static let description=IntentDescription("在拾流打开作品预览，由用户选择项目和规格。不会开始下载。")
    static var title:LocalizedStringResource="用拾流打开链接"
    static var supportedModes:IntentModes { .foreground(.immediate) }
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @MainActor func perform() async throws -> some IntentResult {
        Incoming.shared.url=try IntentResolver.link(link)
        return .result()
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct ResolveTideLink:AppIntent {
    static var title:LocalizedStringResource="解析分享链接"
    static var description=IntentDescription("从分享文字识别作品，将选定内容返回给下一个动作。")
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @Parameter(title:"输出内容",description:"返回标题、正文、两者合并的文案、作品链接、媒体链接或完整 JSON。",default:.caption) var output:TideOutput
    func perform()async throws -> some IntentResult & ReturnsValue<String> {
        let post=try await IntentResolver.resolve(link)
        return .result(value:try ShortcutMedia.text(post,field:output.rawValue))
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct QueueTideMedia:LiveActivityIntent {
    static var title:LocalizedStringResource="下载作品媒体"
    static var description=IntentDescription("从分享链接直接下载图片、实况、视频或全部媒体。按偏好排队，返回新增任务数。")
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @Parameter(title:"媒体类型",description:"选择静态图片、实况照片、视频或全部媒体。",default:.all) var selection:TideSelection
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<Int> {
        let count=try await IntentResolver.download(link,selection:selection,intent:self)
        return .result(value:count)
    }
}

extension IntentResolver {
    @MainActor static func download<I:AppIntent>(_ text:String,selection:TideSelection,intent:I)async throws->Int {
        let post=try await resolve(text)
        let config=Space.defaults
        let items=ShortcutMedia.select(post,kind:selection.rawValue,videoLimit:config.integer(forKey:"video"))
        guard !items.isEmpty else {throw Problem("作品中没有所选类型的媒体。")}
        if let video=items.first(where:{$0.kind == .video}){
            Task {await ForegroundPlan.prepare(video,site:post.site)}
        }
        let handoff=DownloadHandoff()
        defer {handoff.end()}
        let prepared=await PhotoInspector.prepared(items,site:post.site,preference:config.string(forKey:"photoPreference") ?? "AUTO")
        try Task.checkCancellation()
        let toAlbum=config.object(forKey:"album") as? Bool ?? true
        if toAlbum {
            guard await Library.prepare() else{throw Problem("请在设置中允许添加照片，或关闭保存到相册。")}
        }
        let center=Transfers.shared
        let candidates=unique(prepared,post:post,active:center.rows)
        let batch=await DownloadBatch.checked(candidates,post:post)
        try Task.checkCancellation()
        let keep=try await keepDuplicates(batch,intent:intent)
        let waiting=unique(batch.selected(keepDuplicates:keep),post:post,active:center.rows)
        guard !waiting.isEmpty else{return 0}
        return center.enqueue(waiting,post:post,album:toAlbum,retries:config.object(forKey:"retries") as? Int ?? 2,
                              liveIntent:intent is QueueTideMedia).count
    }
    @MainActor static func keepDuplicates<I:AppIntent>(_ batch:DownloadBatch,intent:I)async throws->Bool {
        try Task.checkCancellation()
        var keep=false
        if !batch.duplicates.isEmpty {
            let skip=IntentChoiceOption(title:"仅下载非重复项")
            let all=IntentChoiceOption(title:"保留重复项并下载全部")
            let choice=try await intent.requestChoice(between:[skip,all,.cancel],
                dialog:"相册中已有 \(batch.duplicateCount) 项，如何下载？")
            guard choice==skip || choice==all else{throw CancellationError()}
            keep=choice==all
        }
        try Task.checkCancellation()
        return keep
    }
    static func unique(_ items:[Resource],post:Post,active:[Transfer])->[Resource] {
        DownloadBatch.available(items,post:post,queue:active)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct ClipboardDownload:AppIntent {
    static let title:LocalizedStringResource="下载剪贴板链接"
    static let description=IntentDescription("用户要求下载剪贴板中的链接时，打开拾流，读取分享文字并将所选媒体加入队列。返回新增任务数。")
    static var supportedModes:IntentModes { .foreground(.immediate) }
    @Parameter(title:"媒体类型",description:"选择静态图片、实况照片、视频或全部媒体。",default:.all) var selection:TideSelection
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<Int> {
        await LaunchAccess.request()
        try Task.checkCancellation()
        let paste=UIPasteboard.general
        guard let input=paste.string ?? paste.url?.absoluteString else {throw Problem("剪贴板中没有可用文字")}
        let count=try await IntentResolver.download(input,selection:selection,intent:self)
        return .result(value:count)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct DownloadStatus:AppIntent {
    static let title:LocalizedStringResource="查询下载进度"
    static let description=IntentDescription("查询进行中、已暂停、已完成和失败的任务数。")
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<String> {
        let rows=Transfers.shared.rows
        let completed=Transfer.deduplicated(rows.filter{!$0.active && $0.phase != .paused})
        let result=fmt("进行中 %ld，已暂停 %ld，已完成 %ld，失败 %ld",rows.filter(\.active).count,
                       rows.filter(\.canResume).count,completed.filter{$0.phase == .finished}.count,completed.filter{$0.phase == .failed}.count)
        return .result(value:result)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct RetryLastDownload:LiveActivityIntent {
    static let title:LocalizedStringResource="重试最近失败的下载"
    static let description=IntentDescription("重试最近一项失败的下载。已有相同任务运行时跳过，返回重试数量。")
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<Int> {
        let center=Transfers.shared
        let occupied=Set(center.rows.lazy.filter{$0.active || $0.canResume}.map(\.contentIdentity))
        let candidates=Transfer.deduplicated(center.rows.filter{!$0.active && !$0.canResume})
        guard let failure=candidates.first(where:{$0.phase == .failed && !occupied.contains($0.contentIdentity)}) else{return .result(value:0)}
        if let source=failure.source {
            let post=Post(source:source,site:failure.site,title:failure.title)
            let batch=await DownloadBatch.checked([failure.asset],post:post)
            let keep=try await IntentResolver.keepDuplicates(batch,intent:self)
            guard !batch.selected(keepDuplicates:keep).isEmpty else{return .result(value:0)}
        }
        guard center.rows.contains(where:{$0.generation==failure.generation && $0.phase == .failed}),
              !center.rows.contains(where:{($0.active || $0.canResume || $0.phase == .finished) && $0.contentIdentity==failure.contentIdentity})
        else{return .result(value:0)}
        center.retry(failure,liveIntent:true)
        return .result(value:1)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct CopyTideCaption:AppIntent {
    static let title:LocalizedStringResource="复制作品文案"
    static let description=IntentDescription("从作品链接提取标题和正文，复制到剪贴板并把文案原文返回给 Siri 或下一步。")
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<String> {
        let post=try await IntentResolver.resolve(link)
        let caption=post.caption.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !caption.isEmpty else{throw Problem("这篇作品没有文案。")}
        try Task.checkCancellation()
        UIPasteboard.general.string=caption
        return .result(value:caption)
    }
}

struct TideShortcuts:AppShortcutsProvider {
    static var appShortcuts:[AppShortcut] {
        AppShortcut(intent:ImportLink(),phrases:["用\(.applicationName)预览链接"],shortTitle:"预览链接",systemImageName:"eye")
        AppShortcut(intent:ResolveTideLink(),phrases:["用\(.applicationName)解析链接"],shortTitle:"解析分享链接",systemImageName:"link")
        AppShortcut(intent:QueueTideMedia(),phrases:["用\(.applicationName)下载作品"],shortTitle:"下载作品媒体",systemImageName:"arrow.down.circle")

        AppShortcut(intent:CopyTideCaption(),phrases:["用\(.applicationName)复制作品文案"],shortTitle:"复制作品文案",systemImageName:"doc.on.doc")
        AppShortcut(intent:ClipboardDownload(),phrases:["用\(.applicationName)下载剪贴板链接"],shortTitle:"下载剪贴板链接",systemImageName:"doc.on.clipboard")
        AppShortcut(intent:DownloadStatus(),phrases:["查看\(.applicationName)下载进度"],shortTitle:"查询下载进度",systemImageName:"list.bullet")
        AppShortcut(intent:RetryLastDownload(),phrases:["用\(.applicationName)重试下载"],shortTitle:"重试最近失败的下载",systemImageName:"arrow.clockwise")
    }
}

struct AutomationGuide:View {
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        List {
            Section {
                ShortcutsLink()
                    .shortcutsLinkStyle(scheme == .dark ? .dark:.light)
                    .frame(maxWidth:.infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top:4,leading:8,bottom:4,trailing:8))
            }
            Section("试着对 Siri 说"){
                Text("用拾流下载剪贴板链接")
                Text("用拾流复制作品文案")
                Text("查看拾流下载进度")
            }
            Section {
                guide("预览链接","eye","选择内容和规格。")
                guide("解析分享链接","link","返回文案、链接或 JSON。")
                guide("下载作品媒体","arrow.down.circle","按偏好下载图片、实况或视频。")
                guide("复制作品文案","doc.on.doc","复制并返回标题和正文。")
                guide("下载剪贴板链接","doc.on.clipboard","从剪贴板读取分享链接。")
                guide("查询下载进度","list.bullet","返回各状态的任务数。")
                guide("重试最近失败的下载","arrow.clockwise","重试上次失败的任务。")
            } header:{Text("快捷指令动作")} footer:{
                Text("Siri 功能因设备、语言和地区而异。")
            }
        }.navigationTitle("Siri 与快捷指令").navigationBarTitleDisplayMode(.inline)
    }
    private func guide(_ title:LocalizedStringKey,_ symbol:String,_ note:LocalizedStringKey)->some View {
        Label {VStack(alignment:.leading,spacing:4){
            Text(title)
            Text(note).font(.footnote).foregroundStyle(.secondary)
        }} icon:{Image(systemName:symbol).foregroundStyle(Color.tide)}
    }
}

