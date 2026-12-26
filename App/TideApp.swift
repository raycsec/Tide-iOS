import SwiftUI
import UIKit
import ActivityKit
import AppIntents
import Combine
import UserNotifications

final class Lifecycle:NSObject,UIApplicationDelegate {
    func application(_ application:UIApplication,didFinishLaunchingWithOptions launchOptions:[UIApplication.LaunchOptionsKey:Any]?=nil)->Bool {
        UNUserNotificationCenter.current().delegate=ShareReceiver.shared
        ProcessingWindow.shared.register()
        ContinuedDownloads.shared.register()
        Transfers.shared.warmForegroundSession()
        BackgroundStatus.shared.start()
        SystemDiagnostics.start()
        WebSessions.shared.begin()
        return true
    }
    func applicationDidReceiveMemoryWarning(_ application:UIApplication) {
        DiagnosticLog.record(.memoryWarning,count:Transfers.shared.rows.filter(\.active).count,
                             fields:["state":String(application.applicationState.rawValue)])
        Task {
            AlbumPreview.purge()
            ActivityArtwork.purge()
            await HistoryCoverStore.shared.purge()
            await RecordCoverStore.shared.purge()
        }
    }
    func application(_ application:UIApplication,handleEventsForBackgroundURLSession identifier:String,completionHandler:@escaping ()->Void) {
        RequestTrace.action("background.session.reconnect",values:["session":identifier==Space.shareID ? "share":"app"])
        Transfers.shared.reconnect(identifier,completion:completionHandler)
    }
}
@main
struct TideApp:App {
    @UIApplicationDelegateAdaptor(Lifecycle.self) var delegate
    @AppStorage("theme",store:Space.defaults) var theme=0
    private var appContent:some View {
        Root().tint(.tide).preferredColorScheme(theme==0 ? nil:theme==1 ? .light:.dark)
    }
    var body:some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator) && TIDE_ISLAND_UI
            IslandSystemProbe()
            #elseif DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-IslandSystemProbe") {
                IslandSystemProbe()
            } else if ProcessInfo.processInfo.arguments.contains(where:{["-ShareProbe","-ShareBatchProbe"].contains($0)}) {
                ShareProbe()
            } else {appContent}
            #else
            appContent
            #endif
        }
    }
}
@MainActor final class Incoming:ObservableObject {
    static let shared=Incoming()
    @Published var shareRequests=[ShareRequest]()
    @Published var links:ShareLinks?
    @Published var recentBatch:LinkBatchSession?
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
extension View {
    @MainActor @ViewBuilder func mediaPage(in width:CGFloat)->some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            presentationSizing(MediaPageSizing(windowWidth:width))
        } else {self}
    }
}
struct Root:View {
    private let center=Transfers.shared
    @ObservedObject private var incoming=Incoming.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo:.body) private var columnMinimum:CGFloat=348
    @State private var windowWidth:CGFloat=0
    @AppStorage("autoClip",store:Space.defaults) private var autoClip=true
    @AppStorage("activity",store:Space.defaults) private var showActivity=true
    @AppStorage("activity.cover",store:Space.defaults) private var showActivityCover=true
    @AppStorage("retries",store:Space.defaults) private var retries=2
    @State private var tab=0
    @State private var history=HistoryItem.load()
    @State private var value=""
    @State private var hint=""
    @State private var parsedInput=ShareLinks()
    @State private var clipboardInput=ShareLinks()
    @State private var review:LinkBatchSession?
    @State private var deferredInput:ShareLinks?
    @State private var card:Post?
    @State private var link:URL?
    @State private var selected:Post?
    @State private var selectedInput:URL?
    @State private var busy=false
    @State private var lastChange = -1
    @State private var lookup:Task<Void,Never>?
    @State private var clipTask:Task<Void,Never>?
    @State private var permissionsReady=false
    @State private var requestingAccess=false
    @State private var deferredLink:URL?
    @State private var shareSceneID:String?
    @State private var downloadDestination:DownloadDestination?
    @FocusState private var focused:Bool
    var body:some View {
        TabView(selection:$tab) {
            Tab("提取",systemImage:"link",value:0){home.tabRoot(selected==nil && review==nil)}
            Tab("下载",systemImage:"arrow.down.circle",value:1){
                QueueView(center:center,windowWidth:windowWidth,destination:$downloadDestination)
            }
                .badge(center.events.summary.activeCount)
            Tab("历史",systemImage:"clock",value:2){
                Timeline(records:$history,center:center){
                    history=HistoryItem.load();tab=1
                }
            }
            Tab("设置",systemImage:"gearshape",value:3){Settings()}
        }
        .tabViewStyle(.sidebarAdaptable)
        .background { ShareSceneReader(identifier:$shareSceneID).frame(width:0,height:0) }
        .onGeometryChange(for:CGFloat.self){$0.size.width} action:{width in windowWidth=width}
        .disabled(!permissionsReady)
        .sheet(item:$selected,onDismiss:{history=HistoryItem.load()}){post in
            NavigationStack {
                Detail(post:post,center:center,input:selectedInput){ _ in selected=nil;tab=1 }
            }.mediaPage(in:windowWidth)
        }
        .sheet(item:$review,onDismiss:{history=HistoryItem.load()}){batch in
            NavigationStack {
                BatchReview(session:batch,center:center,close:{review=nil}){_ in review=nil;tab=1}
            }.mediaPage(in:windowWidth)
        }
        .onReceive(NotificationCenter.default.publisher(for:LinkBatchSession.historyUpdated)){_ in
            if tab==2 {history=HistoryItem.load()}
        }
        .onOpenURL {url in
            if permissionsReady {route(url)} else {deferredLink=url}
        }
        .onChange(of:incoming.shareRequests.map(\.id)){_,_ in
            if permissionsReady && phase == .active {_=acceptShareRequests()}
        }
        .onChange(of:shareSceneID){_,_ in
            if permissionsReady && phase == .active {_=acceptShareRequests()}
        }
        .onReceive(incoming.$links){input in
            guard let input else{return}
            incoming.links=nil;selected=nil
            if permissionsReady {openLinks(input,origin:"intent")} else {deferredInput=input}
        }
        .task{await LocalStorage.maintain()}
        .task(id:phase){
            guard phase == .active else{return}
            // A long foreground session can span the retention boundary too.
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(86400))} catch {return}
                await DiagnosticLog.maintain()
            }
        }
        .onChange(of:phase,initial:true){_,now in
            if now == .active {activate()}
        }
        .onChange(of:tab){_,current in
            if current != 1 {downloadDestination=nil}
            if current==0 {readPasteboard()}
            if current==2 {history=HistoryItem.load()}
        }
        .onChange(of:autoClip){_,on in
            lastChange = -1
            if on {readPasteboard()} else {clipTask?.cancel();link=nil;card=nil;clipboardInput=ShareLinks()}
        }
        .onChange(of:showActivity){_,enabled in center.activityPreferenceChanged(enabled)}
        .onChange(of:showActivityCover){_,_ in center.liveDownloads.coverPreferenceChanged(rows:center.rows)}
        #if DEBUG && targetEnvironment(simulator)
        .task {
            let args=ProcessInfo.processInfo.arguments
            guard args.contains("-TideUITest") else{return}
            if args.contains("-BackgroundProbe"){await BackgroundProbe.run();return}
            if args.contains("-ActivityProbe"){await ActivityProbe.run();return}
            if args.contains("-WebTransferProbe"){selected=await WebProbe.run();return}
            var sample=SimulatorProbe.example()
            card=sample;link=sample.source
            if args.contains("-LinkBatchProbe") || args.contains("-ClipboardBatchProbe") {
                clipboardInput=BatchProbe.sample
                card=nil;link=nil
                if args.contains("-LinkBatchProbe") {
                    let session=BatchProbe.session()
                    incoming.recentBatch=session;review=session
                }
                return
            }
            if args.contains("-PadHistoryProbe"){
                let work=SimulatorProbe.mixedExample()
                HistoryItem.record(work)
                history=HistoryItem.load()
                tab=2
                return
            }
            if args.contains("-GalleryProbe"){selected=sample}
            else if args.contains("-CheckVersions"){selected=SimulatorProbe.photoExample()}
            else if args.contains("-CheckPaging") || args.contains("-GalleryPagesProbe"){
                var pages=sample
                let black=SimulatorProbe.blackPhoto().images
                pages.images=args.contains("-GalleryPagesProbe") ? black+sample.images:sample.images+black
                selected=pages
            }
            else if args.contains("-GalleryDarkProbe") || args.contains("-CheckAlbumLink"){
                do {selected=try await SimulatorProbe.blackAlbumPhoto()}
                catch {hint=error.localizedDescription}
            }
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
            else if args.contains("-FavoritesProbe"){
                let record=SimulatorProbe.historyExample()
                HistoryItem.record(record)
                HistoryItem.setFavorite(HistoryItem(record),favorite:true)
                history=HistoryItem.load()
                tab=2
            }
            else if args.contains("-HistoryProbe") || args.contains("-LongHistoryProbe"){tab=2}
            else if ["-LogsProbe","-LogDetailProbe","-ConfigProbe","-GuideProbe","-AboutProbe","-PrefsProbe","-AccountProbe","-AccessProbe","-LicenseProbe"].contains(where:args.contains){tab=3}
            else if args.contains("-YouTubeProbe"){tab=3}
            else if args.contains("-StorageProbe"){tab=3}
            else if args.contains("-DownloadProbe") || args.contains("-BatchProbe") || args.contains("-QueueFilterProbe"){tab=1}
            else if args.contains("-QueuePauseProbe") || args.contains("-TaskLogProbe"){tab=1}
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
                        if clipboardInput.multiple {
                            multiCard(clipboardInput).frame(width:cardWidth)
                        } else if let u=link {
                            clipboardCard(u,compact:cardWidth<330).frame(width:cardWidth)
                        }
                        inputCard(width:cardWidth).frame(width:cardWidth)
                    }
                    .padding(.horizontal,inset).padding(.vertical,width<600 ? 16:24)
                    .frame(maxWidth:.infinity)
                }.scrollDismissesKeyboard(.interactively)
            }.background(TideBackground()).navigationTitle("拾流")
                .toolbar {
                    if let recentBatch=incoming.recentBatch {
                        ToolbarItem(placement:.topBarTrailing){
                            Button("最近批量预览",systemImage:"clock.arrow.circlepath"){
                                focused=false;review=recentBatch
                            }.disabled(busy).accessibilityIdentifier("home.recentBatch")
                        }
                    }
                }
        }
    }
    private func multiCard(_ input:ShareLinks)->some View {
        let sources=Set(input.urls.map{Site.detect($0)})
        let names=Site.allCases.filter{sources.contains($0)}.map(\.label).joined(separator:" · ")
        return VStack(alignment:.leading,spacing:14){
            Label("来自剪贴板",systemImage:"doc.on.clipboard").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing:14) {
                Image(systemName:"square.stack").font(.title2.weight(.medium)).foregroundStyle(Color.tide)
                    .frame(width:56,height:60).background(Color.well,in:.rect(cornerRadius:14))
                VStack(alignment:.leading,spacing:5){
                    Text(fmt("%ld 条链接",input.urls.count)).font(.headline)
                    Text(names).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    if input.repeats>0 {Text(MediaText.repeats(input.repeats)).font(.caption).foregroundStyle(.secondary)}
                }
            }
            Button {openLinks(input,origin:"clipboard")} label:{
                Label("批量预览",systemImage:"eye").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
            }.buttonStyle(.glassProminent).controlSize(.large).tint(.action).disabled(busy)
                .accessibilityIdentifier("home.clipboardBatch")
        }.panel()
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
                    .overlay{
                        if let post=card,let item=post.images.first ?? post.videos.first {
                            MediaThumbnail(source:PreviewSource(item,site:post.site,source:post.source),postCover:true)
                        }else{SiteBadge(site:Site.detect(u))}
                    }.clipShape(.rect(cornerRadius:15))
                VStack(alignment:.leading,spacing:6){
                    Text(Site.detect(u).label).font(.caption.bold()).foregroundStyle(Color.tide)
                    Text(card?.title ?? u.host ?? tr("链接")).font(.headline).lineLimit(2)
                    Text(card?.summary ?? u.absoluteString).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                }
                Spacer(minLength:0)
            }.padding(.bottom,6)
            Button {
                if let post=card {selectedInput=u;selected=post} else {open(u.absoluteString)}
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
                    Button {value="";hint="";parsedInput=ShareLinks()}label:{
                        Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary).frame(width:44,height:44).contentShape(.rect)
                    }.accessibilityLabel("清空")
                }
            }.frame(minHeight:32)
            TextField("粘贴链接或整段分享文案",text:$value,axis:.vertical)
                .focused($focused).lineLimit(4...7).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(15).background(Color.well,in:.rect(cornerRadius:16))
                .onChange(of:value){_,_ in hint="";parsedInput=ShareLinks()}
                .task(id:value){
                    let input=value
                    guard !input.isEmpty else{return}
                    let detected=await ShareLinks.scan([input])
                    if !Task.isCancelled && value==input {parsedInput=detected}
                }
                .accessibilityIdentifier("home.input")
            if parsedInput.multiple {
                HStack {
                    Label(fmt("%ld 条链接",parsedInput.urls.count),systemImage:"checkmark.circle")
                        .foregroundStyle(Color.tide)
                    Spacer()
                    if parsedInput.repeats>0 {Text(MediaText.repeats(parsedInput.repeats)).foregroundStyle(.secondary)}
                }.font(.footnote)
            } else if let u=parsedInput.first {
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
                    let content=Self.clipboardParts().joined(separator:"\n")
                    if content.isEmpty {hint=tr("剪贴板中没有可用文字")}else{value=content;hint=""}
                } label:{Label("粘贴",systemImage:"doc.on.clipboard").frame(maxWidth:.infinity)}
                .buttonStyle(.glass).controlSize(.large)
                Button {
                    if busy {lookup?.cancel();busy=false} else {open(value)}
                } label:{
                    if busy {Label("取消解析",systemImage:"xmark").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                    else {Label(parsedInput.multiple ? tr("批量预览"):tr("解析链接"),systemImage:"arrow.right").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                }.buttonStyle(.glassProminent).controlSize(.large).tint(.action)
                    .accessibilityIdentifier("home.parse")
            }
        }.panel()
    }
    func route(_ url:URL){
        guard url.scheme?.lowercased()=="tide" else{return}
        if url.host?.lowercased()=="downloads" {
            center.reload()
            showDownloads(.activity(url,in:center))
            return
        }
        let args=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
        guard url.scheme=="tide",url.host=="download" else{return}
        if let text=args.first(where:{$0.name=="url" || $0.name=="text"})?.value {open(text)}
    }
    func open(_ text:String){
        lookup?.cancel();focused=false;busy=true
        lookup=Task {
            let links=await ShareLinks.scan([text])
            guard !Task.isCancelled else{return}
            busy=false
            openLinks(links,origin:"manual")
        }
    }
    private func openLinks(_ input:ShareLinks,origin:String){
        guard let url=input.first else{DiagnosticLog.record(.resolveFailed,fields:["reason":"input.no_url"]);hint=tr("没有识别到有效链接");return}
        if input.multiple {
            lookup?.cancel();busy=false;focused=false;tab=0;hint=""
            if let recentBatch=incoming.recentBatch,recentBatch.input.urls==input.urls {review=recentBatch;return}
            review?.stop()
            let session=LinkBatchSession(input,origin:origin)
            incoming.recentBatch=session;review=session
            return
        }
        review?.stop();review=nil
        lookup?.cancel();focused=false;busy=true;tab=0;hint=""
        lookup=Task {
            defer{if !Task.isCancelled {busy=false}}
            if url==link,card==nil,let clipTask {
                await clipTask.value
                guard !Task.isCancelled else{return}
                if url==link,let card {selectedInput=url;selected=card;return}
            }
            do {
                let post=try await Resolver.resolve(url,retries:retries,preview:true)
                if !Task.isCancelled {selectedInput=url;selected=post}
            } catch {
                if !Task.isCancelled {
                    if let last=await HistoryItem.preview(for:url),!Task.isCancelled {
                        RequestTrace.action("parse.snapshot_fallback",trace:last.id,values:TracePrivacy.endpoint(url))
                        selectedInput=url;selected=last
                    }else if !Task.isCancelled {hint=error.localizedDescription}
                }
            }
        }
    }
    private func activate(){
        center.warmForegroundSession()
        guard !requestingAccess else{return}
        if permissionsReady {resumeForeground();return}
        requestingAccess=true
        Task { @MainActor in
            await LaunchAccess.request()
            permissionsReady=true
            requestingAccess=false
            // The system prompt can return before the scene becomes active again.
            if phase == .active && UIApplication.shared.applicationState == .active {resumeForeground()}
        }
    }
    private func showDownloads(_ destination:DownloadDestination) {
        clipTask?.cancel();lookup?.cancel();busy=false
        selected=nil;review?.stop();review=nil;focused=false
        downloadDestination=destination
        tab=1
    }
    private func acceptShareRequests()->Bool {
        guard !incoming.shareRequests.isEmpty else{return false}
        let requests=incoming.shareRequests.filter{$0.scene==nil || $0.scene==shareSceneID}
        guard let latest=requests.last else{return false}
        incoming.shareRequests.removeAll{$0.scene==nil || $0.scene==shareSceneID}
        center.reload()
        for request in requests where !request.packet.selection.isEmpty {
            Self.acceptShare(request.packet,center:center)
        }
        if let batch=latest.resultBatch {
            showDownloads(.result(batch,in:center))
        } else {
            let ids=latest.packet.selection.map(\.id)
            showDownloads(.init(ids:ids.isEmpty ? nil : ids))
        }
        history=HistoryItem.load()
        return true
    }
    private func resumeForeground(){
        WebSessions.shared.begin()
        Task{await DiagnosticLog.maintain()}
        if acceptShareRequests(){return}
        history=HistoryItem.load()
        if let url=deferredLink,url.scheme?.lowercased()=="tide",url.host?.lowercased()=="downloads" {
            deferredLink=nil
            route(url)
            return
        }
        center.reload()
        if let input=deferredInput {
            deferredInput=nil
            openLinks(input,origin:"intent")
        } else if let url=deferredLink {
            deferredLink=nil
            if url.scheme=="tide" {route(url)} else {open(url.absoluteString)}
        } else {readPasteboard()}
    }
    static func clipboardParts()->[String] {
        let board=UIPasteboard.general
        var text=board.strings ?? []
        if board.hasURLs {
            for url in board.urls ?? [] where !text.contains(where:{$0.contains(url.absoluteString)}) {
                text.append(url.absoluteString)
            }
        }
        return text
    }
    func readPasteboard(){
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TideUITest") || ProcessInfo.processInfo.arguments.contains("-GalleryProbe"){return}
        #endif
        guard permissionsReady,autoClip,tab==0,selected==nil,review==nil,!busy else{return}
        let pb=UIPasteboard.general
        guard lastChange != pb.changeCount else{return}
        lastChange=pb.changeCount
        clipTask?.cancel();link=nil;card=nil;clipboardInput=ShareLinks()
        guard pb.hasStrings || pb.hasURLs else{return}
        clipTask=Task {
            guard !Task.isCancelled else{return}
            let links=await ShareLinks.scan(Self.clipboardParts())
            guard !Task.isCancelled,let u=links.first else{return}
            clipboardInput=links
            if links.multiple {link=u;return}
            let direct=["mp4","mov","m4v","jpg","jpeg","webp","png","heic"].contains(u.pathExtension.lowercased())
            link=u
            // Reuse the saved cover before the network response. Refresh the
            // card in place without replacing a viewer the user already opened.
            if let last=await HistoryItem.preview(for:u),!Task.isCancelled {card=last;RequestTrace.action("clipboard.snapshot",trace:last.id,values:TracePrivacy.endpoint(u))}
            guard !Task.isCancelled,Site.detect(u) != .web || direct || u.host?.lowercased()=="t.cn" else{return}
            if let post=try? await Resolver.resolve(u,retries:0,origin:"clipboard"),!Task.isCancelled,
               card==nil || !post.images.isEmpty || !post.videos.isEmpty {card=post}
        }
    }
}
