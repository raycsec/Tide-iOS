import Foundation
import AppIntents
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
    static func resolve(_ input:String,captionOnly:Bool=false)async throws->Post {
        if captionOnly && input.utf8.count>WebLimits.metadataBytes {throw Problem("分享内容过长，请分批处理。")}
        let retries=Space.defaults.object(forKey:"retries") as? Int ?? 2
        let post:Post
        let url=try link(input)
        do {
            if captionOnly,WebLink.mediaKind(url) != nil {throw Problem("这篇作品没有文案。")}
            let initial=try await Resolver.resolve(url,retries:retries,preview:captionOnly,origin:"intent")
            if captionOnly {post=initial}
            else {post=try await ExpandedWeb.gallery(initial,enabled:Space.defaults.object(forKey:"web.gallery") as? Bool ?? true)}
        }
        catch {
            if !Task.isCancelled {RequestTrace.action("intent.failed",values:RequestTrace.error(error))}
            throw error
        }
        try Task.checkCancellation()
        // A text-only preview can omit deferred media and must not replace
        // a previously saved full gallery in the user's history.
        if !captionOnly {await HistoryItem.recordAsync(post,input:url)}
        return post
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct ImportLink:AppIntent {
    static let description=IntentDescription("打开单篇或批量预览，由你选择内容和规格。")
    static var title:LocalizedStringResource="用拾流打开链接"
    static var supportedModes:IntentModes { .foreground(.immediate) }
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @MainActor func perform() async throws -> some IntentResult {
        let input=await ShareLinks.scan([link])
        try Task.checkCancellation()
        guard input.first != nil else{throw Problem("没有识别到有效链接")}
        Incoming.shared.links=input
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
        let value=try ShortcutMedia.text(post,field:output.rawValue)
        let result:String
        switch output {
        case .caption,.title,.body:
            result=try CaptionExport.checked(title:"",caption:value)?.text ?? ""
        case .source,.links,.json:
            result=value
        }
        return .result(value:result)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct QueueTideMedia:LiveActivityIntent {
    static var title:LocalizedStringResource="下载作品媒体"
    static var description=IntentDescription("下载图片、实况或视频。多条链接可一起处理，返回新增任务数。")
    @Parameter(title:"分享内容",description:"作品网址，或含有网址的整段分享文字。") var link:String
    @Parameter(title:"媒体类型",description:"选择静态图片、实况照片、视频或全部媒体。",default:.all) var selection:TideSelection
    @MainActor func perform()async throws -> some IntentResult & ReturnsValue<Int> {
        let count=try await IntentResolver.download(link,selection:selection,intent:self)
        return .result(value:count)
    }
}

extension IntentResolver {
    @MainActor private static func photoChoice<I: AppIntent>(_ photos: [Resource], selection: TideSelection,
                                                            intent: I) async throws -> RedPhoto.Choice {
        guard let prompt = RedPhoto.Prompt(photos, kind: selection.rawValue) else { return .skip }
        let skip = IntentChoiceOption(title: "跳过这些图片")
        let preview = IntentChoiceOption(title: "保存预览图")
        let marked = IntentChoiceOption(title: "保存带水印图")
        var options = [skip]
        if prompt.previews > 0 { options.append(preview) }
        if prompt.watermarked > 0 { options.append(marked) }
        options.append(.cancel)
        let result = try await intent.requestChoice(between: options,
            dialog: "有 \(prompt.total) 张图片没有可用原图或高清版本。缺少所选版本的图片将跳过。")
        try Task.checkCancellation()
        if result == skip { return .skip }
        if result == preview { return .preview }
        if result == marked { return .watermarked }
        throw CancellationError()
    }
    @MainActor static func download<I:AppIntent>(_ text:String,selection:TideSelection,intent:I)async throws->Int {
        let input=await ShareLinks.scan([text])
        try Task.checkCancellation()
        guard let first=input.first else{throw Problem("没有识别到有效链接")}
        if input.multiple {
            let all=IntentChoiceOption(title:"全部处理")
            let one=IntentChoiceOption(title:"仅第一条")
            let choice=try await intent.requestChoice(between:[all,one,.cancel],
                dialog:"识别到 \(input.urls.count) 条链接，要下载哪些？")
            try Task.checkCancellation()
            if choice==all {return try await downloadBatch(input,selection:selection,intent:intent)}
            guard choice==one else{throw CancellationError()}
        }
        let post=try await resolve(first.absoluteString)
        let config=Space.defaults
        let decision = try await photoChoice(post.images, selection: selection, intent: intent)
        let items=ShortcutMedia.select(post,kind:selection.rawValue,videoLimit:config.integer(forKey:"video"),photoChoice:decision)
        if items.isEmpty, RedPhoto.Prompt(post.images, kind: selection.rawValue) != nil { return 0 }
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
        try await center.prepareForIntent()
        let candidates=unique(prepared,post:post,active:center.rows)
        let batch=await DownloadBatch.checked(candidates,post:post)
        try Task.checkCancellation()
        let keep=try await keepDuplicates(batch.duplicateCount,intent:intent)
        let waiting=unique(batch.selected(keepDuplicates:keep),post:post,active:center.rows)
        guard !waiting.isEmpty else{return 0}
        return center.enqueue(waiting,post:post,album:toAlbum,retries:config.object(forKey:"retries") as? Int ?? 2,
                              liveIntent:intent is QueueTideMedia).count
    }
    @MainActor static func downloadBatch<I:AppIntent>(_ input:ShareLinks,selection:TideSelection,intent:I)async throws->Int {
        let session=LinkBatchSession(input,origin:"intent")
        try await session.resolveForIntent()
        defer {Incoming.shared.recentBatch=session}
        let rows=session.board.chosen
        let media=BatchMedia(rawValue:selection.rawValue) ?? .all
        guard !rows.isEmpty else{throw Problem("解析失败，请在最近批量预览中重试。")}
        guard rows.contains(where:{($0.result?.count(media) ?? 0)>0}) else{throw Problem("作品中没有所选类型的媒体。")}
        let decision = try await photoChoice(rows.flatMap { $0.post?.images ?? [] }, selection: selection, intent: intent)
        let config=Space.defaults
        let toAlbum=config.object(forKey:"album") as? Bool ?? true
        if toAlbum {
            guard await Library.prepare() else{throw Problem("请在设置中允许添加照片，或关闭保存到相册。")}
        }
        try Task.checkCancellation()
        let center=Transfers.shared
        try await center.prepareForIntent()
        let handoff=DownloadHandoff()
        defer {handoff.end()}
        let plan=try await BatchDownload.prepare(rows,media:media,batch:session.key,active:center.rows,
            album:toAlbum,allowed:toAlbum,videoLimit:config.integer(forKey:"video"),
            format:config.string(forKey:"photoPreference") ?? "AUTO",retries:config.object(forKey:"retries") as? Int ?? 2,
            photoChoice:decision)
        let keep=try await keepDuplicates(plan.duplicates.count,intent:intent)
        try Task.checkCancellation()
        let tasks=plan.confirmed(keep:keep,queue:center.rows)
        guard !tasks.isEmpty else{return 0}
        let indices=Set(tasks.compactMap{$0.linkNumber.map{$0-1}})
        let title=indices.count==1 ? tasks[0].title:fmt("%ld 个作品",indices.count)
        let lead=tasks[0].linkNumber.flatMap{n in rows.first{$0.id==n-1}?.post}
        let ids=center.enqueuePrepared(tasks,title:title,liveIntent:intent is QueueTideMedia,coverPost:lead)
        session.submitted(indices)
        RequestTrace.action("batch.intent",values:["batch_id":session.key,"queued":String(ids.count),
            "failed":String(session.board.failed.count)])
        return ids.count
    }
    @MainActor static func keepDuplicates<I:AppIntent>(_ count:Int,intent:I)async throws->Bool {
        try Task.checkCancellation()
        var keep=false
        if count>0 {
            let skip=IntentChoiceOption(title:"仅下载非重复项")
            let all=IntentChoiceOption(title:"保留重复项并下载全部")
            let choice=try await intent.requestChoice(between:[skip,all,.cancel],
                dialog:"相册中已有 \(count) 项，如何下载？")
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
        let input=Root.clipboardParts().joined(separator:"\n")
        guard !input.isEmpty else{throw Problem("剪贴板中没有可用文字")}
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
        try await Transfers.shared.prepareForIntent()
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
        try await center.prepareForIntent()
        guard let failure=Transfer.latestRetryCandidate(in:center.rows) else{return .result(value:0)}
        if let source=failure.source {
            let post=Post(source:source,site:failure.site,title:failure.title)
            let batch=await DownloadBatch.checked([failure.asset],post:post)
            let keep=try await IntentResolver.keepDuplicates(batch.duplicateCount,intent:self)
            guard !batch.selected(keepDuplicates:keep).isEmpty else{return .result(value:0)}
        }
        guard Transfer.latestRetryCandidate(in:center.rows,matching:failure) != nil else{return .result(value:0)}
        return .result(value:center.retryConfirmed([failure],liveIntent:true))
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
        let post=try await IntentResolver.resolve(link,captionOnly:true)
        guard post.hasCaption,let file=try CaptionExport.checked(title:"",caption:post.caption) else{
            throw Problem("这篇作品没有文案。")
        }
        let caption=file.text
        try Task.checkCancellation()
        UIPasteboard.general.string=caption
        return .result(value:caption)
    }
}

extension IntentResolver {
    // Keep only the text and stable work identity between jobs. A large
    // gallery can otherwise leave thousands of media references per link.
    private struct CaptionPart:Sendable {
        let key:String
        let title:String
        let caption:String
        let limited:Bool

        init?(_ post:Post) {
            guard post.hasCaption else{return nil}
            let identity=Post(source:post.source,site:post.site,title:post.title)
            key=HistoryFavorites.key(HistoryItem(identity))
            title=post.generatedTitle==true ? tr("文案"):post.title
            caption=post.caption
            limited=post.captionLimited==true
        }
    }

    static func captionFile(_ input:String)async throws->CaptionExport {
        try Task.checkCancellation()
        let limit=32
        guard input.utf8.count<=WebLimits.metadataBytes else{throw Problem("分享内容过长，请分批处理。")}
        let links=await ShareLinks.scan([input])
        try Task.checkCancellation()
        guard !links.urls.isEmpty else{throw Problem("没有识别到有效链接")}
        guard links.urls.count<=limit else{throw Problem(fmt("每次最多导出 %ld 条链接的文案，请分批处理。",limit))}
        let retries=Space.defaults.object(forKey:"retries") as? Int ?? 2
        let results:[CaptionPart?]=try await WebConcurrency.ordered(links.urls,workers:min(3,WebConcurrency.workers)) { url in
            guard WebLink.mediaKind(url)==nil else{return nil}
            do {
                let post=try await Resolver.resolve(url,retries:retries,preview:true,origin:"intent.caption")
                try Task.checkCancellation()
                return CaptionPart(post)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || !links.multiple {throw error}
                return nil
            }
        }
        try Task.checkCancellation()
        var seen=Set<String>()
        let ready=results.compactMap{$0}.filter{seen.insert($0.key).inserted}
        guard let first=ready.first,let export=try CaptionExport.checked(
            title:ready.contains(where: { $0.limited }) ? tr("部分文案"):(ready.count==1 ? first.title:tr("所选文案")),captions:ready.lazy.map(\.caption)
        ) else{throw Problem(links.multiple ? "没有可导出的文案。":"这篇作品没有文案。")}
        return export
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct ExportTideCaptions:AppIntent {
    static let title:LocalizedStringResource="导出作品文案"
    static let description=IntentDescription("按链接顺序将可用文案合并为一个 TXT 文件。")
    @Parameter(title:"分享内容",description:"一条或多条链接，也可以是整段分享文字。") var link:String
    func perform()async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let export=try await IntentResolver.captionFile(link)
        let file=IntentFile(data:export.data,filename:export.filename,type:.plainText)
        try Task.checkCancellation()
        return .result(value:file)
    }
}

#if !(DEBUG && targetEnvironment(simulator) && TIDE_OLDER_SIM)
@AppIntent(.tool)
#endif
struct CollectTideLinks:AppIntent {
    static let title:LocalizedStringResource="提取链接列表"
    static let description=IntentDescription("从分享文字中提取所有链接，按原顺序去重并返回列表。全程离线。")
    @Parameter(title:"分享内容",description:"一条或多条链接，也可以是整段分享文字。") var link:String
    func perform()async throws -> some IntentResult & ReturnsValue<[String]> {
        let matches=await ShareLinks.scan([link])
        try Task.checkCancellation()
        RequestTrace.action("intent.links",values:["count":String(matches.urls.count),"repeated":String(matches.repeats)])
        return .result(value:matches.urls.map(\.absoluteString))
    }
}

struct TideShortcuts:AppShortcutsProvider {
    static var appShortcuts:[AppShortcut] {
        AppShortcut(intent:ImportLink(),phrases:["用\(.applicationName)预览链接"],shortTitle:"预览链接",systemImageName:"eye")
        AppShortcut(intent:CollectTideLinks(),phrases:["用\(.applicationName)提取链接列表"],shortTitle:"提取链接列表",systemImageName:"list.bullet")
        AppShortcut(intent:ResolveTideLink(),phrases:["用\(.applicationName)解析链接"],shortTitle:"解析分享链接",systemImageName:"link")
        AppShortcut(intent:QueueTideMedia(),phrases:["用\(.applicationName)下载作品"],shortTitle:"下载作品媒体",systemImageName:"arrow.down.circle")

        AppShortcut(intent:CopyTideCaption(),phrases:["用\(.applicationName)复制作品文案"],shortTitle:"复制作品文案",systemImageName:"doc.on.doc")
        AppShortcut(intent:ExportTideCaptions(),phrases:["用\(.applicationName)导出作品文案"],shortTitle:"导出作品文案",systemImageName:"arrow.down.doc")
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
                Text("用拾流导出作品文案")
                Text("查看拾流下载进度")
            }
            Section {
                guide("预览链接","eye","多条链接会并行解析，确认后下载。")
                guide("提取链接列表","list.bullet","离线提取并去重，返回链接列表。")
                guide("解析分享链接","link","返回文案、链接或 JSON。")
                guide("下载作品媒体","arrow.down.circle","支持多条链接，按偏好下载图片、实况或视频。")
                guide("复制作品文案","doc.on.doc","复制并返回标题和正文。")
                guide("导出作品文案","arrow.down.doc","连接“存储文件”动作保存 TXT，支持同时处理多条链接。")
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

