import SwiftUI
import QuickLook
import Combine

struct Timeline:View {
    @Binding var records:[HistoryItem]
    let finished:[UUID]
    let center:Transfers
    let onSubmit:()->Void
    @State private var groups:[HistoryEntry]=[]
    @State private var search=""
    @State private var selection:HistoryEntry.ID?
    @State private var columns:NavigationSplitViewVisibility = .all
    @Environment(\.horizontalSizeClass) private var horizontalSize
    private var split:Bool {horizontalSize == .regular && UIDevice.current.userInterfaceIdiom == .pad}
    private var path:Binding<[HistoryEntry.ID]> {
        Binding(get:{selection.map{[$0]} ?? []},set:{selection=$0.last})
    }
    var visible:[HistoryEntry] {
        if search.isEmpty {return groups}
        return groups.filter{$0.record.title.localizedCaseInsensitiveContains(search) || $0.record.site.label.localizedCaseInsensitiveContains(search)}
    }
    private func refresh(){
        groups=HistoryEntry.joined(records:records,transfers:center.rows)
        validateSelection()
    }
    private func validateSelection(){
        if let selection,!visible.contains(where:{$0.id==selection}) {self.selection=nil}
    }
    private func reload(){
        records=HistoryItem.load()
        refresh()
    }
    private func remove(_ entry:HistoryEntry){
        if selection==entry.id {selection=nil}
        HistoryItem.remove(entry.record)
        reload()
    }
    @ViewBuilder private func details(_ id:HistoryEntry.ID?)->some View {
        if let id,let entry=groups.first(where:{$0.id==id}) {
            HistoryDetail(entry:entry,center:center,onSubmit:{
                selection=nil
                onSubmit()
            },dismissOnSubmit:false)
            .id(id)
        }else{
            ContentUnavailableView("请选择内容",systemImage:"rectangle.split.2x1")
                .navigationTitle("作品详情").navigationBarTitleDisplayMode(.inline)
        }
    }
    @ViewBuilder private var navigation:some View {
        if split {
            NavigationSplitView(columnVisibility:$columns) {
                sidebar.navigationSplitViewColumnWidth(min:300,ideal:350,max:420)
            } detail: {
                details(selection)
            }.navigationSplitViewStyle(.balanced)
        }else{
            NavigationStack(path:path) {
                sidebar.navigationDestination(for:HistoryEntry.ID.self){id in details(id)}
            }
        }
    }
    var body:some View {
        navigation
        .tabRoot(selection==nil)
        .onAppear{reload()}
        .onChange(of:finished){_,_ in refresh()}
        .onChange(of:records.map(\.date)){_,_ in refresh()}
        .onChange(of:search){_,_ in validateSelection()}
        .onChange(of:selection){_,id in if id==nil {columns = .all}}
        #if DEBUG && targetEnvironment(simulator)
        .task(id:groups.first?.id) {
            let args=ProcessInfo.processInfo.arguments
            guard !groups.isEmpty,args.contains("-TideUITest") else{return}
            if args.contains("-PadHistoryProbe") {
                selection=groups.first?.id
            }else if args.contains("-DetailProbe") {
                try? await Task.sleep(for:.milliseconds(450))
                guard !Task.isCancelled else{return}
                selection=groups.first(where:{$0.files.count>1})?.id ?? groups.first?.id
                if await SimulatorProbe.awaitSignal("historyBack") {selection=nil}
            }
        }
        #endif
    }
    private var sidebar:some View {
        let entries=visible
        return List(selection:split ? $selection:nil) {
            ForEach(entries){entry in
                Section {
                    NavigationLink(value:entry.id) {HistoryRow(entry:entry)}
                        .swipeActions(edge:.trailing,allowsFullSwipe:true) {
                            Button("删除记录",systemImage:"trash",role:.destructive){remove(entry)}
                        }
                        .contextMenu{
                            if !entry.record.url.isFileURL {
                                Button("复制链接",systemImage:"link"){UIPasteboard.general.string=entry.record.url.absoluteString}
                            }
                            Button("删除记录",systemImage:"trash",role:.destructive){remove(entry)}
                        }
                }
            }
        }
        .listStyle(.insetGrouped).listSectionSpacing(12).navigationTitle("历史")
        .searchable(text:$search,prompt:"搜索标题或平台")
        .overlay{
            if groups.isEmpty {ContentUnavailableView("暂无记录",systemImage:"clock")}
            else if entries.isEmpty {ContentUnavailableView.search(text:search)}
        }
        .refreshable{reload()}
    }
}
private struct DownloadBadge:View {
    let progress:DownloadCoverage
    @ScaledMetric(relativeTo:.caption) private var symbolSize:CGFloat=12
    init(progress:DownloadCoverage){self.progress=progress}
    private var symbol:String {
        if progress.completed==0 {return "folder"}
        return progress.partial ? "circle.lefthalf.filled":"checkmark"
    }
    private var ink:Color {
        if progress.completed==0 {return .secondary}
        return progress.partial ? .tide:.downloadComplete
    }
    private var title:String {
        if progress.partial {return "\(progress.label) \(progress.completed)/\(progress.total)"}
        return progress.label
    }
    var body:some View {
        HStack(alignment:.center,spacing:4) {
            Image(systemName:symbol)
                .symbolRenderingMode(.monochrome)
                .font(.system(size:symbolSize,weight:progress.partial ? .medium:.bold))
                .frame(width:symbolSize+1,height:symbolSize+1)
                .accessibilityHidden(true)
            Text(verbatim:title)
                .font(.caption.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(ink)
        .padding(.horizontal,9).padding(.vertical,4)
        .background(ink.opacity(0.13),in:Capsule())
        .accessibilityElement(children:.combine)
    }
}
private struct HistoryRow:View {
    let entry:HistoryEntry
    @State private var first:Resource?
    @State private var oldKeys:Set<String>?
    var body:some View {
        HStack(spacing:13) {
            ZStack {
                if let t=entry.files.first {
                    TransferPreview(item:t)
                    if t.asset.kind == .live {LiveLayer(item:t.localPreview,site:t.site)}
                } else if let item=first {PhotoTile(item:item,site:entry.record.site)}
                else {Thumb(url:entry.record.thumb,site:entry.record.site)}
            }
            .frame(width:76,height:88).clipShape(.rect(cornerRadius:12))
            .task(id:entry.record.date){
                if entry.files.isEmpty || entry.record.mediaKeys==nil {
                    let post=await entry.record.snapshot()
                    guard !Task.isCancelled else{return}
                    first=post?.images.first
                    oldKeys=post?.historyKeys
                }
            }
            VStack(alignment:.leading,spacing:5) {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:4) {
                        Text(entry.record.site.label).fixedSize()
                        Spacer(minLength:2)
                        Text(entry.date,style:.date).fixedSize()
                    }
                    HStack(spacing:4) {
                        Text(entry.record.site.label).fixedSize()
                        Spacer(minLength:2)
                        Text(entry.date,format:.dateTime.month(.twoDigits).day(.twoDigits)).fixedSize()
                    }
                    Text(entry.record.site.label).lineLimit(1)
                }.font(.caption).foregroundStyle(.secondary)
                Text(entry.record.title).font(.headline).lineLimit(2)
                if !entry.files.isEmpty {
                    DownloadBadge(progress:entry.coverage(keys:entry.record.mediaKeys ?? oldKeys))
                }else{Text(entry.record.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)}
            }
        }.padding(.vertical,6)
    }
}
struct HistoryDetail:View {
    let entry:HistoryEntry
    let center:Transfers
    let onSubmit:()->Void
    var dismissOnSubmit=true
    @State private var stored:Post?
    @State private var pending=false
    @State private var error=""
    @State private var request=0
    @State private var refreshedFiles:[Transfer]?
    @Environment(\.dismiss) private var dismiss
    private var record:HistoryItem {entry.record}
    private var current:HistoryEntry {
        HistoryEntry(record:record,files:refreshedFiles ?? entry.files)
    }
    private var canLoad:Bool {
        guard record.url.scheme=="https",record.url.absoluteString.address != nil else{return false}
        return record.url.path.count>1 || record.url.query != nil
    }
    private var completedFiles:AnyPublisher<[Transfer],Never> {
        center.$rows.map { (rows:[Transfer])->[Transfer] in
            rows.filter{$0.phase == .finished}
        }.removeDuplicates(by:{ (lhs:[Transfer],rhs:[Transfer]) -> Bool in
            lhs.map(\.id)==rhs.map(\.id)
        }).eraseToAnyPublisher()
    }
    private func syncFiles(_ files:[Transfer]) {
        let samePost=files.filter{HistoryItem($0).id==record.id}
        let next=Transfer.deduplicated(samePost)
        if current.files.map(\.id) != next.map(\.id){refreshedFiles=next}
    }
    var body:some View {
        content
            .navigationTitle("作品详情").navigationBarTitleDisplayMode(.inline)
            .onReceive(completedFiles,perform:syncFiles)
            .refreshable{request+=1}
            .task(id:request){await load()}
    }
    @ViewBuilder private var content:some View {
            if let post=stored {
                Detail(post:post,center:center,history:current,historyPending:pending,historyError:error){_ in
                    if dismissOnSubmit {dismiss()}
                    onSubmit()
                }
                .id(post.id)
            }else{fallback}
    }
    private var fallback:some View {
                ScrollView {
                    VStack(alignment:.leading,spacing:18){
                        Text(record.title).font(.title2.bold()).textSelection(.enabled)
                        if !current.files.isEmpty {LocalShelf(entry:current)}
                        if pending {ProgressView("正在解析…")}
                        if !error.isEmpty {Text(error).font(.footnote).foregroundStyle(.secondary)}
                        if !pending && canLoad {Button("重新解析",systemImage:"arrow.clockwise"){request+=1}}
                    }.frame(maxWidth:980,alignment:.leading).padding().frame(maxWidth:.infinity)
                }.background(TideBackground())
    }
    private func load() async {
        pending=true;error=""
        defer{if !Task.isCancelled {pending=false}}
        if stored==nil {
            let existing=await record.snapshot()
            if Task.isCancelled {return}
            stored=existing
        }
        guard canLoad else{return}
        do {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-PadHistoryProbe") && record.url.host=="example.org" {
                stored=SimulatorProbe.mixedExample()
                return
            }
            if ProcessInfo.processInfo.arguments.contains("-DetailProbe") && record.url.host=="example.org" {
                try await Task.sleep(for:.milliseconds(220))
                stored=SimulatorProbe.historyExample()
                return
            }
            #endif
            let result=try await Resolver.resolve(record.url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2)
            guard !Task.isCancelled else{return}
            if let last=stored,(!last.images.isEmpty || !last.videos.isEmpty) &&
                (result.warning != nil || (result.images.isEmpty && result.videos.isEmpty) || (!last.videos.isEmpty && result.videos.isEmpty)) {
                error=tr("刷新失败，已保留上次结果。");return
            }
            stored=result
            record.updateSnapshot(result)
        }catch let failure{
            if !Task.isCancelled {error=stored==nil ? failure.localizedDescription:tr("刷新失败，已保留上次结果。")}
        }
    }
}
struct LocalShelf:View {
    let entry:HistoryEntry
    var keys:Set<String>?=nil
    @State private var viewer=false
    @State private var index=0
    @State private var movie:Resource?
    @State private var others=Set<UUID>()
    private var photos:[Resource]{entry.files.filter{$0.asset.kind != .video}.map(\.localPreview)}
    var body:some View {
        VStack(alignment:.leading,spacing:12){
            DownloadBadge(progress:entry.coverage(keys:keys))
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:126,maximum:270),spacing:12)],spacing:16){
                        ForEach(entry.files){item in
                            VStack(alignment:.leading,spacing:6) {
                                Color.clear.aspectRatio(item.asset.kind == .video ? 1.35:0.94,contentMode:.fit)
                                    .overlay{
                                        TransferPreview(item:item)
                                        if item.asset.kind == .live {
                                            LiveLayer(item:item.localPreview,site:item.site)
                                        } else if item.asset.kind == .video {
                                            Image(systemName:"play.circle.fill").symbolRenderingMode(.palette)
                                                .foregroundStyle(.white,.black.opacity(0.45)).font(.largeTitle)
                                        }
                                    }.clipShape(.rect(cornerRadius:14)).contentShape(.rect)
                                    .onTapGesture{play(item)}
                                    .accessibilityAddTraits(.isButton).accessibilityLabel("预览").accessibilityAction{play(item)}
                                HStack {
                                    Text(item.asset.quality).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                    Spacer(minLength:2)
                                    Menu {
                                        Button("预览",systemImage:"eye"){play(item)}
                                        ForEach(item.exportFiles,id:\.self){file in
                                            ShareLink(item:file){Label(tr("导出 ")+file.lastPathComponent,systemImage:"square.and.arrow.up")}
                                        }
                                    }label:{Image(systemName:"ellipsis.circle").frame(width:34,height:36)}.buttonStyle(.borderless)
                                }
                            }
                        }
                    }.padding(.vertical,8)
        }
        .fullScreenCover(isPresented:$viewer){PhotoViewer(items:photos,site:entry.record.site,index:$index,picked:$others,readOnly:true)}
        .sheet(item:$movie){resource in MoviePreview(resource:resource,site:entry.record.site)}
    }
    func play(_ item:Transfer) {
        if item.asset.kind == .video {movie=item.localPreview;return}
        index=photos.firstIndex{$0.id==item.asset.id} ?? 0
        viewer=true
    }
}
