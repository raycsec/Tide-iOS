import Foundation
import SwiftUI
import Photos

struct DiskReport:Sendable {
    var bundle:Int64=0
    var downloads:Int64=0
    var previews:Int64=0
    var network:Int64=0
    var other:Int64=0
    var cache:Int64 {previews+network}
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
        let pair=URL.cachesDirectory.appendingPathComponent("TidePaired").standardizedFileURL.path+"/"
        let temp=URL.temporaryDirectory.appendingPathComponent("TideMovies").standardizedFileURL.path+"/"
        scan(Bundle.main.bundleURL){_,size,_ in r.bundle+=size}
        scan(home){u,n,_ in
            let path=u.standardizedFileURL.path
            if path.hasPrefix(folder){return}
            if path.hasPrefix(pair) || path.hasPrefix(temp){r.previews+=n}
            else {r.other+=n}
        }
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
        let movies=URL.temporaryDirectory.appendingPathComponent("TideMovies",isDirectory:true)
        let dirs=(try? fm.contentsOfDirectory(at:movies,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
        for dir in dirs where UUID(uuidString:dir.lastPathComponent) != nil {
            let date=(try? dir.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if all || now.timeIntervalSince(date)>6*3600 {try? fm.removeItem(at:dir)}
        }
    }
    static func clear() async {
        await ImagePipeline.shared.purge()
        await RecordCoverStore.shared.purge()
        await PairCache.shared.purge()
        await MediaSize.shared.purge()
        await PhotoInspector.shared.purge()
        await Task.detached(priority:.utility){
            URLCache.shared.removeAllCachedResponses()
            trim(all:true)
        }.value
    }
    static func maintain() async {
        await PairCache.shared.trim()
        await Task.detached(priority:.background){trim(all:false)}.value
    }
}
struct StorageView:View {
    @State private var library:PhotoIndex.Totals?
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var snapshot:DiskReport?
    @State private var confirm=false
    @State private var working=false
    @State private var result=""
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
                    amount("历史与其他数据","clock",r.other)
                }header:{Text("应用占用")}
                gallery
                Section{
                    Button(role:.destructive){confirm=true}label:{
                        HStack{
                            Label("清除缓存",systemImage:"trash")
                            Spacer()
                            if working {ProgressView()} else {Text(DiskReport.bytes(r.cache)).monospacedDigit()}
                        }
                    }.disabled(working)
                    if !result.isEmpty {Text(result).font(.footnote).foregroundStyle(.secondary)}
                }footer:{
                    Text("仅清除缩略图、实况预览、临时视频和网络缓存。保留相册、下载文件、历史记录和登录状态。")
                }
            }else{ProgressView("正在统计…")}
        }.navigationTitle("储存空间").navigationBarTitleDisplayMode(.inline)
        .task{await reload()}
        .onChange(of:phase){_,next in if next == .active {Task{await reload()}}}
        .refreshable{await reload()}
        .confirmationDialog("清除缓存？",isPresented:$confirm,titleVisibility:.visible){
            Button("清除缓存",role:.destructive){
                working=true
                Task {
                    let previous=snapshot?.cache ?? 0
                    await LocalStorage.clear();await reload()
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
            Text("仅核对由拾流存入且仍可访问的相册资源，不计入 App 占用。旧记录或权限受限的项目可能无法核实。")
        }
    }
    func reload()async {
        async let files=Task.detached(priority:.utility){LocalStorage.report()}.value
        async let photos=Task.detached(priority:.utility){PhotoIndex.inspect()}.value
        snapshot=await files
        library=await photos
    }
    func amount(_ title:LocalizedStringKey,_ symbol:String,_ size:Int64)->some View {
        LabeledContent{Text(DiskReport.bytes(size)).monospacedDigit()}label:{Label(title,systemImage:symbol)}
    }
}
