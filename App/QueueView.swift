import Combine
import SwiftUI
import UIKit

private enum QueueDecision {
    case retry([Transfer],Set<UUID>)
    case save(QueueBatch,Set<UUID>)

    var title:String {
        switch self {
        case .retry(let items,let duplicates):
            if duplicates.isEmpty {return fmt("重试 %ld 项失败的下载？",items.count)}
            return items.count==1 ? tr("相册中已有此项目"):fmt("相册中已有 %ld 项",duplicates.count)
        case .save(_,let duplicates):return fmt("相册中已有 %ld 项",duplicates.count)
        }
    }
}

/// Only visible active rows need byte-level updates. Resync on appearance
/// because List may keep a recycled row offscreen without a subscription.
private struct RunningRow<Content:View>:View {
    let center:Transfers
    let initial:Transfer
    let content:(Transfer)->Content
    @State private var latest:Transfer?

    var body:some View {
        content(latest ?? initial)
            .onAppear {latest=center.transfer(initial.id)}
            .onReceive(center.updates(for:initial.id)){latest=$0}
    }
}

struct QueueView:View {
    let center:Transfers
    @ObservedObject private var events:TransferEvents
    let windowWidth:CGFloat
    @Binding private var destination: DownloadDestination?
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var listWidth:CGFloat=0
    private struct Revision: Equatable { let records: UInt; let scope: UUID? }
    @State private var history=[Transfer]()
    #if DEBUG && targetEnvironment(simulator)
    @State private var usingFilterFixture = false
    #endif
    @State private var historyScope: UUID?
    @State private var projection=TransferProjection()
    @State private var current:Transfer?
    private struct TaskLog:Identifiable {let id:String}
    @State private var logItem:TaskLog?
    @State private var sharing:ShareFiles?
    @State private var decision:QueueDecision?
    @State private var swipe = RecordSwipeState()
    private struct ArchiveQuery: Equatable {
        let search: String
        let filter: QueueFilter
        let locale: String
        let revision: UInt
    }
    private struct ArchiveRead: Equatable { let query: ArchiveQuery; let after: UUID? }
    private struct ArchiveWindow {
        var query: ArchiveQuery?
        var rows = [RecordArchive.Download]()
        var cursor: RecordArchive.Download?
        var shadowed = Set<UUID>()
        var ended = false
        var failed = false
    }
    @Environment(\.locale) private var locale
    @State private var archive = ArchiveWindow()
    @State private var archiveRevision: UInt = 0
    @State private var visibleLimit = QueueHistory.pageSize
    @State private var removingSnapshot: UUID?
    @State private var batchRemoval: Set<UUID>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var notice:String?
    @State private var search=""
    @State private var searching=false
    @State private var filter=QueueFilter.all
    @State private var depth=ListDepth()
    @State private var selectionDepth=ListDepth()
    @State private var selecting=false
    @State private var selection=Set<UUID>()
    @State private var busy=false
    @State private var progress=""

    init(center:Transfers,windowWidth:CGFloat,destination:Binding<DownloadDestination?> = .constant(nil)) {
        self.center=center
        self.windowWidth=windowWidth
        self.events=center.events
        self._destination=destination
    }

    // A matching result may have been hidden by an older successful copy in
    // deduplicated history. Resolve the exact IDs for the duration of this visit.
    private var scope: UUID? { destination?.ids == nil ? nil : destination?.id }
    private var completed: [Transfer] { historyScope == scope ? history : [] }
    private func rows(where include: (Transfer) -> Bool) -> [Transfer] {
        guard let ids=destination?.ids else{return center.rows.filter(include)}
        return ids.compactMap { id in
            guard let item=center.transfer(id), include(item) else{return nil}
            return item
        }
    }
    private func showAll() {
        destination=nil
        filter = .all
        search=""
        searching=false
    }
    private func matches(_ t:Transfer)->Bool {
        filter.matches(t) && (search.isEmpty || t.title.localizedCaseInsensitiveContains(search) || t.site.label.localizedCaseInsensitiveContains(search))
    }
    private var failed:[Transfer] {completed.filter{$0.phase == .failed && matches($0)}}
    private var ready:[Transfer] {completed.filter{$0.phase == .finished && matches($0)}}
    private var chosen:[Transfer] {ready.filter{selection.contains($0.id)}}

