import SwiftUI
import QuickLook
import Combine

struct Timeline:View {
    @Binding var records:[HistoryItem]
    let finished:[UUID]
    let center:Transfers
    let onSubmit:()->Void
    @State private var groups:[HistoryListing]=[]
    @State private var favorites=Set<String>()
    @State private var filter=HistoryFilter()
    @State private var refreshTask:Task<Void,Never>?
    @State private var loaded=false
    @State private var storageFailure=false
    @State private var search=""
    @State private var depth=ListDepth()
    @State private var selection:HistoryEntry.ID?
    @State private var columns:NavigationSplitViewVisibility = .all
    @Environment(\.horizontalSizeClass) private var horizontalSize
    private var split:Bool {horizontalSize == .regular && UIDevice.current.userInterfaceIdiom == .pad}
    private var path:Binding<[HistoryEntry.ID]> {
        Binding(get:{selection.map{[$0]} ?? []},set:{selection=$0.last})
    }
    private var visible:[HistoryListing] {
        groups.filter{item in
            let record=item.entry.record
            guard filter.matches(item.coverage,favorite:favorites.contains(item.favoriteKey)) else{return false}
            return search.isEmpty || record.title.localizedCaseInsensitiveContains(search) || record.site.label.localizedCaseInsensitiveContains(search)
        }
    }
    private func refresh(){
        refreshTask?.cancel()
        let rows=center.rows
        var items=records
        #if DEBUG && targetEnvironment(simulator)
        let args=ProcessInfo.processInfo.arguments
        if args.contains("-TideUITest") && args.contains("-LongHistoryProbe"){
            let sample=SimulatorProbe.example()
            items=(1...84).map{index in
                var row=HistoryItem(sample)
                row.site = .web
                row.url=URL(string:"https://example.org/items/"+String(index))!
                row.title="历史作品 · "+String(index)
                row.date=Date(timeIntervalSinceNow:Double(85-index)*60)
                return row
            }
        }
        #endif
        let snapshot=items
        refreshTask=Task {
            guard !Task.isCancelled else{return}
            let worker=Task.detached(priority:.userInitiated){HistoryListing.build(records:snapshot,transfers:rows)}
            let result=await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else{return}
            groups=result
            loaded=true
            validateSelection()
        }
    }
    private func validateSelection(){
        if let selection,!visible.contains(where:{$0.id==selection}) {self.selection=nil}
    }
    private func reload(){
        favorites=HistoryFavorites.load()
        records=HistoryItem.load()
        refresh()
    }
    private func remove(_ item:HistoryListing){
        RequestTrace.action("history.remove",values:TracePrivacy.endpoint(item.entry.record.url))
        guard HistoryItem.remove(item.entry.record) else{storageFailure=true;return}
        if selection==item.id {selection=nil}
        groups.removeAll{$0.id==item.id}
        reload()
    }
    private func favoriteButton(_ item:HistoryListing)->some View {
        let marked=favorites.contains(item.favoriteKey)
        return Button {
            RequestTrace.action(marked ? "history.unfavorite":"history.favorite",values:TracePrivacy.endpoint(item.entry.record.url))
            guard HistoryItem.setFavorite(item.entry.record,favorite:!marked) else{storageFailure=true;return}
            reload()
            validateSelection()
        } label:{
            Label(tr(marked ? "取消收藏":"收藏"),systemImage:marked ? "star.slash":"star")
        }
    }
    @ViewBuilder private func details(_ id:HistoryEntry.ID?)->some View {
        if let id,let item=groups.first(where:{$0.id==id}) {
            HistoryDetail(entry:item.entry,center:center,onSubmit:{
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
        .alert("写入失败，请检查剩余空间。",isPresented:$storageFailure){}
        .onAppear{reload()}
        .onChange(of:finished){_,_ in refresh()}
        .onChange(of:records.map(\.date)){_,_ in refresh()}
        .onChange(of:search){_,_ in validateSelection()}
        .onChange(of:filter){_,_ in validateSelection()}
        .onChange(of:selection){_,id in if id==nil {columns = .all}}
        #if DEBUG && targetEnvironment(simulator)
        .task(id:groups.first?.id) {
            let args=ProcessInfo.processInfo.arguments
            guard !groups.isEmpty,args.contains("-TideUITest") else{return}
            if args.contains("-FavoritesProbe") {filter.favoritesOnly=true}
            else if args.contains("-PadHistoryProbe") {
                selection=groups.first?.id
            }else if args.contains("-DetailProbe") {
                try? await Task.sleep(for:.milliseconds(450))
                guard !Task.isCancelled else{return}
                selection=groups.first(where:{$0.entry.files.count>1})?.id ?? groups.first?.id
                if await SimulatorProbe.awaitSignal("historyBack") {selection=nil}
            }
        }
        #endif
    }
    private var filterMenu:some View {
        Menu {
            Toggle(isOn:$filter.favoritesOnly){Label("仅看收藏",systemImage:"star")}
            Picker("下载状态",selection:$filter.status){
                ForEach(HistoryFilter.Status.allCases,id:\.self){status in
                    Text(tr(status.rawValue)).tag(status)
                }
            }.pickerStyle(.inline)
            if filter.active {
                Button("清除筛选",systemImage:"xmark.circle"){filter=HistoryFilter()}
            }
        }label:{
            Label("筛选历史",systemImage:filter.active ? "line.3.horizontal.decrease.circle.fill":"line.3.horizontal.decrease.circle")
        }
    }
    private var activeFilter:some View {
        HStack(spacing:6){
            if filter.favoritesOnly {Label("仅看收藏",systemImage:"star.fill")}
            if filter.status != .all {Text(tr(filter.status.rawValue))}
            Spacer(minLength:0)
            Button("清除筛选",systemImage:"xmark.circle.fill"){filter=HistoryFilter()}
                .labelStyle(.iconOnly).buttonStyle(.borderless).font(.body)
        }.font(.subheadline.weight(.medium)).foregroundStyle(Color.tide)
    }
    private var sidebar:some View {
        let entries=visible
        return List(selection:split ? $selection:nil) {
            if filter.active {Section{activeFilter}}
            ForEach(entries.enumerated(),id:\.element.id){offset,item in
                Section {
                    NavigationLink(value:item.id) {HistoryRow(item:item,favorite:favorites.contains(item.favoriteKey))}
                        .observeDepth(depth,id:item.id,offset:offset)
                        .swipeActions(edge:.leading,allowsFullSwipe:true){
                            favoriteButton(item).tint(.orange)
                        }
                        .swipeActions(edge:.trailing,allowsFullSwipe:true) {
                            Button("删除记录",systemImage:"trash",role:.destructive){remove(item)}
                        }
                        .contextMenu{
                            favoriteButton(item)
                            if !item.entry.record.url.isFileURL {
                                Button("复制链接",systemImage:"link"){UIPasteboard.general.string=item.entry.record.url.absoluteString}
                            }
                            Button("删除记录",systemImage:"trash",role:.destructive){remove(item)}
                        }
                }
            }
        }
        .jumpToTop(depth,first:entries.first?.id,last:entries.last?.id,count:entries.count)
        .listStyle(.insetGrouped).listSectionSpacing(12).navigationTitle("历史")
        .toolbar{ToolbarItem(placement:.topBarTrailing){filterMenu}}
        .searchable(text:$search,prompt:"搜索标题或平台")
        .overlay{
            Group {
                if !loaded {ProgressView()}
                else if groups.isEmpty {ContentUnavailableView("暂无记录",systemImage:"clock")}
                else if entries.isEmpty {
                    if !search.isEmpty {ContentUnavailableView.search(text:search)}
                    else if filter.favoritesOnly && !groups.contains(where:{favorites.contains($0.favoriteKey)}) {
                        ContentUnavailableView("暂无收藏",systemImage:"star",description:Text("向右滑动作品即可收藏。"))
                    }else{
                        ContentUnavailableView("没有符合筛选条件的作品",systemImage:"line.3.horizontal.decrease.circle")
                    }
                }
            }.padding(.top,filter.active ? 58:0).allowsHitTesting(false)
        }
        .refreshable{reload();await refreshTask?.value}
    }
}
private struct DownloadBadge:View {
    let progress:DownloadCoverage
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
        DownloadStatusBadge(symbol:symbol,title:title,ink:ink)
    }
}
private struct HistoryRow:View {
    let item:HistoryListing
    let favorite:Bool
    private var entry:HistoryEntry {item.entry}
    private struct CoverKey: Equatable {
        let url:URL
        let date:Date
        let thumbnail:URL?
        let file:UUID?
    }
    @State private var first:PreviewSource?
    @State private var checked=false
    var body:some View {
        HStack(spacing:13) {
            ZStack {
                if let t=entry.files.first {
                    TransferPreview(item:t)
                    if t.asset.kind == .live {LiveLayer(source:PreviewSource(t))}
                } else if let first {PhotoTile(source:first,postCover:true)}
                else if checked {Thumb(url:entry.record.thumb,site:entry.record.site)}
                else {Color.well.overlay{PreviewWait()}}
            }
            .frame(width:76,height:88).clipShape(.rect(cornerRadius:12))
            .overlay(alignment:.topLeading){
                if favorite {
                    Image(systemName:"star.fill").font(.caption.bold()).foregroundStyle(.yellow)
                        .padding(5).background(.black.opacity(0.65),in:Circle()).padding(4)
                        .accessibilityLabel("已收藏")
                }
            }
            .task(id:CoverKey(url:entry.record.url,date:entry.record.date,thumbnail:entry.record.thumb,file:entry.files.first?.id)){
                // Removing the last download leaves the same history row on
                // screen. Switch back to its Photos-backed snapshot as well.
                if entry.files.isEmpty {
                    // Retain the visible image while rechecking this same work.
                    // Loading the list never decodes every item in a gallery.
                    let cover=await HistoryCoverStore.shared.read(entry.record)
                    guard !Task.isCancelled else{return}
                    if let cover,cover.site==entry.record.site,let item=cover.item {
                        first=PreviewSource(item,site:cover.site,source:cover.source)
                    }else{first=nil}
                    checked=true
                }else{
                    first=nil
                    checked=false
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
                    DownloadBadge(progress:item.coverage)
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
    @State private var handled=0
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
        // Timeline already provides the current list of verified files.
        guard dismissOnSubmit else {return Empty<[Transfer],Never>().eraseToAnyPublisher()}
        return center.$rows.map { (rows:[Transfer])->[Transfer] in
            rows.filter{$0.phase == .finished}
        }.removeDuplicates(by:{ (lhs:[Transfer],rhs:[Transfer]) -> Bool in
            lhs.map(\.id)==rhs.map(\.id)
        }).eraseToAnyPublisher()
    }
    private func syncFiles(_ files:[Transfer]) {
        // The timeline already supplies a verified set of local files.
        guard dismissOnSubmit else{return}
        let key=HistoryFavorites.key(record)
        let samePost=files.filter{HistoryFavorites.key(HistoryItem($0))==key}
        let next=Transfer.deduplicated(samePost)
        if current.files.map(\.id) != next.map(\.id){refreshedFiles=next}
    }
    var body:some View {
        content
            .navigationTitle("作品详情").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if stored != nil && canLoad {
                    ToolbarItem(placement:.topBarTrailing){
                        Button("重新解析",systemImage:"arrow.clockwise"){request+=1}
                            .disabled(pending)
                    }
                }
            }
            .onReceive(completedFiles,perform:syncFiles)
            .refreshable{await load(force:true)}
            .task(id:request){
                let requested=request != handled
                handled=request
                await load(force:requested)
            }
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
                        if pending && current.files.isEmpty {PreviewWait()}
                        if !error.isEmpty {Text(error).font(.footnote).foregroundStyle(.secondary)}
                        if !pending && canLoad {Button("重新解析",systemImage:"arrow.clockwise"){request+=1}}
                    }.frame(maxWidth:980,alignment:.leading).padding().frame(maxWidth:.infinity)
                }.background(TideBackground())
    }
    private func load(force:Bool=false) async {
        guard !pending else{return}
        if !force,let stored,!stored.images.isEmpty || !stored.videos.isEmpty {return}
        pending=true;error=""
        defer{pending=false}
        if stored==nil {
            let existing=await record.snapshot()
            if Task.isCancelled {return}
            if let post=existing {
                RequestTrace.action("history.snapshot",trace:post.id,values:RequestTrace.result(post))
            } else {RequestTrace.action("history.missing",values:TracePrivacy.endpoint(record.url))}
            stored=existing
        }
        // Keep a stable viewer and selection when returning from full screen.
        // Pull to refresh when fresh source links or new renditions are needed.
        if !force,let stored,!stored.images.isEmpty || !stored.videos.isEmpty {return}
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
            let currentPage=try await Resolver.resolve(record.url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2,origin:"history")
            let result=try await ExpandedWeb.restoreGallery(currentPage,previous:stored)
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
    @State private var liveShare:Resource?
    @State private var viewer=false
    @State private var index=0
    @State private var movie:Transfer?
    @State private var viewing=[Transfer]()
    @State private var others=Set<UUID>()
    private var photos:[Resource]{viewing.map{file in
        var resource=file.localPreview
        resource.id=file.id
        if resource.codec==nil {resource.codec=PhotoVersion.format(file.fileExt)}
        return resource
    }}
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
                                            LiveLayer(source:PreviewSource(item))
                                        } else if item.asset.kind == .video {
                                            Image(systemName:"play.circle.fill").symbolRenderingMode(.palette)
                                                .foregroundStyle(.white,.black.opacity(0.45)).font(.largeTitle)
                                        }
                                    }.clipShape(.rect(cornerRadius:14)).contentShape(.rect)
                                    .onTapGesture{play(item)}
                                    .accessibilityAddTraits(.isButton).accessibilityLabel("预览").accessibilityAction{play(item)}
                                HStack {
                                    Text(quality(item)).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                    Spacer(minLength:2)
                                    Menu {
                                        Button("预览",systemImage:"eye"){play(item)}
                                        if item.asset.kind == .live {
                                            Button("分享实况照片",systemImage:"square.and.arrow.up"){liveShare=item.localPreview}
                                        }else{
                                            ForEach(item.exportFiles,id:\.self){file in
                                                ShareLink(item:file){Label(tr("导出 ")+file.lastPathComponent,systemImage:"square.and.arrow.up")}
                                            }
                                        }
                                    }label:{Image(systemName:"ellipsis.circle").font(.title3).frame(width:44,height:44).contentShape(.rect)}.buttonStyle(.borderless)
                                }
                            }
                        }
                    }.padding(.vertical,8)
        }
        .liveShare($liveShare)
        .fullScreenCover(isPresented:$viewer,onDismiss:{viewing.removeAll()}){
            PhotoViewer(items:photos,site:entry.record.site,index:$index,picked:$others,readOnly:true,files:viewing)
        }
        .sheet(item:$movie){file in MoviePreview(source:PreviewSource(file))}
    }
    private func quality(_ file:Transfer)->String {
        var item=file.asset
        if item.kind != .video,item.codec==nil {item.codec=PhotoVersion.format(file.fileExt)}
        return item.quality
    }
    func play(_ item:Transfer) {
        if item.asset.kind == .video {movie=item;return}
        viewing=entry.files.filter{$0.asset.kind != .video}
        guard let offset=viewing.firstIndex(where:{$0.id==item.id}) else{return}
        index=offset
        viewer=true
    }
}
