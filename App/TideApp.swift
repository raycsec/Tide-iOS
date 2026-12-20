import SwiftUI
import UIKit
import ActivityKit
import AppIntents
import Combine

final class Lifecycle:NSObject,UIApplicationDelegate {
    func application(_ application:UIApplication,didFinishLaunchingWithOptions launchOptions:[UIApplication.LaunchOptionsKey:Any]?=nil)->Bool {
        ProcessingWindow.shared.register()
        WebSessions.shared.begin()
        return true
    }
    func application(_ application:UIApplication,handleEventsForBackgroundURLSession identifier:String,completionHandler:@escaping ()->Void) {
        Transfers.shared.reconnect(identifier,completion:completionHandler)
    }
}
@main
struct TideApp:App {
    @UIApplicationDelegateAdaptor(Lifecycle.self) var delegate
    @AppStorage("theme",store:Space.defaults) var theme=0
    var body:some Scene {
        WindowGroup {
            Root().tint(.tide).preferredColorScheme(theme==0 ? nil:theme==1 ? .light:.dark)
        }
    }
}
@MainActor final class Incoming:ObservableObject {
    static let shared=Incoming()
    @Published var url:URL?
}

// Keep the system's page height, but let a wide window display both media
// and caption. The presenting window can be smaller than the device screen.
private struct MediaPageSizing:PresentationSizing {
    let windowWidth:CGFloat
    func proposedSize(for root:PresentationSizingRoot,context:PresentationSizingContext)->ProposedViewSize {
        var size=PagePresentationSizing.page.proposedSize(for:root,context:context)
        if windowWidth>=700 {size.width=min(1000,windowWidth-40)}
        return size
    }
}
private extension View {
    @MainActor @ViewBuilder func mediaPage(in width:CGFloat)->some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            presentationSizing(MediaPageSizing(windowWidth:width))
        } else {self}
    }
}
struct Root:View {
    private let center=Transfers.shared
    @State private var badgeCount=0
    @State private var completedIDs=[UUID]()
    @ObservedObject private var incoming=Incoming.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo:.body) private var columnMinimum:CGFloat=348
    @State private var windowWidth:CGFloat=0
    @AppStorage("autoClip",store:Space.defaults) private var autoClip=true
    @AppStorage("activity",store:Space.defaults) private var showActivity=true
    @AppStorage("retries",store:Space.defaults) private var retries=2
    @State private var tab=0
    @State private var history=HistoryItem.load()
    @State private var value=""
    @State private var hint=""
    @State private var parsedInput:URL?
    @State private var card:Post?
    @State private var link:URL?
    @State private var selected:Post?
    @State private var busy=false
    @State private var lastChange = -1
    @State private var lookup:Task<Void,Never>?
    @State private var clipTask:Task<Void,Never>?
    @State private var permissionsReady=false
    @State private var requestingAccess=false
    @State private var deferredLink:URL?
    @FocusState private var focused:Bool
    var body:some View {
        TabView(selection:$tab) {
            Tab("提取",systemImage:"link",value:0){home.tabRoot(selected==nil)}
            Tab("下载",systemImage:"arrow.down.circle",value:1){QueueView(center:center,windowWidth:windowWidth)}
                .badge(badgeCount)
            Tab("历史",systemImage:"clock",value:2){
                Timeline(records:$history,finished:completedIDs,center:center){
                    history=HistoryItem.load();tab=1
                }
            }
            Tab("设置",systemImage:"gearshape",value:3){Settings()}
        }
        .tabViewStyle(.sidebarAdaptable)
        .onGeometryChange(for:CGFloat.self){$0.size.width} action:{width in windowWidth=width}
        .disabled(!permissionsReady)
        .onReceive(center.$rows.map{$0.filter(\.active).count}.removeDuplicates()){badgeCount=$0}
        .onReceive(center.$rows.map{$0.filter{$0.phase == .finished}.map(\.id)}.removeDuplicates()){completedIDs=$0}
        .sheet(item:$selected,onDismiss:{history=HistoryItem.load()}){post in
            NavigationStack {
                Detail(post:post,center:center){ _ in selected=nil;tab=1 }
            }.mediaPage(in:windowWidth)
        }
        .onOpenURL {url in
            if permissionsReady {route(url)} else {deferredLink=url}
        }
        .onReceive(incoming.$url){u in
            guard let u else{return}
            incoming.url=nil;selected=nil
            if permissionsReady {open(u.absoluteString)} else {deferredLink=u}
        }
        .task{await LocalStorage.maintain()}
        .onChange(of:phase,initial:true){_,now in
            if now == .active {activate()}
        }
        .onChange(of:tab){_,current in if current==0 {readPasteboard()};if current==2 {history=HistoryItem.load()}}
        .onChange(of:autoClip){_,on in
            lastChange = -1
            if on {readPasteboard()} else {clipTask?.cancel();link=nil;card=nil}
        }
        .onChange(of:showActivity){_,enabled in center.activityPreferenceChanged(enabled)}
        #if DEBUG && targetEnvironment(simulator)
        .task {
            let args=ProcessInfo.processInfo.arguments
            guard args.contains("-TideUITest") else{return}
            var sample=SimulatorProbe.example()
            card=sample;link=sample.source
            if args.contains("-PadHistoryProbe"){
                let work=SimulatorProbe.mixedExample()
                HistoryItem.record(work)
                history=HistoryItem.load()
                tab=2
                return
            }
            if args.contains("-GalleryProbe"){selected=sample}
            else if args.contains("-PhotoProbe"){selected=SimulatorProbe.photoExample()}
            else if args.contains("-DuplicateProbe"){selected=SimulatorProbe.duplicateExample()}
            else if args.contains("-MixedProbe"){selected=SimulatorProbe.mixedExample()}
            else if args.contains("-PreviewProbe"){selected=sample}
            else if args.contains("-FormatsProbe"){
                let cover=sample.cover
                let specs:[(Int,Int,Double)]=[(15360,8640,50),(3840,2160,60000.0/1001),(3840,2160,50),(1920,1080,30000.0/1001),(1920,1080,24000.0/1001),(1080,1920,25)]
                sample.videos=specs.enumerated().map{index,spec in
                    let url=URL(string:"https://media.example.org/debug-\(index).mp4")!
                    let rate=[88000000,26600000,22500000,9900000,7200000,5200000][index]
                    SizeHeader.record(url,metadata:["contentLength":rate*10])
                    return Resource(kind:.video,urls:[url],preview:cover,w:spec.0,h:spec.1,rate:rate,fps:spec.2,codec:"HEVC")
                }
                selected=sample
            }
            else if args.contains("-HistoryProbe"){tab=2}
            else if ["-ConfigProbe","-GuideProbe","-AboutProbe","-PrefsProbe","-AccountProbe","-AccessProbe","-LicenseProbe"].contains(where:args.contains){tab=3}
            else if args.contains("-YouTubeProbe"){tab=3}
            else if args.contains("-StorageProbe"){tab=3}
            else if args.contains("-DownloadProbe"){tab=1}
            else if args.contains("-DetailProbe"){tab=2}
            else if args.contains("-URLProbe"){await SimulatorProbe.run()}
        }
        #endif
    }
    var home:some View {
        NavigationStack {
            GeometryReader{geo in
                ScrollView {
                    let width=geo.size.width
                    let inset:CGFloat=width<360 ? 12:width<600 ? 17:24
                    let contentWidth=min(1056,max(0,width-2*inset))
                    let wide=link != nil && !textSize.isAccessibilitySize && contentWidth>=max(326,columnMinimum)*2+18
                    let cardWidth=wide ? (contentWidth-18)/2:min(contentWidth,640)
                    let layout=wide ? AnyLayout(HStackLayout(alignment:.top,spacing:18)) : AnyLayout(VStackLayout(alignment:.leading,spacing:18))
                    layout {
                        if let u=link {
                            clipboardCard(u,compact:cardWidth<330).frame(width:cardWidth)
                        }
                        inputCard(width:cardWidth).frame(width:cardWidth)
                    }
                    .padding(.horizontal,inset).padding(.vertical,width<600 ? 16:24)
                    .frame(maxWidth:.infinity)
                }.scrollDismissesKeyboard(.interactively)
            }.background(TideBackground()).navigationTitle("拾流")
        }
    }
    func clipboardCard(_ u:URL,compact:Bool)->some View {
        let header=textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)):AnyLayout(HStackLayout(spacing:8))
        return VStack(alignment:.leading,spacing:12){
            header {
                Label("来自剪贴板",systemImage:"doc.on.clipboard").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                if !textSize.isAccessibilitySize {Spacer(minLength:0)}
                CopyLinkButton(url:u)
            }
            HStack(spacing:14) {
                Color.clear.frame(width:compact ? 64:86,height:compact ? 76:96)
                    .overlay{Thumb(url:card?.cover,site:Site.detect(u))}.clipShape(.rect(cornerRadius:15))
                VStack(alignment:.leading,spacing:6){
                    Text(Site.detect(u).label).font(.caption.bold()).foregroundStyle(Color.tide)
                    Text(card?.title ?? u.host ?? tr("链接")).font(.headline).lineLimit(2)
                    Text(card?.summary ?? u.absoluteString).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                }
                Spacer(minLength:0)
            }.padding(.bottom,6)
            Button {
                if let post=card {selected=post} else {open(u.absoluteString)}
            } label:{Label("直接预览",systemImage:"eye").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
            .buttonStyle(.glassProminent).controlSize(.large).tint(.action).disabled(busy)
        }.panel()
    }
    func inputCard(width:CGFloat)->some View {
        let stackButtons=textSize.isAccessibilitySize || width<318 || (textSize >= .xxLarge && width<420)
        let buttons=stackButtons ? AnyLayout(VStackLayout(spacing:10)):AnyLayout(HStackLayout(spacing:12))
        return VStack(alignment:.leading,spacing:14){
            HStack {
                Label("分享链接",systemImage:"link").font(.headline)
                Spacer()
                if !value.isEmpty {
                    Button {value="";hint="";parsedInput=nil}label:{
                        Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).frame(width:32,height:32)
                    }.accessibilityLabel("清空")
                }
            }.frame(minHeight:32)
            TextField("粘贴链接或整段分享文案",text:$value,axis:.vertical)
                .focused($focused).lineLimit(4...7).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(15).background(Color.well,in:.rect(cornerRadius:16))
                .onChange(of:value){_,s in hint="";parsedInput=Resolver.link(s)}
            if let u=parsedInput {
                HStack(spacing:6) {
                    Image(systemName:"checkmark.circle").foregroundStyle(Color.tide)
                    Text(u.host ?? u.absoluteString).font(.footnote).lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    CopyLinkButton(url:u)
                }
            }
            if !hint.isEmpty {Text(hint).foregroundStyle(.secondary).font(.footnote)}
            buttons {
                Button {
                    let pb=UIPasteboard.general
                    let content=pb.string ?? pb.url?.absoluteString ?? ""
                    if content.isEmpty {hint=tr("剪贴板中没有可用文字")}else{value=content;hint=""}
                } label:{Label("粘贴",systemImage:"doc.on.clipboard").frame(maxWidth:.infinity)}
                .buttonStyle(.glass).controlSize(.large)
                Button {
                    if busy {lookup?.cancel();busy=false} else {open(value)}
                } label:{
                    if busy {Label("取消解析",systemImage:"xmark").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                    else {Label("解析链接",systemImage:"arrow.right").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                }.buttonStyle(.glassProminent).controlSize(.large).tint(.action)
            }
        }.panel()
    }
    func route(_ url:URL){
        let args=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
        if url.host=="downloads" {selected=nil;tab=1;return}
        guard url.scheme=="tide",url.host=="download" else{return}
        if let text=args.first(where:{$0.name=="url" || $0.name=="text"})?.value {open(text)}
    }
    func open(_ text:String){
        guard let url=Resolver.link(text) else {hint=tr("没有识别到有效链接");return}
        lookup?.cancel();focused=false;busy=true;tab=0;hint=""
        lookup=Task {
            defer{if !Task.isCancelled {busy=false}}
            do {
                let post=try await Resolver.resolve(url,retries:retries)
                if !Task.isCancelled {selected=post}
            } catch {if !Task.isCancelled {hint=error.localizedDescription}}
        }
    }
    private func activate(){
        guard !requestingAccess else{return}
        if permissionsReady {resumeForeground();return}
        requestingAccess=true
        Task { @MainActor in
            await LaunchAccess.request()
            permissionsReady=true
            requestingAccess=false
            // The system prompt can return before the scene becomes active again.
            if UIApplication.shared.applicationState == .active {resumeForeground()}
        }
    }
    private func resumeForeground(){
        WebSessions.shared.begin()
        center.reload()
        history=HistoryItem.load()
        if let url=deferredLink {
            deferredLink=nil
            if url.scheme=="tide" {route(url)} else {open(url.absoluteString)}
        } else {readPasteboard()}
    }
    func readPasteboard(){
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TideUITest") || ProcessInfo.processInfo.arguments.contains("-GalleryProbe"){return}
        #endif
        guard permissionsReady,autoClip,tab==0,selected==nil,!busy else{return}
        let pb=UIPasteboard.general
        guard lastChange != pb.changeCount else{return}
        lastChange=pb.changeCount
        clipTask?.cancel();link=nil;card=nil
        guard pb.hasStrings || pb.hasURLs else{return}
        clipTask=Task {
            guard !Task.isCancelled,let u=Resolver.link(pb.string ?? pb.url?.absoluteString ?? "") else{return}
            let direct=["mp4","mov","m4v","jpg","jpeg","webp","png","heic"].contains(u.pathExtension.lowercased())
            link=u
            guard Site.detect(u) != .web || direct || u.host?.lowercased()=="t.cn" else{return}
            let post=try? await Resolver.resolve(u,retries:0)
            if !Task.isCancelled {card=post}
        }
    }
}
private struct ShareFiles:Identifiable {
    let id=UUID()
    let files:[URL]
}
private struct SystemShare:UIViewControllerRepresentable {
    let files:[URL]
    func makeUIViewController(context:Context)->UIActivityViewController {
        UIActivityViewController(activityItems:files,applicationActivities:nil)
    }
    func updateUIViewController(_ controller:UIActivityViewController,context:Context){}
}
struct QueueView:View {
    @ObservedObject var center:Transfers
    let windowWidth:CGFloat
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var listWidth:CGFloat=0
    @State private var remove:Transfer?
    @State private var completed=[Transfer]()
    @State private var current:Transfer?
    @State private var sharing:ShareFiles?
    @State private var actionID:UUID?
    @State private var pendingAction:Transfer?
    @State private var issue=""
    private var recordStamp:[String] {
        center.rows.filter{!$0.active}.map{$0.generation.uuidString+$0.phase.rawValue}
    }
    var body:some View {
        NavigationStack {
            List {
                if !center.rows.filter(\.active).isEmpty {
                    Section("进行中"){ForEach(center.rows.filter(\.active)){row($0)}}
                }
                if !completed.isEmpty {
                    Section {ForEach(completed){row($0)}}
                }
            }.listStyle(.insetGrouped).scrollContentBackground(.hidden)
            .onGeometryChange(for:CGFloat.self){$0.size.width} action:{width in listWidth=width}
            .frame(maxWidth:960).frame(maxWidth:.infinity)
            .background(TideBackground()).navigationTitle("下载")
            .overlay{if center.rows.isEmpty {ContentUnavailableView("暂无下载",systemImage:"arrow.down.circle",description:Text("选择图片或视频后，进度会显示在这里。"))}}
            .onChange(of:recordStamp,initial:true){_,_ in
                completed=Transfer.deduplicated(center.rows.filter{!$0.active})
            }
            .sheet(item:$current){ t in
                NavigationStack{HistoryDetail(entry:HistoryEntry(record:HistoryItem(t),files:[t]),center:center,onSubmit:{current=nil})}
                    .mediaPage(in:windowWidth)
            }
            .sheet(item:$sharing){selection in SystemShare(files:selection.files)}
            .alert("未能存入相册",isPresented:Binding(get:{!issue.isEmpty},set:{if !$0 {issue=""}})){
                Button("完成",role:.cancel){}
            }message:{Text(issue)}
            .confirmationDialog("相册中已有此项目",isPresented:Binding(get:{pendingAction != nil},set:{if !$0 {pendingAction=nil}}),
                                titleVisibility:.visible,presenting:pendingAction){item in
                Button(item.phase == .finished ? tr("再存一份"):tr("保留重复项并重试")){
                    perform(item,confirmed:true)
                }
                Button("取消",role:.cancel){}
            }
            .refreshable{center.reload()}
            .confirmationDialog("删除本地文件和下载记录？相册不受影响。",isPresented:Binding(get:{remove != nil},set:{if !$0 {remove=nil}}),titleVisibility:.visible){
                Button("删除",role:.destructive){if let t=remove{center.remove(t)}}
            }
        }.tabRoot(current==nil)
    }
    func row(_ item:Transfer)->some View {
        let compact=listWidth>0 && listWidth<375
        let roomy=listWidth>=680 && !textSize.isAccessibilitySize
        let thumb:CGFloat=compact ? 52:roomy ? 84:72
        let layout=textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:10)):AnyLayout(HStackLayout(spacing:compact ? 8:12))
        return layout {
            HStack(spacing:compact ? 8:12){
                TransferPreview(item:item).frame(width:thumb,height:thumb+10).clipShape(.rect(cornerRadius:14))
                VStack(alignment:.leading,spacing:5){
                    Text(item.title).font(.headline).lineLimit(textSize.isAccessibilitySize ? nil:roomy ? 2:1)
                    Text(item.asset.quality).font(.caption).foregroundStyle(.secondary).lineLimit(textSize.isAccessibilitySize ? nil:2)
                    if item.active {
                        ProgressView(value:item.progress)
                        Text("\(Int(item.progress*100))%  "+item.message).monospacedDigit().font(.caption)
                    } else {Text(item.message).font(.caption).foregroundStyle(item.phase == .failed ? Color.orange:Color.secondary)}
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.contentShape(.rect)
            .onTapGesture {if item.phase == .finished {current=item}}
            HStack(spacing:6) {
                if textSize.isAccessibilitySize {Spacer(minLength:0)}
                if actionID==item.id {
                    ProgressView().controlSize(.small)
                } else if roomy {
                    let files=shareableURLs(item)
                    if !files.isEmpty {
                        ShareLink(items:files) {
                            Label("分享",systemImage:"square.and.arrow.up").labelStyle(.iconOnly)
                                .frame(width:44,height:44)
                        }.buttonStyle(.borderless)
                    }
                }
                itemMenu(item)
            }
        }.padding(.vertical,6)
        .swipeActions(edge:.leading,allowsFullSwipe:true){
            Button("分享",systemImage:"square.and.arrow.up"){share(item)}.tint(.tide)
        }
        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
            if item.active {
                if item.phase == .running {Button("取消下载",systemImage:"xmark.circle",role:.destructive){center.cancel(item)}}
            } else if actionID != item.id {
                Button("删除",systemImage:"trash",role:.destructive){remove=item}
                Button("分享",systemImage:"square.and.arrow.up"){share(item)}.tint(.tide)
            }
        }
    }
    private func itemMenu(_ item:Transfer)->some View {
        Menu {
                if let u=item.asset.urls.first {Button("复制链接",systemImage:"link"){UIPasteboard.general.string=u.absoluteString}}
                if item.phase == .running {Button("取消下载",role:.destructive){center.cancel(item)}}
                if !item.active {
                    if item.phase != .finished {Button("重试",systemImage:"arrow.clockwise"){perform(item)}.disabled(actionID != nil)}
                    if item.phase == .finished {
                        Button(item.saved ? tr("再次存入相册"):tr("存入相册"),systemImage:"photo"){perform(item)}.disabled(actionID != nil)
                    }
                    ForEach(item.exportFiles,id:\.self){u in ShareLink(item:u){Label(tr("导出 ")+u.lastPathComponent,systemImage:"square.and.arrow.up")}}
                    Button("删除本地记录",systemImage:"trash",role:.destructive){remove=item}
                }
        } label:{Image(systemName:"ellipsis.circle").font(.title2).frame(width:44,height:44)}
            .disabled(item.phase == .processing || actionID==item.id)
    }
    private func perform(_ item:Transfer,confirmed:Bool=false){
        guard actionID==nil else{return}
        actionID=item.id
        Task { @MainActor in
            defer {actionID=nil}
            if !confirmed,let source=item.source {
                let post=Post(source:source,site:item.site,title:item.title)
                let batch=await DownloadBatch.checked([item.asset],post:post)
                if !batch.duplicates.isEmpty {pendingAction=item;return}
            }
            if item.phase == .finished {
                do {try await center.saveExisting(item)}
                catch is CancellationError {return}
                catch {issue=error.localizedDescription}
            } else {center.retry(item)}
        }
    }
    private func share(_ t:Transfer){
        let files=shareableURLs(t)
        if !files.isEmpty {sharing=ShareFiles(files:files)}
    }
    private func shareableURLs(_ t:Transfer)->[URL]{
        var files=[URL]()
        if !t.active {
            if FileManager.default.fileExists(atPath:t.resultURL.path) {
                files.append(t.resultURL)
                if t.asset.kind == .live && FileManager.default.fileExists(atPath:t.file("paired.mov").path) {
                    files.append(t.file("paired.mov"))
                }
            }else{files=t.exportFiles}
        }
        if files.isEmpty,let link=t.source ?? t.asset.urls.first {files=[link]}
        return files
    }
}
