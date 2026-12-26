import SwiftUI

struct WebTools:View {
    let post:Post
    let info:WebSummary
    @Binding var busy:Bool
    @Binding var scanning:Bool
    let apply:(Post)->Void
    let automatic:Bool
    @State private var browsing=false
    @AppStorage("web.render",store:Space.defaults) private var render=true
    @AppStorage("web.gallery",store:Space.defaults) private var gallery=true
    @State private var task:Task<Void,Never>?
    @State private var status=""
    @State private var finished=0
    @State private var total=0
    @State private var generation=UUID()

    private var statusLine:String {
        if !status.isEmpty {return status}
        var notes=[String]()
        if info.expanded {notes.append(tr("已扫关联页"))}
        if info.dynamic {notes.append(tr("已扫动态内容"))}
        if info.omitted>0 {notes.append(fmt("%ld 个引用未载入",info.omitted))}
        return notes.joined(separator:" · ")
    }

    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                if scanning {
                    ProgressView().controlSize(.small)
                    Text(total>0 ? "\(finished) / \(total)":tr("正在扫描…")).font(.subheadline.monospacedDigit())
                    Spacer()
                    Button("停止"){cancel()}
                } else {
                    Button("动态扫描",systemImage:"viewfinder"){run(.silent)}
                    Spacer()
                    Menu {
                        if !info.expanded && !info.related.isEmpty {
                            Button(fmt("扫描同目录 %ld 页",info.related.count),systemImage:"square.stack.3d.up"){run(.related)}
                        }
                        Button("手动浏览网页",systemImage:"safari"){browsing=true}
                        Button("核对链接",systemImage:"checkmark.circle"){run(.verify)}
                            .disabled(post.images.isEmpty && post.videos.isEmpty)
                        Button("复制媒体链接",systemImage:"doc.on.doc"){
                            UIPasteboard.general.string=try? ShortcutMedia.text(post,field:"links")
                            status=tr("媒体链接已复制")
                        }.disabled(post.images.isEmpty && post.videos.isEmpty)
                    } label:{
                        HStack(spacing:5){Text("扫描选项");Image(systemName:"chevron.down").font(.caption.bold())}
                            .frame(minHeight:44)
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            if busy && total>0 {ProgressView(value:Double(finished),total:Double(total))}
            if !statusLine.isEmpty {Text(statusLine).font(.footnote).foregroundStyle(.secondary)}
            if info.protectedStreams>0 {
                Label(fmt("已跳过 %ld 个受保护或不支持的流",info.protectedStreams),systemImage:"lock")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if info.unresolvedStreams>0 {
                Text(fmt("%ld 个播放列表暂不可下载",info.unresolvedStreams)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented:$browsing) {WebReader(url:post.source){items in run(.rendered(items))}}
        .task(id:post.id){
            guard automatic,!info.dynamic,!scanning,WebLink.isPublic(post.source) else{return}
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-TideUITest"){return}
            #endif
            if render {run(.silent)}
            else if info.hasPending || (gallery && info.linkedGallery != nil && !info.expanded) {run(.staticOnly)}
        }
        .onDisappear{if scanning {cancel()}}
    }

    private enum Operation {
        case verify,related,silent,staticOnly,rendered([RenderedMedia.Item])
        var name:String {
            switch self {
            case .verify:return "web.verify"
            case .related:return "web.related"
            case .silent:return "web.dynamic"
            case .staticOnly:return "web.static"
            case .rendered:return "web.rendered"
            }
        }
    }
    private func cancel(){
        generation=UUID();task?.cancel();task=nil;busy=false;scanning=false;status=""
    }
    private func run(_ operation:Operation){
        guard !scanning else{return}
        let ticket=UUID()
        generation=ticket
        // An additive pass never blocks selecting or downloading results.
        if case .verify=operation {busy=true}
        scanning=true;total=0;finished=0;status=""
        task=Task { @MainActor in
            defer{if ticket==generation {busy=false;scanning=false;task=nil}}
            #if MAIN_APP
            let handoff=DownloadHandoff()
            defer{handoff.end()}
            #endif
            let start=RequestTrace.now
            let trace=post.id
            await RequestTrace.$current.withValue(trace) { @MainActor in
                RequestTrace.action(operation.name+".start",values:RequestTrace.result(post))
                do{
                    let result:Post
                    switch operation {
                    case .verify:
                        let checked=try await ExpandedWeb.verify(post){done,max in
                            await MainActor.run {
                                guard generation==ticket else{return}
                                finished=done;total=max
                            }
                        }
                        guard !Task.isCancelled,generation==ticket else{return}
                        result=checked.post
                        status=fmt("已移除 %ld 个失效地址",checked.removed)
                        if checked.unknown>0 {status+=" · "+fmt("%ld 个待确认",checked.unknown)}
                    case .staticOnly,.silent:
                        let headless:RenderedPage?
                        if case .silent=operation {headless=RenderedPage(post.source,automatic:true)}
                        else {headless=nil}
                        defer{headless?.view.stopLoading()}
                        let first=try await ExpandedWeb.supplement(post){frame in
                            await MainActor.run {
                                if !Task.isCancelled,generation==ticket {apply(frame)}
                            }
                        }
                        guard !Task.isCancelled,generation==ticket else{return}
                        if info.hasPending {apply(first)}
                        let supplemented=try await ExpandedWeb.gallery(first,enabled:gallery)
                        guard !Task.isCancelled,generation==ticket else{return}
                        if supplemented.images.count != first.images.count || supplemented.videos.count != first.videos.count {
                            apply(supplemented)
                        }
                        var latest=supplemented
                        if let headless {
                            _=try await RenderedPage.silent(post.source,using:headless){items in
                                let next=try await RenderedMedia.merge(items,into:latest)
                                guard !Task.isCancelled,generation==ticket else{throw CancellationError()}
                                latest=next
                                apply(next)
                            }
                            latest.webScan?.dynamic=true
                        }
                        result=latest
                    case .related:result=try await ExpandedWeb.related(post)
                    case .rendered(let items):result=try await RenderedMedia.merge(items,into:post)
                    }
                    guard !Task.isCancelled,generation==ticket else{return}
                    if case .silent=operation,
                       result.images.count==post.images.count && result.clipGroups.count==post.clipGroups.count {
                        status=""
                    }else if status.isEmpty {
                        let photos=max(0,result.images.count-post.images.count)
                        let movies=max(0,result.clipGroups.count-post.clipGroups.count)
                        status=photos+movies==0 ? tr("未发现新媒体"):fmt("新增 %ld 张图片 · %ld 段视频",photos,movies)
                    }
                    DiagnosticLog.record(.resolved,elapsedMS:RequestTrace.elapsed(start),trace:trace,
                        fields:RequestTrace.result(result).merging(["stage":operation.name]){$1})
                    apply(result)
                }catch{
                    if !Task.isCancelled {
                        DiagnosticLog.record(.resolveWarning,code:(error as NSError).code,elapsedMS:RequestTrace.elapsed(start),
                            trace:trace,fields:RequestTrace.error(error).merging(["stage":operation.name]){$1})
                        status=tr("动态扫描未完成，可重试。")
                    }
                }
            }
        }
    }
}

struct ClipSelection {
    var selected=Set<String>()
    var choices=[String:UUID]()
    var facts=[UUID:WebMovieInfo]()
    func inspected(_ group:ClipGroup)->ClipGroup {
        ClipGroup(id:group.id,choices:group.choices.map{facts[$0.id]?.applying(to:$0) ?? $0})
    }
    func choice(_ group:ClipGroup)->Resource? {
        inspected(group).preferred(limit:Space.defaults.integer(forKey:"video"),manual:choices[group.id])
    }
    func items(_ groups:[ClipGroup])->[Resource] {
        groups.filter{selected.contains($0.id)}.compactMap(choice)
    }
    mutating func toggle(_ id:String){
        if !selected.insert(id).inserted {selected.remove(id)}
    }
}

struct WebMovies:View {
    let groups:[ClipGroup]
    let source:URL
    var site: Site = .web
    let history:Bool
    @Binding var selection:ClipSelection
    let play:(Resource)->Void
    @State private var sheet:ClipGroup?
    private var all:Bool {selection.selected.count==groups.count}
    var body:some View {
        LazyVStack(alignment:.leading,spacing:12){
            HStack{
                Text("视频").font(.headline)
                Text("\(selection.selected.count) / \(groups.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(all ? tr("取消全选"):tr("全选")){selection.selected=all ? []:Set(groups.map(\.id))}
            }
            ForEach(groups.enumerated(),id:\.element.id){index,group in
                if let video=selection.choice(group) {clip(group,index:index,video:video)}
            }
        }
        .sheet(item:$sheet){group in
            NavigationStack {
                List(selection.inspected(group).choices){item in
                    Button {
                        selection.choices[group.id]=item.id
                        sheet=nil
                    } label:{
                        HStack{
                            VStack(alignment:.leading,spacing:5){
                                Text(item.quality).font(.body.weight(.medium))
                                if item.stream==nil {FileSizeText(sources:item.fileComponents,site:site).font(.caption).foregroundStyle(.secondary)}
                            }
                            Spacer()
                            if selection.choice(group)?.id==item.id {Image(systemName:"checkmark").foregroundStyle(Color.tide)}
                        }.contentShape(.rect).padding(.vertical,5)
                    }.buttonStyle(.plain)
                }.navigationTitle("视频规格").navigationBarTitleDisplayMode(.inline)
                    .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){sheet=nil}}}
            }.presentationDetents([.medium,.large])
        }
    }
    private func clip(_ group:ClipGroup,index:Int,video:Resource)->some View {
        let selected=selection.selected.contains(group.id)
        let name=video.stream?.master?.lastPathComponent ?? video.urls.first?.lastPathComponent ?? ""
        return VStack(alignment:.leading,spacing:8){
            HStack(spacing:12){
                Button{play(video)}label:{
                    ZStack{
                        Color.well
                        MediaThumbnail(source:PreviewSource(video,site:site,source:source),postCover:index == 0)
                        Image(systemName:"play.fill").foregroundStyle(.white).frame(width:36,height:36)
                            .background(.black.opacity(0.5),in:Circle())
                    }.frame(width:94,height:72).clipShape(.rect(cornerRadius:13))
                }.buttonStyle(.plain).accessibilityLabel("播放")
                VStack(alignment:.leading,spacing:5){
                    Text(name.isEmpty ? fmt("视频 %ld",index+1):name).font(.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                    if video.stream==nil {
                        PreviewFileSize(source:PreviewSource(video,site:site,source:source)).font(.caption).foregroundStyle(.secondary)
                    }else{Text("分片视频").font(.caption).foregroundStyle(.secondary)}
                }
                Spacer(minLength:0)
                Button{selection.toggle(group.id)}label:{
                    Image(systemName:selected ? "checkmark.circle.fill":"circle")
                        .font(.title2).foregroundStyle(selected ? Color.switchTrack:Color.secondary)
                        .frame(width:44,height:48)
                }.accessibilityLabel(selected ? tr("取消选择"):tr("选择视频"))
            }
            HStack(spacing:8){
                if group.choices.count>1 {
                    Button{sheet=group} label:{
                        Label(video.quality,systemImage:"slider.horizontal.3").lineLimit(2).multilineTextAlignment(.leading)
                            .frame(minHeight:44)
                    }
                } else {
                    Text(video.quality).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength:4)
                if let url=video.urls.first {CopyLinkButton(url:url,compact:true)}
            }.font(.footnote.weight(.medium))
        }
        .padding(.horizontal,14).padding(.top,14).padding(.bottom,4)
        .background(Color.surface,in:.rect(cornerRadius:20))
        .task(id:group.id){
            guard !history else{return}
            let rows = group.choices.prefix(8).filter { $0.stream == nil && selection.facts[$0.id] == nil }
            if !rows.isEmpty {
                let sourceSite = site
                let metadata=try? await WebConcurrency.ordered(rows,workers:min(3, WebConcurrency.workers)){item in
                    (item.id,await WebMovieInfo.inspect(item, site: sourceSite))
                }
                guard !Task.isCancelled else{return}
                if let metadata {
                    for (id,value) in metadata {if let value {selection.facts[id]=value}}
                }
            }
        }
        .task(id:video.id){
            guard !history else{return}
            if !(await PreviewSource(video,site:site,source:source).hasLocalMedia()) {
                await ForegroundPlan.prepare(video,site:site)
            }
        }
    }
}
