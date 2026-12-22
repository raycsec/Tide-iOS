import Foundation
import SwiftUI
import Photos

struct DiskReport:Sendable {
    var bundle:Int64=0
    var downloads:Int64=0
    var previews:Int64=0
    var network:Int64=0
    var logs:Int64=0
    var other:Int64=0
    var cache:Int64 {previews+network+logs}
    var total:Int64 {bundle+downloads+cache+other}
    var deviceFree:Int64=0
    static func bytes(_ value:Int64)->String {
        if value==0 {return "0 KB"}
        return ByteCountFormatter.string(fromByteCount:value,countStyle:.file)
    }
}
enum LocalStorage {
    private static let fm=FileManager.default
    private static let keys:Set<URLResourceKey>=[.isRegularFileKey,.isSymbolicLinkKey,.totalFileAllocatedSizeKey,.fileAllocatedSizeKey,.fileSizeKey,.contentModificationDateKey]
    static func scan(_ dir:URL,each:(URL,Int64,Date)->Void) {
        guard let files=fm.enumerator(at:dir,includingPropertiesForKeys:Array(keys)) else{return}
        for case let url as URL in files {
            if Task.isCancelled {break}
            guard let info=try? url.resourceValues(forKeys:keys) else{continue}
            if info.isSymbolicLink==true {files.skipDescendants();continue}
            guard info.isRegularFile==true else{continue}
            let length=Int64(info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0)
            each(url,length,info.contentModificationDate ?? .distantPast)
        }
    }
    static func media(_ url:URL)->Bool {
        let relative=url.deletingLastPathComponent()
        if relative.lastPathComponent=="stream-parts" {
            return UUID(uuidString:relative.deletingLastPathComponent().lastPathComponent) != nil && url.lastPathComponent != "plan.json"
        }
        return UUID(uuidString:relative.lastPathComponent) != nil && url.lastPathComponent != "task.json"
    }
    static func thumbs()->[(URL,Int64,Date)] {
        var result=[(URL,Int64,Date)]()
        scan(Space.root){url,bytes,date in
            if url.lastPathComponent=="thumbnail.png" && media(url) {result.append((url,bytes,date))}
        }
        return result
    }
    static func report()->DiskReport {
        var r=DiskReport()
        let home=URL(fileURLWithPath:NSHomeDirectory(),isDirectory:true)
        let folder=Space.root.standardizedFileURL.path+"/"
        let logs=DiagnosticLog.directory.standardizedFileURL.path+"/"
        let pair=URL.cachesDirectory.appendingPathComponent("TidePaired").standardizedFileURL.path+"/"
        let temp=URL.temporaryDirectory.appendingPathComponent("TideMovies").standardizedFileURL.path+"/"
        scan(Bundle.main.bundleURL){_,size,_ in r.bundle+=size}
        scan(home){u,n,_ in
            let path=u.standardizedFileURL.path
            if path.hasPrefix(folder) || path.hasPrefix(logs){return}
            if path.hasPrefix(pair) || path.hasPrefix(temp){r.previews+=n}
            else {r.other+=n}
        }
        scan(DiagnosticLog.directory){_,n,_ in r.logs+=n}
        scan(Space.root){u,n,_ in
            if u.lastPathComponent=="thumbnail.png" && media(u) {r.previews+=n}
            else if media(u){r.downloads+=n}
            else {r.other+=n}
        }
        r.network=Int64(URLCache.shared.currentDiskUsage)
        r.other=max(0,r.other-r.network)
        r.deviceFree=(try? home.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        return r
    }
    static func trim(all:Bool) {
        let now=Date()
        var size:Int64=0
        for (url,n,date) in thumbs().sorted(by:{$0.2>$1.2}) {
            size+=n
            if all || size>48*1024*1024 || now.timeIntervalSince(date)>14*86400 {try? fm.removeItem(at:url)}
        }
        // A crash may interrupt the normal share sheet completion handler.
        let exports=URL.temporaryDirectory.appendingPathComponent("TideExports",isDirectory:true)
        let keys:Set<URLResourceKey>=[.isDirectoryKey,.isSymbolicLinkKey,.contentModificationDateKey]
        if let children=try? fm.contentsOfDirectory(at:exports,includingPropertiesForKeys:Array(keys)) {
            for child in children where UUID(uuidString:child.lastPathComponent) != nil {
                guard let info=try? child.resourceValues(forKeys:keys),info.isDirectory==true,
                      info.isSymbolicLink != true,let date=info.contentModificationDate,
                      now.timeIntervalSince(date)>86400 else{continue}
                try? fm.removeItem(at:child)
            }
        }
        let movies=URL.temporaryDirectory.appendingPathComponent("TideMovies",isDirectory:true)
        let dirs=(try? fm.contentsOfDirectory(at:movies,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
        for dir in dirs where UUID(uuidString:dir.lastPathComponent) != nil && !MovieFolders.active(dir) {
            let date=(try? dir.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if all || now.timeIntervalSince(date)>6*3600 {try? fm.removeItem(at:dir)}
        }
    }
    static func clear() async {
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
        await Task.detached(priority:.utility){
            URLCache.shared.removeAllCachedResponses()
            trim(all:true)
        }.value
    }
    static func maintain() async {
        await DiagnosticLog.maintain()
        await PairCache.shared.trim()
        await Task.detached(priority:.background){trim(all:false)}.value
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
                    amount("历史与其他数据","clock",r.other)
                }header:{Text("应用占用")}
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
                    Text("清除缓存和日志包。保留相册、下载文件、历史和账号。")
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
                    await LocalStorage.clear();await reload(finishingClear:true)
                    result=fmt("已释放 %@",DiskReport.bytes(max(0,previous-(snapshot?.cache ?? 0))))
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
            let worker=Task.detached(priority:.utility){
                async let files=LocalStorage.report()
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