    var body:some View {
        NavigationStack {
            content
                .listStyle(.insetGrouped).scrollContentBackground(.hidden)
                .onGeometryChange(for:CGFloat.self){$0.size.width} action:{listWidth=$0}
                .frame(maxWidth:960).frame(maxWidth:.infinity)
                .background(TideBackground())
                .navigationTitle(selecting ? fmt("已选 %ld 项",selection.count):tr("下载"))
                .navigationBarTitleDisplayMode(selecting ? .inline:.automatic)
                .toolbar { controls }
                .safeAreaBar(edge:.bottom,spacing:0) {if selecting {batchBar}}
                .disabled(busy)
                .overlay {if busy {status}}
                .task(id:Revision(records:events.recordRevision,scope:scope)){await refresh()}
                .onReceive(events.updates.filter { $0.id == nil }) { _ in
                    // Membership edits/reset only, not progress. Reconsider an
                    // omitted snapshot if its local owner has actually vanished.
                    if archive.query?.revision == archiveRevision && archive.shadowed.contains(where: { center.transfer($0) == nil }) {
                        archiveRevision &+= 1
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: RecordStore.changed)) { _ in
                    archiveRevision &+= 1
                }
                .onChange(of:destination?.id,initial:true){_,target in
                    swipe.close()
                    visibleLimit = QueueHistory.pageSize
                    guard target != nil else{return}
                    search="";searching=false;filter = .all
                    current=nil;logItem=nil;decision=nil;notice=nil;sharing=nil
                    finishSelection()
                }
                #if DEBUG && targetEnvironment(simulator)
                .task {
                    let args=ProcessInfo.processInfo.arguments
                    if args.contains("-TideUITest") && args.contains("-TaskLogProbe") {
                        let rows=await DiagnosticLog.matching(package:nil,limit:1){$0.event == .httpFailure && $0.code==503}
                        if let key=rows.first?.fields?["transfer_id"] {logItem=TaskLog(id:key)}
                    }
                }
                #endif
                .onChange(of:search){_,_ in visibleLimit = QueueHistory.pageSize;swipe.close();pruneSelection()}
                .onChange(of:filter){_,_ in visibleLimit = QueueHistory.pageSize;swipe.close();pruneSelection()}
                .onChange(of:selection){_,_ in batchRemoval=nil}
                .onChange(of:selecting){_,_ in swipe.close();batchRemoval=nil}
                .onChange(of:current?.id){_,_ in swipe.close()}
                .onScrollPhaseChange { _, phase in if phase == .interacting { swipe.close() } }
                .sheet(item:$current){t in
                    NavigationStack{HistoryDetail(entry:HistoryEntry(record:HistoryItem(t),files:[t]),center:center,onSubmit:{
                        current=nil
                        if destination != nil {showAll()}
                    })}
                        .mediaPage(in:windowWidth)
                }
                .sheet(item:$sharing){selection in SystemShare(selection:selection)}
                .sheet(item:$logItem){item in
                    NavigationStack {
                        DiagnosticDetailView(taskKey:item.id)
                            .toolbar {
                                ToolbarItem(placement:.cancellationAction){
                                    Button("关闭",systemImage:"xmark"){logItem=nil}
                                }
                            }
                    }.mediaPage(in:windowWidth)
                }
                .alert(notice ?? "",isPresented:Binding(get:{notice != nil},set:{if !$0 {notice=nil}})){
                    Button("完成",role:.cancel){}
                }
                .alert(decision?.title ?? "",
                    isPresented:Binding(get:{decision != nil},set:{if !$0 {decision=nil}}),
                    presenting:decision){value in
                    choices(value)
                }
        }.tabRoot(current==nil && logItem==nil && !selecting)
    }

