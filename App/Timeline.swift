import Combine
import SwiftUI
import QuickLook

struct Timeline:View {
    let revision:UInt
    let center:Transfers
    let onSubmit:()->Void
    @State private var feed=HistoryFeed()
    @State private var filter=HistoryFilter()
    @State private var search=""
    @State private var searching=false
    @AppStorage(HistoryNotice.key,store:Space.defaults) private var noticeCode=""
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var depth=ListDepth()
    @State private var swipe=RecordSwipeState()
    @State private var shareSource:ShareFiles?
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    private var selection:HistoryEntry.ID? {
        get {feed.selection}
        nonmutating set {feed.selection=newValue}
    }
    private var query:HistoryQuery {
        let version=HistoryVersion(revision:revision,finished:center.events.summary.finishedRevision,locale:locale.identifier)
        return HistoryQuery(version:version,filter:filter,search:search)
    }
    @State private var columns:NavigationSplitViewVisibility = .all
    @Environment(\.horizontalSizeClass) private var horizontalSize
    private var split:Bool {horizontalSize == .regular && UIDevice.current.userInterfaceIdiom == .pad}
    private var path:Binding<[HistoryEntry.ID]> {
        Binding(get:{selection.map{[$0]} ?? []},set:{selection=$0.last})
    }
    private func show(){
        var fixture:[HistoryItem]?
        #if DEBUG && targetEnvironment(simulator)
        let args=ProcessInfo.processInfo.arguments
        if args.contains("-TideUITest") && args.contains("-LongHistoryProbe"){
            let sample=SimulatorProbe.example()
            fixture=(1...84).map{index in
                var row=HistoryItem(sample)
                row.site = .web
                row.url=URL(string:"https://example.org/items/"+String(index))!
                row.title="历史作品 · "+String(index)
                row.date=Date(timeIntervalSinceNow:Double(85-index)*60)
                return row
            }
        }
        #endif
        feed.show(center,query:query,fixture:fixture)
    }
    private func remove(_ item:HistoryListing){
        RequestTrace.action("history.remove",values:TracePrivacy.endpoint(item.entry.record.url))
        feed.remove(item)
    }
    private func favoriteButton(_ item:HistoryListing)->some View {
        let marked=feed.favorites.contains(item.favoriteKey)
        return Button {
            RequestTrace.action(marked ? "history.unfavorite":"history.favorite",values:TracePrivacy.endpoint(item.entry.record.url))
            feed.toggleFavorite(item)
        } label:{
            Label(tr(marked ? "取消收藏":"收藏"),systemImage:marked ? "star.slash":"star")
        }
    }
    @ViewBuilder private func details(_ id:HistoryEntry.ID?)->some View {
        if let id,let item=feed.selected,item.id==id {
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
        .onAppear{show()}
        .onDisappear{feed.hide()}
        .onChange(of:scenePhase){_,phase in
            if phase == .background {feed.discardPrefetch()}
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)){_ in
            feed.discardPrefetch()
        }
        .onChange(of:query){_,next in swipe.close();feed.update(next)}
        .sheet(item:$shareSource){ SystemShare(selection:$0) }
        .onChange(of:selection){_,id in swipe.close();if id==nil {columns = .all}}
        #if DEBUG && targetEnvironment(simulator)
        .task(id:feed.entries.first?.id) {
            let args=ProcessInfo.processInfo.arguments
            guard !feed.entries.isEmpty,args.contains("-TideUITest") else{return}
            if args.contains("-FavoritesProbe") {filter.favoritesOnly=true}
            else if args.contains("-PadHistoryProbe") {
                selection=feed.entries.first?.id
            }else if args.contains("-DetailProbe") {
                try? await Task.sleep(for:.milliseconds(450))
                guard !Task.isCancelled else{return}
                selection=feed.entries.first(where:{$0.entry.files.count>1})?.id ?? feed.entries.first?.id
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
            VStack(alignment:.leading,spacing:4){
                if filter.favoritesOnly {Label("仅看收藏",systemImage:"star.fill")}
                if filter.status != .all {Text(tr(filter.status.rawValue))}
            }.fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:0)
            Button {filter=HistoryFilter()} label:{
                Label("清除筛选",systemImage:"xmark.circle.fill")
                    .labelStyle(.iconOnly).font(.body)
                    .frame(minWidth:44,minHeight:44).contentShape(.rect)
            }.buttonStyle(.borderless)
        }.font(.subheadline.weight(.medium)).foregroundStyle(Color.tide)
    }
    private var failureMessage:LocalizedStringKey {
        switch feed.readIssue {
        case .busy: return "历史记录正在更新，请稍后重试。"
        case .space: return "可用空间不足，请腾出空间后重试。"
        default: return ReadRetryBanner.Source.history.message
        }
    }
    private var readFailure:some View {
        VStack(spacing:12) {
            Image(systemName:"exclamationmark.triangle")
                .font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(failureMessage)
                .font(.headline).multilineTextAlignment(.center)
                .fixedSize(horizontal:false,vertical:true)
            ReadRetryBanner(source:.history) { feed.retry() }.button
                .buttonStyle(.borderedProminent)
        }.frame(maxWidth:.infinity).padding(.vertical)
    }
    @ViewBuilder private var emptyHistory:some View {
        if feed.failed {readFailure}
        else if !feed.loaded || feed.loading {ProgressView().padding()}
        else if !search.isEmpty {ContentUnavailableView.search(text:search)}
        else if filter.favoritesOnly && feed.favorites.isEmpty {
            ContentUnavailableView("暂无收藏",systemImage:"star",description:Text("向右滑动作品即可收藏。"))
        }else if filter.active {
            ContentUnavailableView("没有符合筛选条件的作品",systemImage:"line.3.horizontal.decrease.circle")
        }else{ContentUnavailableView("暂无记录",systemImage:"clock")}
    }
    private var sidebar:some View {
        // Keep navigation and search on a stable container. A warning must never
        // occupy the navigation bar's top safe area or cover a list row.
        let inline=searching || verticalSize == .compact || typeSize.isAccessibilitySize
        let notice=feed.failed ? nil:HistoryNotice(rawValue:noticeCode)
        return VStack(spacing:0) {
            historyList(inline:inline,notice:notice)
            if !inline {
                if !feed.entries.isEmpty {
                    if feed.failed {
                        ReadRetryBanner(source: .history, detail:failureMessage) { feed.retry() }.background(.bar)
                    }
                }
                if let notice {HistoryNoticeBanner(notice:notice)}
            }
        }
        .navigationTitle("历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar{ToolbarItem(placement:.topBarTrailing){filterMenu}}
        .searchable(text:$search,isPresented:$searching,prompt:"搜索标题或平台")
    }
    private func historyRow(_ item: HistoryListing) -> some View {
        let record = item.entry.record
        let marked = feed.favorites.contains(item.favoriteKey)
        let favorite = RecordAction(tr(marked ? "取消收藏" : "收藏"), marked ? "star.slash" : "star.fill", color: .orange) {
            feed.toggleFavorite(item)
        }
        let share = RecordAction(tr("分享"),"square.and.arrow.up") {
            shareSource = ShareFiles(files: [record.url])
        }
        return RecordSwipeRow(key: item.id, state: $swipe, leading: favorite,
                              secondary: record.url.isFileURL ? favorite : share,
                              hint: tr("只删除历史记录，保留下载和相册文件。"), remove: { remove(item) }) {
            Button {
                selection=item.id
            } label: {
                HStack(spacing:8) {
                    HistoryRow(item:item,favorite:marked)
                    Spacer(minLength:0)
                    Image(systemName:"chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
                }.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu {
                favoriteButton(item)
                if !record.url.isFileURL {
                    Button("分享",systemImage:"square.and.arrow.up",action:share.perform)
                    Button("复制链接",systemImage:"link"){ UIPasteboard.general.string=record.url.absoluteString }
                }
                Button("删除记录",systemImage:"trash",role:.destructive){swipe.arm(item.id)}
            }
        }
        .tag(item.id)
    }
    private func historyList(inline:Bool,notice:HistoryNotice?)->some View {
        let entries=feed.entries
        let tail=entries.last?.id
        let chosen=Binding<HistoryEntry.ID?>(get:{selection},set:{selection=$0})
        return List(selection:split ? chosen:nil) {
            if inline,let notice {Section{HistoryNoticeBanner(notice:notice)}}
            if filter.active {Section{activeFilter}}
            if entries.isEmpty {
                Section {
                    emptyHistory.frame(maxWidth:.infinity)
                        .listRowBackground(Color.clear)
                }
            } else if inline && feed.failed && !feed.hasMore {
                Section {readFailure}
            }
            ForEach(entries.enumerated(),id:\.element.id){offset,item in
                Section {
                    historyRow(item)
                        .observeDepth(depth,id:item.id,offset:offset)
                        .disabled(feed.writing.contains(item.id))
                }
            }
            if inline && feed.failed && feed.hasMore && !entries.isEmpty {
                Section {readFailure}
            }
            if feed.hasMore && !feed.failed {
                Button {
                    feed.scroll(.reached,after:tail)
                } label:{
                    HStack {
                        if feed.loading {ProgressView().controlSize(.small)}
                        Text("加载更多")
                    }.frame(maxWidth:.infinity,minHeight:44).contentShape(.rect)
                }.accessibilityIdentifier("history.loadMore")
            }
        }
        .onScrollGeometryChange(for:HistoryPageEdge.self){geometry in
            HistoryPageEdge(visible:geometry.visibleRect,contentHeight:geometry.contentSize.height)
        } action:{_,edge in
            if scenePhase == .active {feed.scroll(edge,after:tail)}
        }
        .jumpToTop(depth,first:entries.first?.id,last:tail,count:entries.count)
        .listStyle(.insetGrouped).listSectionSpacing(12)
        .scrollDismissesKeyboard(.interactively)
        .onScrollPhaseChange { _, phase in if phase == .interacting { swipe.close() } }
        .refreshable{await feed.refresh()}
    }
}
private struct HistoryNoticeBanner:View {
    let notice:HistoryNotice
    var body:some View {
        HStack(alignment:.center,spacing:8) {
            Label(tr(notice.message),systemImage:"exclamationmark.triangle")
                .font(.footnote).fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:.infinity,alignment:.leading)
                .accessibilityIdentifier("history.saveNotice")
            Button {HistoryNotice.dismiss(notice)} label:{
                Image(systemName:"xmark.circle.fill").frame(width:44,height:44)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel("关闭").accessibilityIdentifier("history.dismissNotice")
        }
        .padding(.leading,16).padding(.trailing,4).padding(.vertical,4)
        .background(.bar)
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
                } else if let first {PhotoTile(source:first,postCover:true,thumbnailPixels:280)}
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
                        Text(item.sortDate,format:.dateTime.month(.twoDigits).day(.twoDigits)).fixedSize()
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
    @State private var projection=TransferProjection()
    @Environment(\.dismiss) private var dismiss
    private var record:HistoryItem {entry.record}
    private var current:HistoryEntry {
        HistoryEntry(record:record,files:refreshedFiles ?? entry.files)
    }
    private var canLoad:Bool {
        guard record.url.scheme=="https",record.url.absoluteString.address != nil else{return false}
        return record.url.path.count>1 || record.url.query != nil
    }
    private func syncFiles() async {
        // The timeline already supplies a verified set of local files.
        guard dismissOnSubmit else{return}
        let key=HistoryFavorites.key(record)
        guard let next=await projection.build(from:center,including:{$0.phase == .finished},using:{ files in
            let samePost=files.filter{!Task.isCancelled && HistoryFavorites.key(HistoryItem($0))==key}
            return Transfer.deduplicated(samePost,shouldCancel:{Task.isCancelled})
        }) else{return}
        if current.files.map(\.generation) != next.map(\.generation){refreshedFiles=next}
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
            .task(id:dismissOnSubmit ? center.events.summary.finishedRevision : nil){await syncFiles()}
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
        var refreshRedMedia = false
        if stored==nil {
            let existing=await record.snapshot()
            if Task.isCancelled {return}
            if let post=existing {
                RequestTrace.action("history.snapshot",trace:post.id,values:RequestTrace.result(post))
            } else {RequestTrace.action("history.missing",values:TracePrivacy.endpoint(record.url))}
            stored=existing
            if existing?.needsRedMediaRefresh == true {
                refreshRedMedia = true
                // Keep local files and captions visible. Old playback URLs
                // must not be selected before the new source check completes.
                stored?.removeUnclassifiedRedMedia()
            }
        }
        // Keep a stable viewer and selection when returning from full screen.
        // Pull to refresh when fresh source links or new renditions are needed.
        if !force,!refreshRedMedia,let stored,!stored.images.isEmpty || !stored.videos.isEmpty {return}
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
            if refreshRedMedia, result.videos.isEmpty && result.images.isEmpty && result.warning == nil {
                error=tr("无法解析此链接。");return
            }
            if !refreshRedMedia,let last=stored,(!last.images.isEmpty || !last.videos.isEmpty) &&
                (result.warning != nil || (result.images.isEmpty && result.videos.isEmpty) || (!last.videos.isEmpty && result.videos.isEmpty)) {
                error=tr("刷新失败，已保留上次结果。");return
            }
            stored=result
            await record.updateSnapshotAsync(result)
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
