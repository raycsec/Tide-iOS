import SwiftUI
import UIKit

/// Reused from the main app, a Shortcut opening its preview and the share sheet.
/// A row opens the regular media picker so manual quality choices remain available.
struct BatchReview:View {
    @ObservedObject var session:LinkBatchSession
    let center:Transfers
    let close:()->Void
    @Environment(\.shareSubmission) private var shareSubmission
    @Environment(\.downloadQueueReady) private var downloadQueueReady
    let onSubmit:([UUID])->Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var detail:BatchLink?
    // Text is exported directly. It is never a media transfer or a fallback
    // for a request to download a particular image or video format.
    @State private var media:BatchMedia? = .all
    @State private var captionExport:CaptionExport?
    @State private var onlyFailed=false
    @State private var search=""
    #if MAIN_APP
    @State private var depth=ListDepth()
    #endif
    @State private var editing:BatchLink?
    @State private var corrected=""
    @State private var message=""
    @State private var preparing=false
    @State private var preparingCaptions=false
    @State private var prepareTask:Task<Void,Never>?
    @State private var confirmation:BatchDownload?
    @State private var limitedPhotos: LimitedPhotoQuestion?
    @AppStorage("album",store:Space.defaults) private var toAlbum=true
    @AppStorage("photoPreference",store:Space.defaults) private var format="AUTO"
    @AppStorage("video",store:Space.defaults) private var videoLimit=0
    @AppStorage("retries",store:Space.defaults) private var retries=2

    private var board:BatchBoard {session.board}
    private var canRetry:Bool {!session.running && !preparing}
    private var explanation:String {
        if session.running {return fmt("正在解析 %ld / %ld",board.done,board.rows.count)}
        let failed=board.failed.count
        var text=fmt("已解析 %ld 项",board.selectableCount)
        if failed>0 {text+=" · "+fmt("失败 %ld 项",failed)}
        let repeated=board.duplicateCount+session.input.repeats
        if repeated>0 {text+=" · "+MediaText.repeats(repeated)}
        return text
    }

    var body:some View {
        searchableList
            .navigationTitle("批量预览").navigationBarTitleDisplayMode(.inline)
            .toolbar {toolbar}
            .safeAreaBar(edge:.bottom,spacing:0){actions}
            .captionExporter($captionExport,message:$message)
            .limitedPhotoAlert($limitedPhotos)
            .onAppear {session.appear()}
            #if DEBUG && MAIN_APP && targetEnvironment(simulator)
            .task {
                guard session.origin=="fixture",ProcessInfo.processInfo.arguments.contains("-LinkBatchProbe") else{return}
                // The screenshot helper waits for the sheet and its media,
                // not just for a nonempty screenshot of the home screen.
                if let post=board.rows.first?.post,let item=post.images.first {
                    _ = await ActivityArtwork.read(item,site:post.site)
                }
                guard !Task.isCancelled else{return}
                try? Data([1]).write(to:URL.documentsDirectory.appendingPathComponent("batch-ready"),options:.atomic)
            }
            #endif
            .onChange(of:board.failed.isEmpty) {_,empty in if empty {onlyFailed=false}}
            .onChange(of:downloadQueueReady) { _,ready in
                if !ready {
                    if !preparingCaptions {cancelPreparation()}
                    confirmation=nil
                }
            }
            .onDisappear {
                if detail==nil && captionExport==nil {cancelPreparation();session.stop()}
            }
            .interactiveDismissDisabled(preparing || captionExport != nil)
            .sheet(item:$detail){ row in
                if let post=row.post {
                    NavigationStack {
                        Detail(post:post,center:center,input:row.url,onRefresh:{new in
                            session.replacePreview(row.id,post:new)
                        }) {ids in
                            detail=nil
                            session.submitted([row.id])
                            finish(ids)
                        }
                    }
                }
            }
            .alert("修改链接",isPresented:Binding(get:{editing != nil},set:{if !$0 {editing=nil}}),presenting:editing){row in
                TextField("分享链接",text:$corrected).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().keyboardType(.URL)
                Button("重新解析"){correct(row.id)}
                Button("取消",role:.cancel){}
            }
            .alert(message,isPresented:Binding(get:{!message.isEmpty},set:{if !$0 {message=""}})){
                Button("完成",role:.cancel){}
            }
            .confirmationDialog(
                Text(confirmation?.needsPermission==true ? tr("没有相册写入权限"):fmt("相册中已有 %ld 项",confirmation?.duplicates.count ?? 0)),
                isPresented:Binding(get:{confirmation != nil},set:{if !$0 {confirmation=nil}}),
                titleVisibility:.visible,presenting:confirmation
            ){ plan in
                if plan.duplicates.isEmpty {
                    Button(ShareAccess.localAction){commit(plan,keep:true)}
                }else{
                    Button(plan.newCount==0 ? tr("跳过全部"):fmt("仅下载非重复项（%ld）",plan.newCount)){commit(plan,keep:false)}
                    Button(fmt("保留重复项并下载全部（%ld）",plan.tasks.count)){commit(plan,keep:true)}
                }
                Button("取消",role:.cancel){}
            } message:{plan in
                if plan.needsPermission {Text(ShareAccess.localNotice)}
            }
    }

