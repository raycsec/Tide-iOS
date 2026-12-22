import SwiftUI
import UIKit

/// Reused from the main app, a Shortcut opening its preview and the share sheet.
/// A row opens the regular media picker so manual quality choices remain available.
struct BatchReview:View {
    @ObservedObject var session:LinkBatchSession
    let center:Transfers
    let close:()->Void
    let onSubmit:([UUID])->Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var detail:BatchLink?
    @State private var media=BatchMedia.all
    @State private var onlyFailed=false
    @State private var editing:BatchLink?
    @State private var corrected=""
    @State private var message=""
    @State private var preparing=false
    @State private var prepareTask:Task<Void,Never>?
    @State private var confirmation:BatchDownload?
    @AppStorage("album",store:Space.defaults) private var toAlbum=true
    @AppStorage("photoPreference",store:Space.defaults) private var format="AUTO"
    @AppStorage("video",store:Space.defaults) private var videoLimit=0
    @AppStorage("retries",store:Space.defaults) private var retries=2

    private var board:BatchBoard {session.board}
    private var canRetry:Bool {!session.running && !preparing}
    private var amount:Int {board.chosen.reduce(0){$0+($1.result?.count(media) ?? 0)}}
    private var explanation:String {
        if session.running {return fmt("正在解析 %ld / %ld",board.done,board.rows.count)}
        let failed=board.failed.count
        var text=fmt("已解析 %ld 项",board.selectableCount)
        if failed>0 {text+=" · "+fmt("失败 %ld 项",failed)}
        let repeated=board.duplicateCount+session.input.repeats
        if repeated>0 {text+=" · "+fmt("合并重复 %ld 项",repeated)}
        return text
    }

    var body:some View {
        list
            .navigationTitle("批量预览").navigationBarTitleDisplayMode(.inline)
            .toolbar {toolbar}
            .safeAreaBar(edge:.bottom,spacing:0){actions}
            .onAppear {session.appear()}
            .onChange(of:board.failed.isEmpty) {_,empty in if empty {onlyFailed=false}}
            .onDisappear {
                if detail==nil {cancelPreparation();session.stop()}
            }
            .interactiveDismissDisabled(preparing)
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
                    Button("仅保存到下载"){commit(plan,keep:true)}
                }else{
                    Button(plan.newCount==0 ? tr("跳过全部"):fmt("仅下载非重复项（%ld）",plan.newCount)){commit(plan,keep:false)}
                    Button(fmt("保留重复项并下载全部（%ld）",plan.tasks.count)){commit(plan,keep:true)}
                }
                Button("取消",role:.cancel){}
            } message:{plan in
                if plan.needsPermission {Text("本次仅保存到拾流，可稍后存入相册。")}
            }
    }

    private var list:some View {
        List {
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
                }.padding(.vertical,2)
            }
            Section {
                ForEach(onlyFailed ? board.rows.filter(\.failed):board.rows) { item in
                    cell(item)
                }
            } header:{
                HStack {
                    Text(onlyFailed ? fmt("失败 %ld 项",board.failed.count):fmt("已选 %ld 项",board.chosen.count))
                    Spacer()
                    if !onlyFailed && board.selectableCount>0 {
                        let all=board.chosen.count==board.selectableCount
                        Button(all ? tr("取消全选"):tr("全选")){session.pick(!all)}
                            .accessibilityIdentifier("batch.selectAll")
                    }
                }
            }
        }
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
                Button("复制所选文案",systemImage:"doc.on.doc"){copyCaptions()}
                    .disabled(board.chosen.isEmpty)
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
            .disabled(preparing)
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
                    MediaThumbnail(source:PreviewSource(item,site:post.site,source:post.source))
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
                Text("正在核对下载项目…").font(.subheadline)
                Spacer()
                Button("取消"){cancelPreparation()}.buttonStyle(.glass)
            }.padding(.horizontal).padding(.vertical,6)
        } else if !onlyFailed && board.selectableCount>0 {
            let layout=typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:8)):AnyLayout(HStackLayout(spacing:12))
            layout {
                Menu {
                    Picker("媒体类型",selection:$media) {
                        ForEach(BatchMedia.allCases){mode in
                            Label(mode.label,systemImage:mode.symbol).tag(mode)
                        }
                    }
                } label:{
                    Label(media.label,systemImage:media.symbol).font(.subheadline.weight(.medium))
                }.buttonStyle(.glass).accessibilityIdentifier("batch.media")
                let count=amount
                Button {prepare()} label:{
                    Label(count>0 ? fmt("下载 %ld 项",count):tr("请选择内容"),systemImage:"arrow.down")
                        .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                }.buttonStyle(.glassProminent).tint(.action).disabled(count==0 || session.running)
                    .accessibilityIdentifier("batch.download")
            }.controlSize(.large).padding(.horizontal).padding(.vertical,5).frame(maxWidth:620)
        }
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
    private func copyCaptions(){
        copy(board.chosen.compactMap{$0.post?.caption}.filter{!$0.isEmpty},kind:"captions")
    }
    private func copy(_ texts:[String],kind:String){
        guard !texts.isEmpty else{return}
        UIPasteboard.general.string=texts.joined(separator:kind=="captions" ? "\n\n":"\n")
        RequestTrace.action("batch.copy",values:["batch_id":session.key,"kind":kind,"count":String(texts.count)])
        message=fmt("已复制 %ld 项",texts.count)
    }
    private func cancelPreparation(){
        prepareTask?.cancel();prepareTask=nil;preparing=false
    }

    private func prepare() {
        guard !preparing,!session.running else{return}
        let selection=board.chosen,scope=media,batch=session.key
        let album=toAlbum,profile=videoLimit,preference=format,limit=retries
        guard !selection.isEmpty else{return}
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
                    album:album,allowed:allowed,videoLimit:profile,format:preference,retries:limit)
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
        let tasks=plan.confirmed(keep:keep,queue:center.rows)
        RequestTrace.action("batch.confirm",values:["batch_id":session.key,"keep_duplicates":String(keep),"selected":String(tasks.count)])
        guard !tasks.isEmpty else{
            message=tr(!keep && plan.newCount==0 ? "全部已在相册中":"任务已在下载列表中")
            return
        }
        let indexes=Set(tasks.compactMap{$0.linkNumber.map{$0-1}})
        let title=indexes.count>1 ? fmt("%ld 个作品",indexes.count):tasks[0].title
        let result=center.enqueuePrepared(tasks,title:title)
        session.submitted(indexes)
        finish(result)
    }
    private func finish(_ ids:[UUID]){
        session.stop()
        onSubmit(ids)
    }
}