    private var runningRows:[Transfer] {
        let rows=self.rows{$0.active && matches($0)}
        #if DEBUG && targetEnvironment(simulator)
        let args=ProcessInfo.processInfo.arguments
        if args.contains("-TideUITest"),args.contains("-QueuePauseProbe"),
           var start=center.rows.first(where:{$0.phase == .finished}) {
            start.id=UUID(uuidString:"00000000-0000-4000-8000-000000000003")!
            start.phase = .running;start.progress=0;start.message=""
            start.receivedBytes=nil;start.saved=false
            var small=start
            small.id=UUID(uuidString:"00000000-0000-4000-8000-000000000004")!
            small.observe(bytes:524288,expected:1024000000,part:0,partner:false)
            return [start,small]+rows
        }
        #endif
        return rows
    }

    private var pausedRows:[Transfer] {
        let rows=self.rows{$0.canResume && matches($0)}
        #if DEBUG && targetEnvironment(simulator)
        let args=ProcessInfo.processInfo.arguments
        if args.contains("-TideUITest"),args.contains("-QueuePauseProbe"),
           var example=center.rows.first(where:{$0.phase == .finished}){
            example.id=UUID(uuidString:"00000000-0000-4000-8000-000000000001")!
            example.phase = .paused;example.progress=0.43
            example.message=tr("已暂停")
            example.saved=false
            return [example]+rows
        }
        #endif
        return rows
    }
    @ViewBuilder private var content:some View {
        if selecting {
            let items=ready
            List(selection:$selection) {
                ForEach(items.enumerated(),id:\.element.id){offset,t in
                    summary(t).padding(.vertical,6).tag(t.id)
                        .observeDepth(selectionDepth,id:t.id,offset:offset)
                }
            }
            .jumpToTop(selectionDepth,first:items.first?.id,last:items.last?.id,count:items.count)
            .environment(\.editMode,.constant(.active))
        } else {
            let running=runningRows
            let paused=pausedRows
            let window = currentArchive
            let page = historyPage(window)
            let results = page.rows
            let read = page.needsArchive && !window.failed ? ArchiveRead(query: archiveQuery, after: window.cursor?.id) : nil
            List {
                if (destination?.ids != nil || filter != .all) && (!running.isEmpty || !paused.isEmpty || !results.isEmpty) {
                    Section {
                        HStack {
                            Label(filter == .all ? tr("本次下载") : tr(filter.rawValue),systemImage:filter.icon).foregroundStyle(Color.tide)
                            Text(String(running.count+paused.count+results.count) + (page.hasMore ? "+" : "")).monospacedDigit().foregroundStyle(.secondary)
                            Spacer()
                            Button("显示全部",action:showAll).buttonStyle(.borderless)
                        }.font(.subheadline)
                    }
                }
                if !running.isEmpty {
                    Section {
                        ForEach(running.enumerated(),id:\.element.id){i,t in
                            RunningRow(center:center,initial:t){row($0)}
                                .observeDepth(depth,id:t.id,offset:i)
                        }
                    } header:{
                        HStack {
                            Text("进行中")
                            Spacer()
                            let tasks=running.filter(\.canPause)
                            if tasks.count>1 {
                                Button("全部暂停"){for t in tasks {center.pause(t)}}
                            }
                        }
                    }
                }
                if !paused.isEmpty {
                    Section {
                        ForEach(paused.enumerated(),id:\.element.id){i,t in row(t).observeDepth(depth,id:t.id,offset:running.count+i)}
                    } header:{
                        HStack {
                            Text("已暂停")
                            Spacer()
                            if paused.count>1 {
                                Button("全部继续"){resume(paused)}
                            }
                        }
                    }
                }
                if !results.isEmpty {
                    Section {
                        ForEach(results.enumerated(),id:\.element.id){i,item in
                            historyRow(item).observeDepth(depth,id:item.id,offset:running.count+paused.count+i)
                        }
                    }
                }
                if window.failed {
                    ReadRetryBanner(source: .downloads) { archive.failed = false }
                }
                if read != nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else if page.hasMore && (!window.failed || window.rows.isEmpty) {
                    Button("加载更多") { visibleLimit += QueueHistory.pageSize }
                        .accessibilityIdentifier("queue.loadMore")
                }
            }
            .task(id: read) { if let read { await readArchive(read) } }
            .id(destination?.id)
            .jumpToTop(depth,first:running.first?.id ?? paused.first?.id ?? results.first?.id,
                       last:results.last?.id ?? paused.last?.id ?? running.last?.id,count:running.count+paused.count+results.count)
            .refreshable{archiveRevision &+= 1;await center.reload(requireFresh:true);center.reconcileStalled()}
            .overlay {
                if let ids=destination?.ids, !ids.contains(where:{center.transfer($0) != nil}) {
                    ContentUnavailableView {
                        Label("相关下载记录已移除。",systemImage:"tray")
                    } actions:{Button("显示全部",action:showAll)}
                } else if running.isEmpty && paused.isEmpty && results.isEmpty && read == nil && !window.failed {
                    if filter != .all {
                        ContentUnavailableView {
                            Label("无匹配的下载",systemImage:"line.3.horizontal.decrease.circle")
                        } description:{Text(tr(filter.rawValue))} actions:{Button("显示全部",action:showAll)}
                    }else if !search.isEmpty {ContentUnavailableView.search(text:search)}
                    else if center.rows.isEmpty {
                        ContentUnavailableView("暂无下载",systemImage:"arrow.down.circle",description:Text("选择图片或视频后，进度会显示在这里。"))
                    }
                }
            }
            .searchable(text:$search,isPresented:$searching,placement:.navigationBarDrawer(displayMode:.automatic),prompt:"搜索标题或平台")
        }
    }