    @ViewBuilder private var searchableList:some View {
        if board.rows.count>=12 {
            list.searchable(text:$search,placement:.navigationBarDrawer(displayMode:.automatic),prompt:"搜索序号、标题或平台")
                .scrollDismissesKeyboard(.interactively)
        }else{list}
    }
    private var list:some View {
        let shown=board.visible(onlyFailed:onlyFailed,query:search)
        let narrow = !search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let available=shown.filter(\.selectable)
        return List {
            Section {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Text(explanation).font(.subheadline.weight(.medium)).monospacedDigit()
                        Spacer(minLength:4)
                        if session.running {
                            Button("停止"){session.stop()}.buttonStyle(.borderless)
                                .accessibilityIdentifier("batch.stop")
                        } else if !board.pending.isEmpty {
                            Button("继续解析"){onlyFailed=false;session.resume()}.buttonStyle(.borderless)
                        }
                    }
                    if session.running || !board.pending.isEmpty {
                        ProgressView(value:Double(board.done),total:Double(max(1,board.rows.count)))
                    }
                    if !board.failed.isEmpty {
                        let layout=typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)):AnyLayout(HStackLayout(spacing:16))
                        layout {
                            Button(onlyFailed ? tr("显示全部"):tr("只看失败")){onlyFailed.toggle()}
                                .accessibilityIdentifier("batch.failedOnly")
                            Button("重试失败项"){onlyFailed=false;session.retry()}.disabled(!canRetry)
                                .accessibilityIdentifier("batch.retry")
                            Button("复制失败链接"){copyFailed()}.accessibilityIdentifier("batch.copyFailed")
                        }.font(.subheadline.weight(.medium)).buttonStyle(.borderless)
                            .controlSize(.large)
                    }
                }.padding(.vertical,2).id(-1)
            }
            Section {
                ForEach(shown.enumerated(),id:\.element.id) { offset,item in
                    cell(item)
                        #if MAIN_APP
                        .observeDepth(depth,id:item.id,offset:offset)
                        #endif
                }
                if shown.isEmpty && narrow {ContentUnavailableView.search(text:search)}
            } header:{
                HStack {
                    Text(onlyFailed ? fmt("失败 %ld 项",board.failed.count):fmt("已选 %ld 项",board.chosen.count))
                    Spacer()
                    if !onlyFailed && !available.isEmpty {
                        let all=available.allSatisfy(\.picked)
                        let label=narrow ? (all ? tr("取消选择结果"):tr("选中结果")):(all ? tr("取消全选"):tr("全选"))
                        Button(label){session.pick(!all,within:narrow ? Set(available.map(\.id)):nil)}
                            .accessibilityIdentifier("batch.selectAll")
                    }
                }
            }
        }
        #if MAIN_APP
        .jumpToTop(depth,first:-1,last:shown.last?.id,count:shown.count)
        #endif
        .listStyle(.insetGrouped).scrollContentBackground(.hidden)
        .frame(maxWidth:900).frame(maxWidth:.infinity)
        .background(TideBackground())
        .disabled(preparing)
    }
    @ToolbarContentBuilder private var toolbar:some ToolbarContent {
        ToolbarItem(placement:.cancellationAction) {
            Button("关闭",systemImage:"xmark"){cancelPreparation();session.stop();close()}
                .accessibilityIdentifier("batch.close")
        }
        ToolbarItem(placement:.topBarTrailing) {
            Menu {
                let ready=board.rows.contains{$0.picked && $0.selectable && $0.result?.hasCaption==true}
                Button("保存所选文案",systemImage:"arrow.down.doc"){saveCaptions()}
                    .disabled(!ready).accessibilityIdentifier("batch.saveSelectedCaptions")
                Button("复制所选文案",systemImage:"doc.on.doc"){copyCaptions()}
                    .disabled(!ready)
                Button("复制所选链接",systemImage:"link"){
                    copy(board.chosen.map{$0.url.absoluteString},kind:"links")
                }.disabled(board.chosen.isEmpty)
                if !board.failed.isEmpty {
                    Button("复制失败链接",systemImage:"exclamationmark.triangle"){copyFailed()}
                }
                if session.running {
                    Button("停止解析",systemImage:"stop.circle"){session.stop()}
                } else {
                    Button("重新解析全部",systemImage:"arrow.clockwise"){onlyFailed=false;session.refresh()}
                }
            } label:{Label("更多",systemImage:"ellipsis")}
            .disabled(preparing || captionExport != nil)
        }
    }
    private func cell(_ item:BatchLink)->some View {
        let wide=typeSize.isAccessibilitySize
        return HStack(spacing:10) {
            Button {
                if item.post != nil {detail=item}
                else if item.failed {edit(item)}
            } label:{
                HStack(spacing:12) {
                    if !wide {thumbnail(item)}
                    VStack(alignment:.leading,spacing:5) {
                        Text("\(item.id+1) · "+(item.url.host ?? Site.detect(item.url).label))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        Text(item.post?.title ?? linkLabel(item.url))
                            .font(.subheadline.weight(.semibold)).lineLimit(wide ? nil:2)
                        Text(item.label).font(.caption).lineLimit(wide ? nil:2)
                            .foregroundStyle(item.failed ? Color.orange:Color.secondary)
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityIdentifier("batch.preview.\(item.id)")
                .disabled(item.post==nil && !(item.failed && canRetry))
            if item.selectable {
                Button {
                    session.toggle(item.id)
                } label:{
                    Image(systemName:item.picked ? "checkmark.circle.fill":"circle").font(.title2)
                        .foregroundStyle(item.picked ? Color.tide:Color.secondary)
                        .frame(width:44,height:48).contentShape(.rect)
                }.buttonStyle(.borderless)
                    .accessibilityLabel(item.picked ? tr("取消选择"):tr("选择"))
                    .accessibilityValue(item.post?.title ?? "")
                    .accessibilityIdentifier("batch.pick.\(item.id)")
            } else if item.failed {
                Menu {
                    Button("重试",systemImage:"arrow.clockwise"){retry(item.id)}
                    Button("修改链接",systemImage:"pencil"){edit(item)}
                    Button("复制链接",systemImage:"link"){copy([item.url.absoluteString],kind:"link")}
                } label:{
                    Image(systemName:"ellipsis.circle").font(.title2).frame(width:44,height:48)
                }.disabled(!canRetry).accessibilityLabel("更多")
            } else if item.busy {ProgressView().frame(width:44)}
            else if item.repeated != nil {Image(systemName:"square.on.square").foregroundStyle(.secondary).frame(width:44)}
        }
        .padding(.vertical,5)
        .contextMenu {
            Button("复制链接",systemImage:"link"){copy([item.url.absoluteString],kind:"link")}
            if item.failed {
                Button("修改链接",systemImage:"pencil"){edit(item)}.disabled(!canRetry)
            }
        }
    }

    private func linkLabel(_ url:URL)->String {
        let name=url.lastPathComponent
        return name.isEmpty || name=="/" ? Site.detect(url).label:name
    }
    private func thumbnail(_ row:BatchLink)->some View {
        Color.well.frame(width:58,height:68)
            .overlay{
                if let post=row.post,let item=post.images.first ?? post.videos.first {
                    MediaThumbnail(source:PreviewSource(item,site:post.site,source:post.source),postCover:true,thumbnailPixels:280)
                } else if row.failed {
                    Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)
                } else {SiteBadge(site:Site.detect(row.url))}
            }
            .clipShape(.rect(cornerRadius:12))
    }

    @ViewBuilder private var actions:some View {
        if preparing {
            HStack {
                ProgressView()
                Text(preparingCaptions ? tr("准备分享…"):tr("正在核对下载项目…")).font(.subheadline)
                Spacer()
                Button("取消"){cancelPreparation()}.buttonStyle(.glass)
            }.padding(.horizontal).padding(.vertical,6)
        } else if !onlyFailed && board.selectableCount>0 {
            let layout=typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:8)):AnyLayout(HStackLayout(spacing:12))
            let chosen=board.chosen
            let captions=chosen.lazy.filter{$0.result?.hasCaption==true}.count
            let textOnly=captions>0 && !chosen.contains{($0.result?.count(.all) ?? 0)>0}
            layout {
                if !textOnly {mediaPicker}
                if let media,!textOnly {
                    let count=downloadQueueReady ? chosen.reduce(0){$0+($1.result?.count(media) ?? 0)}:0
                    Button {prepare()} label:{
                        if downloadQueueReady {
                            Label(count>0 ? fmt("下载 %ld 项",count):tr("请选择内容"),systemImage:"arrow.down")
                                .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                        } else {
                            Label("正在核对下载项目…",systemImage:"clock").frame(maxWidth:.infinity)
                        }
                    }.buttonStyle(.glassProminent).tint(.action).disabled(!downloadQueueReady || count==0 || session.running)
                        .accessibilityIdentifier("batch.download")
                } else {
                    Button {saveCaptions()} label:{
                        Label(captions>0 ? fmt("保存 %ld 篇文案",captions):tr("请选择内容"),systemImage:"arrow.down.doc")
                            .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                    }.buttonStyle(.glassProminent).tint(.action).disabled(captions==0)
                        .accessibilityIdentifier("batch.saveCaptions")
                }
            }.controlSize(.large).padding(.horizontal).padding(.vertical,5).frame(maxWidth:620)
                .disabled(captionExport != nil)
        }
    }
    private var mediaPicker:some View {
        Menu {
            Picker("媒体类型",selection:$media) {
                ForEach(BatchMedia.allCases){mode in
                    Label(mode.label,systemImage:mode.symbol).tag(Optional(mode))
                }
                Label("文案",systemImage:"doc.text")
                    .accessibilityIdentifier("batch.captionMode").tag(Optional<BatchMedia>.none)
            }.pickerStyle(.inline)
        } label:{
            Label(media?.label ?? tr("文案"),systemImage:media?.symbol ?? "doc.text")
                .font(.subheadline.weight(.medium))
        }.menuIndicator(.visible)
            .buttonStyle(.glass).accessibilityIdentifier("batch.media")
    }

    private func edit(_ row:BatchLink){corrected=row.url.absoluteString;editing=row}
    private func correct(_ index:Int) {
        let input=ShareLinks(corrected)
        guard input.urls.count==1,let url=input.first else{message=tr("请输入一条有效链接");return}
        guard !board.rows.contains(where:{$0.id != index && ShareLinks.key($0.url)==ShareLinks.key(url)}) else {
            message=tr("该链接已在列表中");return
        }
        onlyFailed=false
        session.retry(index,link:url)
    }
    private func retry(_ index:Int){onlyFailed=false;session.retry(index)}
    private func copyFailed(){copy(board.rows.filter(\.failed).map{$0.url.absoluteString},kind:"failed")}
    private func copyCaptions(){prepareCaptions(copying:true)}
    private func saveCaptions(){prepareCaptions(copying:false)}
    private func prepareCaptions(copying:Bool){
        guard !preparing,confirmation==nil,captionExport==nil else{return}
        // Capture the checkmarks once. Rows added or edited while this runs
        // must not change a file or clipboard selection already requested.
        let rows=board.rows
        preparingCaptions=true
        preparing=true
        prepareTask=Task { @MainActor in
            defer {if !Task.isCancelled {preparingCaptions=false;preparing=false;prepareTask=nil}}
            do {
                let worker=Task.detached(priority:.userInitiated) { () throws -> CaptionExport? in
                    let posts=rows.lazy.compactMap { row -> Post? in
                        guard row.picked,row.selectable,row.result?.hasCaption==true else{return nil}
                        return row.post
                    }
                    guard let first=posts.first else{return nil}
                    let title=posts.dropFirst().isEmpty ? (first.generatedTitle==true ? tr("文案"):first.title):tr("所选文案")
                    let limited=rows.contains { $0.picked && $0.selectable && $0.post?.captionLimited==true }
                    try Task.checkCancellation()
                    return try CaptionExport.checked(title:limited ? tr("部分文案"):title,captions:posts.lazy.map(\.caption))
                }
                let file=try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {worker.cancel()}
                try Task.checkCancellation()
                guard let file else{message=tr("没有可导出的文案。");return}
                if copying {
                    UIPasteboard.general.string=file.text
                    RequestTrace.action("batch.copy",values:["batch_id":session.key,"kind":"captions","count":String(file.count)])
                    message=fmt("已复制 %ld 项",file.count)
                } else {captionExport=file}
            } catch {
                if !Task.isCancelled {message=error.localizedDescription}
            }
        }
    }
    private func copy(_ texts:[String],kind:String){
        guard !texts.isEmpty else{return}
        UIPasteboard.general.string=texts.joined(separator:"\n")
        RequestTrace.action("batch.copy",values:["batch_id":session.key,"kind":kind,"count":String(texts.count)])
        message=fmt("已复制 %ld 项",texts.count)
    }
    private func cancelPreparation(){
        prepareTask?.cancel();prepareTask=nil;preparing=false;preparingCaptions=false
    }

    private func prepare() {
        guard downloadQueueReady,!preparing,!session.running,confirmation==nil,captionExport==nil,let scope=media else{return}
        let selection=board.chosen
        guard selection.contains(where:{($0.result?.count(scope) ?? 0)>0}) else{return}
        if let prompt = RedPhoto.Prompt(selection.lazy.flatMap { $0.post?.images ?? [] }, kind: scope.rawValue) {
            limitedPhotos = LimitedPhotoQuestion(prompt: prompt) { choice in
                prepare(selection, scope: scope, choice: choice)
            }
            return
        }
        prepare(selection, scope: scope, choice: .skip)
    }

    private func prepare(_ selection: [BatchLink], scope: BatchMedia, choice: RedPhoto.Choice) {
        guard downloadQueueReady,!preparing,!session.running,confirmation==nil,captionExport==nil else{return}
        let batch=session.key
        let album=toAlbum,profile=videoLimit,preference=format,limit=retries
        if choice == .skip, scope == .images || scope == .all,
           !selection.contains(where: { row in
               guard let post = row.post else { return false }
               return (scope == .all && !post.videos.isEmpty) ||
                   post.images.contains { $0.redLimited == nil && (scope == .all || $0.motion.isEmpty) }
           }) { message=tr("已跳过这些图片");return }
        #if MAIN_APP
        let handoff=DownloadHandoff()
        #endif
        preparing=true
        prepareTask=Task { @MainActor in
            #if MAIN_APP
            defer {handoff.end()}
            #endif
            do {
                let allowed=album ? await Library.prepare():false
                try Task.checkCancellation()
                let plan=try await BatchDownload.prepare(selection,media:scope,batch:batch,active:center.rows,
                    album:album,allowed:allowed,videoLimit:profile,format:preference,retries:limit,photoChoice:choice)
                try Task.checkCancellation()
                preparing=false;prepareTask=nil
                guard !plan.tasks.isEmpty else{message=tr("任务已在下载列表中");return}
                if plan.needsDecision {confirmation=plan}
                else {commit(plan,keep:true)}
            } catch {
                guard !Task.isCancelled else{return}
                preparing=false;prepareTask=nil
                DiagnosticLog.record(.operationError,fields:RequestTrace.error(error).merging(["operation":"batch.prepare","batch_id":batch]){$1})
                message=error.localizedDescription
            }
        }
    }
    private func commit(_ plan:BatchDownload,keep:Bool) {
        guard downloadQueueReady else{return}
        guard center.inventoryCurrent else{message=tr("暂时无法读取下载记录，请重试。");return}
        let tasks=plan.confirmed(keep:keep,queue:center.rows)
        RequestTrace.action("batch.confirm",values:["batch_id":session.key,"keep_duplicates":String(keep),"selected":String(tasks.count)])
        guard !tasks.isEmpty else{
            message=tr(!keep && plan.newCount==0 ? "全部已在相册中":"任务已在下载列表中")
            return
        }
        let indexes=Set(tasks.compactMap{$0.linkNumber.map{$0-1}})
        let title=indexes.count>1 ? fmt("%ld 个作品",indexes.count):tasks[0].title
        let lead=tasks[0].linkNumber.flatMap{n in board.rows.first{$0.id==n-1}?.post}
        let result=shareSubmission?(ShareSubmission(items:tasks,title:title,cover:lead)) ?? center.enqueuePrepared(tasks,title:title,coverPost:lead)
        guard !result.isEmpty else{message=tr("任务已在下载列表中");return}
        session.submitted(indexes)
        finish(result)
    }
    private func finish(_ ids:[UUID]){
        session.stop()
        onSubmit(ids)
    }
}
