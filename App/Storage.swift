import Foundation
import SwiftUI
import Photos

struct DiskReport:Sendable {
    var bundle:Int64=0
    var downloads:Int64=0
    var previews:Int64=0
    var network:Int64=0
    var logs:Int64=0
    var index:Int64=0
    var details:Int64=0
    var legacy:Int64=0
    var other:Int64=0
    var cache:Int64 {previews+network+logs}
    var total:Int64 {bundle+downloads+cache+index+details+legacy+other}
    var deviceFree:Int64=0
    static func bytes(_ value:Int64)->String {
        if value==0 {return "0 KB"}
        return ByteCountFormatter.string(fromByteCount:value,countStyle:.file)
    }
}
enum LocalStorage {
    private static let fm=FileManager.default
    private static let scratch=StorageMaintenance.scratchRoots
    private static let keys:Set<URLResourceKey>=[.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey,
                                                .totalFileAllocatedSizeKey,.fileAllocatedSizeKey,.fileSizeKey]
    private static func scan(_ dir:URL,skipping:Set<String>=[],each:(URL,Int64)->Void) {
        guard !Task.isCancelled,StorageMaintenance.directory(dir),
              let files=fm.enumerator(at:dir,includingPropertiesForKeys:Array(keys)) else{return}
        for case let url as URL in files {
            if Task.isCancelled {break}
            guard let info=try? url.resourceValues(forKeys:keys) else{files.skipDescendants();continue}
            if info.isSymbolicLink==true || (info.isDirectory==true && skipping.contains(url.standardizedFileURL.path)) {
                files.skipDescendants()
                continue
            }
            guard info.isRegularFile==true else{continue}
            each(url,max(0,Int64(info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0)))
        }
    }
    struct ThumbnailContext:Sendable {
        var protected=Set<UUID>()
        var promised:Int64=0
    }
    // Capture just the IDs, never pin an entire queue during disk enumeration.
    @MainActor static func thumbnailContext()->ThumbnailContext {
        let center=Transfers.shared
        var result=ThumbnailContext(promised:center.monitor.reserved)
        guard center.activeCount>0 else{return result}
        result.protected.reserveCapacity(center.activeCount)
        let rows=center.rows
        for i in rows.indices where rows[i].active {result.protected.insert(rows[i].id)}
        return result
    }
    static func thumbnailBudget(promised:Int64)->StorageMaintenance.ThumbnailBudget {
        StorageMaintenance.ThumbnailBudget(available:DownloadBudget.freeBytes(at:Space.root),
            reserve:DownloadBudget.reserve,promised:promised)
    }
    static func trimThumbnails(all:Bool,context:ThumbnailContext) {
        let budget=thumbnailBudget(promised:context.promised)
        StorageMaintenance.trimThumbnails(in:Space.root,all:all,maxBytes:budget.bytes,
            maxCount:budget.count,keeping:context.protected)
    }
    static func report(keeping protected:Set<UUID>=[]) async->DiskReport {
        var r=DiskReport()
        // Enumerate each physical tree once even without an App Group. iOS
        // exposes the same home through /var and /private/var aliases.
        let home=URL(fileURLWithPath:NSHomeDirectory(),isDirectory:true).resolvingSymlinksInPath()
        let pairs=URL.cachesDirectory.appendingPathComponent("TidePaired",isDirectory:true)
        let temp=scratch.map{URL.temporaryDirectory.appendingPathComponent($0,isDirectory:true)}
        let skip=Set(([Space.root,DiagnosticLog.directory,pairs]+temp)
            .filter(StorageMaintenance.directory).map{$0.resolvingSymlinksInPath().path})
        scan(Bundle.main.bundleURL){_,n in r.bundle+=n}
        scan(home,skipping:skip){_,n in r.other+=n}
        // URLCache's files are part of the home scan. Never subtract this
        // estimate from history or account files in a separate container.
        r.network=max(0,Int64(URLCache.shared.currentDiskUsage))
        r.other=max(0,r.other-r.network)
        scan(DiagnosticLog.directory){url,n in
            if url.deletingLastPathComponent().path==DiagnosticLog.directory.path {r.logs+=n}
            else {r.other+=n}
        }
        let occupied=await PairCache.shared.occupiedKeys()
        scan(pairs){url,n in
            let parts=url.pathComponents
            let depth=pairs.pathComponents.count
            if parts.count>depth+1 && StorageMaintenance.digest(parts[depth]) && !occupied.contains(parts[depth]) {r.previews+=n}
            else {r.other+=n}
        }
        for root in temp {
            let depth=root.pathComponents.count
            let exports=root.lastPathComponent=="TideExports"
            scan(root){url,n in
                let parts=url.pathComponents
                guard parts.count>depth+1,UUID(uuidString:parts[depth]) != nil else{r.other+=n;return}
                let owner=root.appendingPathComponent(parts[depth],isDirectory:true)
                let active=exports ? StorageMaintenance.ExportLease.active(owner):MovieFolders.active(owner)
                if active {r.other+=n} else {r.previews+=n}
            }
        }
        let depth=Space.root.pathComponents.count
        let indexFiles:Set<String>=["history.sqlite","history.sqlite-wal","history.sqlite-shm",
                                    "history.sqlite-journal","history.ready"]
        scan(Space.root){url,n in
            let parts=url.pathComponents
            if parts.count==depth+1 {
                if indexFiles.contains(url.lastPathComponent) {r.index+=n}
                else if url.lastPathComponent=="history.json" {r.legacy+=n}
                else {r.other+=n}
                return
            }
            if parts.count>depth+1 && parts[depth]=="Details" {r.details+=n;return}
            guard parts.count>depth+1,let id=UUID(uuidString:parts[depth]) else{r.other+=n;return}
            if parts.count==depth+2 && StorageMaintenance.Thumbnail.owns(url.lastPathComponent) {
                if protected.contains(id) {r.other+=n} else {r.previews+=n}
            }
            else if url.lastPathComponent=="task.json" || url.lastPathComponent=="plan.json" {r.other+=n}
            else {r.downloads+=n}
        }
        r.deviceFree=(try? home.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        return r
    }
    static func trim(all:Bool,context:ThumbnailContext=ThumbnailContext()) {
        guard !Task.isCancelled else{return}
        StreamRetirement.sweep(in:Space.root)
        trimThumbnails(all:all,context:context)
        for name in scratch {
            guard !Task.isCancelled else{return}
            let root=URL.temporaryDirectory.appendingPathComponent(name,isDirectory:true)
            StorageMaintenance.trimScratch(in:root) { folder in
                name=="TideExports" ? StorageMaintenance.ExportLease.active(folder):MovieFolders.active(folder)
            }
        }
        HistoryItem.maintainSnapshots()
        PhotoIndex.maintain()
    }
    private struct Completed:Sendable {
        let id:UUID
        let generation:UUID
        let names:Transfer.OutputNames
    }
    private static func completed(_ rows:[Transfer])->[Completed] {
        var items=[Completed]()
        items.reserveCapacity(rows.count)
        for i in rows.indices where rows[i].phase == .finished {
            items.append(Completed(id:rows[i].id,generation:rows[i].generation,names:rows[i].outputNames))
        }
        return items
    }
    static func recoverScratch(force:Bool) async {
        let key="storage.lastCompletedTransferCleanup"
        let now=Date()
        if !force,let last=Space.defaults.object(forKey:key) as? Date,
           (0..<86400).contains(now.timeIntervalSince(last)){return}
        let root=Space.root
        guard !Task.isCancelled,StorageMaintenance.directory(root) else{return}
        let finished=await MainActor.run {completed(Transfers.shared.rows)}
        let worker=Task.detached(priority:.background) {
            for item in finished {
                if Task.isCancelled {return false}
                let folder=root.appendingPathComponent(item.id.uuidString,isDirectory:true)
                let result=folder.appendingPathComponent(item.names.result,isDirectory:false)
                let results=item.names.kind == .live ? [result,folder.appendingPathComponent("paired.mov",isDirectory:false)]:[result]
                StorageMaintenance.trimCompleted(folder,outputs:results,generation:item.generation,
                                                finishedPhase:Transfer.Phase.finished.rawValue,now:now)
            }
            return !Task.isCancelled
        }
        let complete=await withTaskCancellationHandler {await worker.value} onCancel:{worker.cancel()}
        if complete {Space.defaults.set(now,forKey:key)}
    }
    @discardableResult static func clear() async -> Bool {
        await Transfers.shared.prepare()
        guard await Transfers.shared.inventoryCurrent else {return false}
        await StorageSchedule.shared.clear { await clearNow() }
        await Transfers.shared.retryDeferredRecords()
        return true
    }

    private static func clearNow() async {
        _=await DiagnosticLog.clear()
        await ImagePipeline.shared.purge()
        AlbumPreview.purge()
        await MainActor.run { ActivityArtwork.purge() }
        await PreviewIndex.shared.purge()
        await RecordCoverStore.shared.purge()
        await HistoryCoverStore.shared.purge()
        await PairCache.shared.purge()
        await MediaSize.shared.purge()
        await PhotoInspector.shared.purge()
        await recoverScratch(force:true)
        let context=await thumbnailContext()
        URLCache.shared.removeAllCachedResponses()
        trim(all:true,context:context)
    }
    static func scheduleMaintenance() async {
        await StorageSchedule.shared.followForeground {
            guard !Task.isCancelled else{return}
            await maintain()
        }
    }

    private static func maintain() async {
        await DiagnosticLog.maintain()
        guard !Task.isCancelled else{return}
        await PairCache.shared.trim()
        guard !Task.isCancelled else{return}
        let context=await thumbnailContext()
        trim(all:false,context:context)
        guard !Task.isCancelled else{return}
        await recoverScratch(force:false)
    }
}
struct StorageView:View {
    @Environment(\.colorSchemeContrast) private var contrast
    private var clearInk:Color {contrast == .increased ? .strongCacheAction:.cacheAction}
    @State private var library:PhotoIndex.Totals?
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var snapshot:DiskReport?
    @State private var confirm=false
    @State private var working=false
    @State private var result=""
    @State private var refreshID=UUID()
    @State private var scan:Task<(DiskReport,PhotoIndex.Totals),Never>?
    var body:some View {
        List {
            if let r=snapshot {
                Section {
                    VStack(alignment:.leading,spacing:10) {
                        Text(DiskReport.bytes(r.total)).font(.largeTitle.bold()).monospacedDigit()
                        if r.total>0 {
                            ProgressView(value:Double(r.cache),total:Double(r.total))
                                .accessibilityLabel("可清理缓存")
                        }
                        Text(fmt("设备可用空间 %@",DiskReport.bytes(r.deviceFree))).font(.footnote).foregroundStyle(.secondary)
                    }.padding(.vertical,6)
                    amount("应用程序","app",r.bundle)
                    amount("本机下载文件","arrow.down.circle",r.downloads)
                    amount("图片与视频缓存","photo.on.rectangle",r.previews)
                    amount("网络缓存","network",r.network)
                    amount("日志缓存","doc.zipper",r.logs)
                    amount("其他数据","ellipsis.circle",r.other)
                }header:{Text("应用占用")}
                Section {
                    amount("记录与收藏","clock",r.index)
                    amount("离线详情与文案","doc.text",r.details)
                    if r.legacy>0 {amount("旧版历史文件","archivebox",r.legacy)}
                }header:{Text("历史")}footer:{
                    if r.legacy>0 {
                        Text("旧版文件迁移成功满 7 天后，校验通过才会自动回收。")
                    }
                }
                gallery
                Section{
                    Button(role:.destructive){confirm=true}label:{
                        HStack{
                            Label {Text("清除缓存").foregroundStyle(clearInk)} icon:{
                                Image(systemName:"trash").foregroundStyle(Color.tide)
                            }
                            Spacer()
                            if working {ProgressView().tint(.tide)}
                            else {Text(DiskReport.bytes(r.cache)).monospacedDigit().foregroundStyle(clearInk)}
                        }.contentShape(.rect)
                    }.tint(clearInk).disabled(working)
                    if !result.isEmpty {Text(result).font(.footnote).foregroundStyle(.secondary)}
                }footer:{
                    Text("可用空间减少时，拾流会主动缩减缩略图和日志。清除缓存会保留相册、下载文件、历史、文案和账号。")
                }
            }else{ProgressView("正在统计…")}
        }.navigationTitle("储存空间").navigationBarTitleDisplayMode(.inline)
        .task{await reload()}
        .onChange(of:phase){_,next in
            if next == .active {
                library=nil
                Task{await reload()}
            }
        }
        .refreshable{await reload()}
        .confirmationDialog("清除缓存？",isPresented:$confirm,titleVisibility:.visible){
            Button("清除缓存",role:.destructive){
                working=true
                refreshID=UUID()
                scan?.cancel()
                Task {
                    let previous=snapshot?.cache ?? 0
                    let cleared=await LocalStorage.clear()
                    await reload(finishingClear:true)
                    if !cleared || snapshot == nil {result=tr("清理失败，请重试。")}
                    else {result=fmt("已释放 %@",DiskReport.bytes(max(0,previous-(snapshot?.cache ?? 0))))}
                    working=false
                }
            }
        }
    }
    @ViewBuilder var gallery:some View {
        Section {
            if let library=library {
                if library.access == .authorized || library.access == .limited {
                    LabeledContent("图库中仍存在",value:fmt("%ld 项",library.visible))
                    LabeledContent("已核实的文件大小",value:library.unknownSize>0 && library.bytes==0 ? tr("未知"):DiskReport.bytes(library.bytes))
                    let unavailable=library.uncertain+library.old
                    if unavailable>0 {LabeledContent("无法核实",value:fmt("%ld 项",unavailable))}
                    if library.unknownSize>0 {LabeledContent("大小未知",value:fmt("%ld 项",library.unknownSize))}
                    if library.access == .limited {
                        Button("管理相册权限"){
                            if let u=URL(string:UIApplication.openSettingsURLString){openURL(u)}
                        }
                    }
                }else{
                    LabeledContent("相册下载内容",value:tr("无法核实"))
                    Button("允许核对相册"){
                        Task{
                            if library.access == .notDetermined {_ = await PHPhotoLibrary.requestAuthorization(for:.readWrite);await reload()}
                            else if let u=URL(string:UIApplication.openSettingsURLString){openURL(u)}
                        }
                    }
                }
            }else{ProgressView()}
        }header:{Text("系统相册")}footer:{
            if library?.access == .limited {
                Text("仅核对允许访问的项目，下载时提醒重复内容。")
            } else {
                Text("核对后，下载时会提醒相册中已有的项目。")
            }
        }
    }
    func reload(finishingClear:Bool=false)async {
        guard !working || finishingClear else{return}
        let id=UUID()
        refreshID=id
        scan?.cancel()
        if library?.access != PHPhotoLibrary.authorizationStatus(for:.readWrite) {library=nil}
        while !Task.isCancelled {
            let context=await MainActor.run {LocalStorage.thumbnailContext()}
            let worker=Task.detached(priority:.utility){
                async let files=LocalStorage.report(keeping:context.protected)
                async let photos=PhotoIndex.inspect()
                return await (files,photos)
            }
            scan=worker
            let (files,photos)=await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard refreshID==id else{return}
            scan=nil
            guard !Task.isCancelled else{return}
            guard photos.access == PHPhotoLibrary.authorizationStatus(for:.readWrite) else {
                library=nil
                continue
            }
            snapshot=files
            library=photos
            return
        }
    }
    func amount(_ title:LocalizedStringKey,_ symbol:String,_ size:Int64)->some View {
        LabeledContent{Text(DiskReport.bytes(size)).monospacedDigit()}label:{Label(title,systemImage:symbol)}
    }
}