    @ToolbarContentBuilder private var controls:some ToolbarContent {
        if selecting {
            ToolbarItem(placement:.topBarLeading) {
                let all=selection.count==ready.count
                Button(all ? tr("取消全选"):tr("全选")){
                    selection=all ? []:Set(ready.map(\.id))
                }.disabled(busy)
            }
            ToolbarItem(placement:.topBarTrailing) {
                Button("取消"){finishSelection()}.disabled(busy)
            }
        } else {
            if !ready.isEmpty {
                ToolbarItem(placement:.topBarTrailing) {
                    Button("选择"){selecting=true}.disabled(busy)
                }
            }
            if !center.rows.isEmpty || !archive.rows.isEmpty || filter != .all || !search.isEmpty {
                ToolbarItem(placement:.topBarTrailing) {
                    Menu {
                        Picker("下载状态",selection:$filter){
                            ForEach(QueueFilter.allCases){option in
                                Label(tr(option.rawValue),systemImage:option.icon).tag(option)
                            }
                        }.pickerStyle(.inline)
                        let problems=failed
                        if !problems.isEmpty {
                            Divider()
                            Button(fmt("重试失败项（%ld）",problems.count),systemImage:"arrow.clockwise"){
                                retry(problems)
                            }
                            if problems.contains(where:{$0.source != nil}) {
                                Button("复制失败链接",systemImage:"link"){copySources(problems)}
                            }
                        }
                        if filter == .album || scope != nil {
                            let missing=ready.filter{$0.album && !$0.saved}
                            if !missing.isEmpty {
                                Button("重新存入相册",systemImage:"photo.badge.plus"){checkAlbum(QueueBatch(items:missing))}
                            }
                        }
                    } label:{
                        Label("筛选下载",systemImage:filter == .all ? "line.3.horizontal.decrease.circle":"line.3.horizontal.decrease.circle.fill")
                    }.disabled(busy).accessibilityIdentifier("queue.filter")
                }
            }
        }
    }

    private var batchBar:some View {
        HStack(spacing:16) {
            if let pending = batchRemoval, pending == selection {
                Button("取消") { batchRemoval=nil }
                Button(role:.destructive) {
                    guard pending == Set(chosen.map(\.id)) else { batchRemoval=nil;return }
                    center.remove(chosen)
                    finishSelection()
                } label: {
                    Label(fmt("确认删除 %ld 项",pending.count),systemImage:"trash.fill")
                        .fontWeight(.semibold).frame(maxWidth:320)
                }
                .buttonStyle(.glassProminent).tint(.red).accessibilityHint(tr("保留相册和历史记录。"))
            } else {
                Button("分享",systemImage:"square.and.arrow.up"){shareBatch(QueueBatch(items:chosen))}
                    .labelStyle(.iconOnly)
                Button {checkAlbum(QueueBatch(items:chosen))} label:{
                    Label("存入相册",systemImage:"photo.badge.plus").foregroundStyle(Color.onAction)
                }.buttonStyle(.glassProminent).tint(.action)
                Button("删除",systemImage:"trash",role:.destructive){batchRemoval=selection}
                    .labelStyle(.iconOnly)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration:0.28),value:batchRemoval)
        .controlSize(.large).buttonStyle(.glass)
        .disabled(selection.isEmpty || busy)
        .padding(.horizontal).padding(.vertical,6)
        .frame(maxWidth:.infinity)
    }

    private var status:some View {
        HStack(spacing:10) {
            ProgressView()
            Text(progress).font(.subheadline).monospacedDigit()
        }.padding().background(.regularMaterial,in:.capsule)
    }

    @ViewBuilder private func choices(_ value:QueueDecision)->some View {
        switch value {
        case .retry(let items,let existing):
            if existing.isEmpty {
                Button("重试"){commitRetry(items)}
            } else {
                let remaining=items.filter{!existing.contains($0.id)}
                if !remaining.isEmpty {
                    Button(fmt("仅重试非重复项（%ld）",remaining.count)){commitRetry(remaining)}
                }
                Button("保留重复项并重试"){commitRetry(items)}
            }
        case .save(let batch,let existing):
            let count=batch.items.count-existing.count
            if count>0 {
                Button(fmt("仅存入非重复项（%ld）",count)){save(batch,skipping:existing)}
            }
            Button(fmt("保留重复项并全部存入（%ld）",batch.items.count)){save(batch,skipping:[])}
        }
        Button("取消",role:.cancel){}
    }

    private func summary(_ item:Transfer)->some View {
        let compact=(listWidth>0 && listWidth<375) || (selecting && listWidth<430)
        let roomy=listWidth>=680 && !textSize.isAccessibilitySize
        let thumb:CGFloat=compact ? 52:roomy ? 84:72
        return HStack(spacing:compact ? 8:12) {
            TransferPreview(item:item).frame(width:thumb,height:thumb+10).clipShape(.rect(cornerRadius:14))
            VStack(alignment:.leading,spacing:5){
                Text(item.title).font(.headline).lineLimit(textSize.isAccessibilitySize ? nil:roomy ? 2:1)
                Text(item.asset.quality).font(.caption).foregroundStyle(.secondary).lineLimit(textSize.isAccessibilitySize ? nil:2)
                TransferReadout(item:item)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.contentShape(.rect)
    }

    private func swipeKey(_ item: Transfer) -> String {
        item.id.uuidString + item.generation.uuidString
    }
    private func leadingAction(_ item: Transfer) -> RecordAction {
        if item.canResume { return RecordAction(tr("继续下载"),"play.fill") { resume([item]) } }
        if item.phase != .finished { return RecordAction(tr("重试"),"arrow.clockwise") { retry([item]) } }
        return RecordAction(tr("分享"),"square.and.arrow.up") { share(item) }
    }
    @ViewBuilder private func row(_ item:Transfer)->some View {
        if item.active {
            rowContent(item)
                .swipeActions(edge:.leading,allowsFullSwipe:true) {
                    if item.canPause {
                        Button("暂停下载",systemImage:"pause.fill"){center.pause(item)}.tint(.orange)
                    }
                }
                .swipeActions(edge:.trailing,allowsFullSwipe:false) {
                    if item.canPause {
                        Button("取消下载",systemImage:"xmark.circle",role:.destructive){center.cancel(item)}
                    }
                }
        } else {
            let action = item.canResume ? nil : RecordAction(tr("分享"),"square.and.arrow.up") { share(item) }
            RecordSwipeRow(key:swipeKey(item),state:$swipe,leading:leadingAction(item),secondary:action,
                           hint:tr("保留相册和历史记录。"),remove:{center.remove(item)}) {
                rowContent(item)
            }
        }
    }
    private func rowContent(_ item:Transfer)->some View {
        let compact=listWidth>0 && listWidth<375
        let roomy=listWidth>=680 && !textSize.isAccessibilitySize
        let layout=textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:10)):AnyLayout(HStackLayout(spacing:compact ? 8:12))
        return layout {
            if item.phase == .finished {
                Button {current=item} label:{summary(item)}.buttonStyle(.plain)
            } else {summary(item)}
            HStack(spacing:0) {
                if textSize.isAccessibilitySize {Spacer(minLength:0)}
                if item.canPause || item.canResume {
                    Button {
                        if item.canPause {center.pause(item)} else {resume([item])}
                    } label:{
                        Label(item.canPause ? tr("暂停下载"):tr("继续下载"),systemImage:item.canPause ? "pause.circle":"play.circle")
                            .labelStyle(.iconOnly).font(.title2).frame(width:44,height:44).contentShape(.rect)
                    }.buttonStyle(.borderless)
                } else if roomy && item.phase == .finished {
                    Button {share(item)} label:{
                        Label("分享",systemImage:"square.and.arrow.up").labelStyle(.iconOnly).frame(width:44,height:44).contentShape(.rect)
                    }.buttonStyle(.borderless)
                }
                itemMenu(item)
            }
        }.padding(.vertical,6)
    }
    private func itemMenu(_ item:Transfer)->some View {
        Menu {
            Button("任务日志",systemImage:"doc.text.magnifyingglass"){
                logItem=TaskLog(id:RequestTrace.short(item.id))
            }
            if let u=item.asset.urls.first {Button("复制链接",systemImage:"link"){UIPasteboard.general.string=u.absoluteString}}
            if item.canPause {
                Button("暂停下载",systemImage:"pause.fill"){center.pause(item)}
                Button("取消下载",role:.destructive){center.cancel(item)}
            }
            if !item.active {
                if item.canResume {
                    Button("继续下载",systemImage:"play.fill"){resume([item])}
                } else {
                    if item.phase == .finished {
                        Button(item.saved ? tr("再次存入相册"):tr("存入相册"),systemImage:"photo"){checkAlbum(QueueBatch(items:[item]))}
                    } else {
                        Button("重试",systemImage:"arrow.clockwise"){retry([item])}
                    }
                    if item.phase == .finished && item.asset.kind == .live {
                        Button("分享实况照片",systemImage:"square.and.arrow.up"){share(item)}
                    }else{
                        ForEach(item.exportFiles,id:\.self){u in
                            ShareLink(item:u){Label(tr("导出 ")+u.lastPathComponent,systemImage:"square.and.arrow.up")}
                        }
                    }
                }
                Button("删除本地记录",systemImage:"trash",role:.destructive){swipe.arm(swipeKey(item))}
            }
        } label:{Image(systemName:"ellipsis.circle").font(.title2).frame(width:44,height:44).contentShape(.rect)}

    }

    private var archiveQuery: ArchiveQuery {
        ArchiveQuery(search: search, filter: filter, locale: locale.identifier, revision: archiveRevision)
    }

    private var currentArchive: ArchiveWindow {
        // A notification/deep link is scoped to actual local tasks. V1 also
        // has no field that can establish a historical album-write failure.
        if scope != nil || filter == .album { return ArchiveWindow(ended: true) }
        return archive.query == archiveQuery ? archive : ArchiveWindow()
    }

    private func historyPage(_ window: ArchiveWindow) -> QueueHistory.Page {
        // On an initial read failure keep the local list usable. A failed
        // append keeps its already published prefix and can retry in place.
        QueueHistory.window(local: completed, archive: window.rows,
                            frontier: window.cursor, archiveEnded: window.ended || (window.failed && window.rows.isEmpty),
                            limit: scope == nil ? visibleLimit : .max,
                            localMatches: { item in
                                guard matches(item) else { return false }
                                #if DEBUG && targetEnvironment(simulator)
                                if usingFilterFixture { return true }
                                #endif
                                // The asynchronous content-dedup projection may lag a
                                // removal/retry. Do not show a stale local copy alongside
                                // its snapshot or in both the live and history sections.
                                guard let live = center.transfer(item.id) else { return false }
                                return live.generation == item.generation && live.phase == item.phase
                            }, owns: { center.transfer($0) != nil })
    }

    @ViewBuilder private func historyRow(_ item: QueueHistoryRow) -> some View {
        switch item {
        case .local(let live): row(live)
        case .snapshot(let snapshot):
            DownloadSnapshotRow(item: snapshot, swipe: $swipe,
                                share: { sharing = ShareFiles(files: [$0]) },
                                remove: { removeSnapshot(snapshot.id) })
                .disabled(removingSnapshot != nil)
        }
    }

    /// Keyed by query and raw database cursor, not the transfer revision.
    /// Byte events only update RunningRow. A new live ID is suppressed at
    /// display time even if this worker has already read its snapshot.
    private func readArchive(_ read: ArchiveRead) async {
        let cursor = currentArchive.cursor
        guard read.query == archiveQuery, cursor?.id == read.after else { return }
        if cursor == nil && !read.query.search.isEmpty {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        let worker = Task.detached(priority: .userInitiated) {
            try RecordStore.page(before: cursor, search: read.query.search, limit: QueueHistory.pageSize + 1,
                                 matching: { read.query.filter.matches($0) })
        }
        let outcome = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        guard !Task.isCancelled, scope == nil, read.query == archiveQuery,
              currentArchive.cursor?.id == read.after else { return }
        var updated = archive.query == read.query ? archive : ArchiveWindow(query: read.query)
        switch outcome {
        case .success(let page):
            let batch = page.prefix(QueueHistory.pageSize)
            for item in batch {
                // Do not retain or repeatedly walk a whole library of
                // suppressed payloads just to fill one visible page.
                if center.transfer(item.id) != nil { updated.shadowed.insert(item.id) }
                else { updated.rows.append(item) }
            }
            updated.cursor = batch.last ?? cursor
            updated.ended = page.count <= QueueHistory.pageSize
            updated.failed = false
        case .failure: updated.failed = true
        }
        archive = updated
    }

    private func removeSnapshot(_ id: UUID) {
        guard removingSnapshot == nil, center.transfer(id) == nil else { return }
        removingSnapshot = id
        Task { @MainActor in
            defer { removingSnapshot = nil }
            do {
                try await Task.detached(priority: .userInitiated) { try RecordStore.delete(id) }.value
                NotificationCenter.default.post(name: RecordStore.changed, object: nil)
            } catch { notice = tr("无法读写记录。请检查文件和可用空间后重试。") }
        }
    }

    private func refresh() async {
        if let scope {
            history=rows{!$0.active && !$0.canResume}
            historyScope=scope
            pruneSelection()
            return
        }
        guard let result=await projection.build(from:center,including:{!$0.active && !$0.canResume},using:{
            QueueHistory.sortedLocal(Transfer.deduplicated($0,shouldCancel:{Task.isCancelled}))
        }) else{return}
        history=result
        historyScope=nil
        pruneSelection()
        #if DEBUG && targetEnvironment(simulator)
        let args=ProcessInfo.processInfo.arguments
        if args.contains("-TideUITest") && args.contains("-QueueFilterProbe") {
            usingFilterFixture = true
            let preview=SimulatorProbe.example().images[0].urls[0]
            history=BatchProbe.makePosts(preview).prefix(2).compactMap { result -> Transfer? in
                guard let post=result.post,let asset=post.images.first ?? post.videos.first else{return nil}
                var item=Transfer(title:post.title,site:post.site,asset:asset,album:true,retries:2,source:post.source)
                item.phase = .failed
                item.message=URLError(.timedOut).localizedDescription
                return item
            }
            filter = .failed
        }
        if args.contains("-TideUITest") && args.contains("-BatchProbe") && !ready.isEmpty {
            selecting=true
            selection=Set(ready.prefix(2).map(\.id))
        }
        #endif
    }
    private func pruneSelection(){
        guard selecting else{return}
        let keys=Set(ready.map(\.id))
        selection.formIntersection(keys)
        if keys.isEmpty {finishSelection()}
    }
    private func finishSelection(){
        selecting=false
        batchRemoval=nil
        selection.removeAll()
    }

    private func run(_ label:String,stage:String,_ operation:@escaping @MainActor () async throws -> Void){
        guard !busy else{return}
        busy=true
        progress=tr(label)
        Task { @MainActor in
            defer {busy=false;progress=""}
            do {try await operation()}
            catch is CancellationError {return}
            catch {
                DiagnosticLog.record(.operationError,code:(error as NSError).code,
                    fields:RequestTrace.error(error).merging(["stage":"queue","operation":stage]){$1})
                notice=error.localizedDescription
            }
        }
    }
    private func copySources(_ items:[Transfer]){
        var seen=Set<String>()
        let links=items.compactMap(\.source).filter{WebLink.isPublic($0) && seen.insert(ShareLinks.key($0)).inserted}
        guard !links.isEmpty else{notice=tr("没有识别到有效链接");return}
        UIPasteboard.general.string=links.map(\.absoluteString).joined(separator:"\n")
        RequestTrace.action("downloads.copy_failed",values:["count":String(links.count)])
        notice=fmt("已复制 %ld 项",links.count)
    }
    private func resume(_ selection:[Transfer]){
        center.resume(selection){notice=tr("任务已在下载列表中")}
    }
    private func retry(_ items:[Transfer]){
        run("核对相册…",stage:"album.check"){
            let candidates=Transfer.retryCandidates(items,in:center.rows,includeCancelled:items.count==1)
            guard !candidates.isEmpty else{notice=tr("没有可重试的任务");return}
            let existing=await AlbumDuplicates.matchingTransfers(candidates)
            if existing.isEmpty && candidates.count==1 {commitRetry(candidates)}
            else {decision = .retry(candidates,existing)}
        }
    }
    private func commitRetry(_ items:[Transfer]){
        let pending=Transfer.retryCandidates(items,in:center.rows,includeCancelled:items.count==1)
        guard !pending.isEmpty else{notice=tr("没有可重试的任务");return}
        RequestTrace.action("downloads.retry",values:["count":String(pending.count),"skipped":String(items.count-pending.count)])
        center.retryConfirmed(pending){notice=tr("没有可重试的任务")}
        if filter == .failed || filter == .cancelled {filter = .all}
    }
    private func checkAlbum(_ batch:QueueBatch){
        guard !batch.items.isEmpty else{return}
        run("核对相册…",stage:"album.check"){
            guard await Library.prepare() else {throw Problem("请允许添加到相册，文件仍保留在下载中。")}
            let existing=await batch.duplicates()
            RequestTrace.action("downloads.album_check",values:["count":String(batch.items.count),"duplicates":String(existing.count)])
            if existing.isEmpty {await storeItems(batch,skipping:[])}
            else {decision = .save(batch,existing)}
        }
    }
    private func save(_ batch:QueueBatch,skipping:Set<UUID>){
        run("存入相册",stage:"album.save"){await storeItems(batch,skipping:skipping)}
    }
    private func storeItems(_ batch:QueueBatch,skipping:Set<UUID>) async {
        var failedItems=Set<UUID>()
        let result=await batch.save(to:center,skipping:skipping,onFailure:{failedItems.insert($0)}){done,total in
            progress=fmt("存入相册 %ld / %ld",done,total)
        }
        if result.failed>0 {
            if selecting {selection=failedItems}
            notice=fmt("已存入 %ld 项，失败 %ld 项",result.saved,result.failed)
        } else if selecting {
            finishSelection()
            notice=fmt("已存入相册 %ld 项",result.saved)
        }
    }
    private func shareBatch(_ batch:QueueBatch){
        guard !batch.items.isEmpty else{return}
        RequestTrace.action("downloads.share",values:["count":String(batch.items.count)])
        run("准备分享…",stage:"download.share"){
            let export=try await batch.prepareShare()
            sharing=ShareFiles(files:export.files,export:export)
        }
    }
    private func share(_ t:Transfer){
        guard !t.active && !t.canResume else{return}
        RequestTrace.action("download.share",trace:t.traceID,task:t.id,values:t.traceFields)
        if t.phase == .finished {
            if t.asset.kind == .live {shareBatch(QueueBatch(items:[t]));return}
            let files=QueueBatch(items:[t]).files
            if files.isEmpty {notice=tr("本机文件不完整，请重新下载。")}
            else {sharing=ShareFiles(files:files)}
        } else if !t.exportFiles.isEmpty {sharing=ShareFiles(files:t.exportFiles)}
        else if let link=t.source ?? t.asset.urls.first {sharing=ShareFiles(files:[link])}
    }
}
