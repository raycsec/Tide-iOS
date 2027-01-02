import SwiftUI
import UIKit
import ActivityKit
import AppIntents
import Combine
import UserNotifications

final class Lifecycle:NSObject,UIApplicationDelegate {
    func application(_ application:UIApplication,didFinishLaunchingWithOptions launchOptions:[UIApplication.LaunchOptionsKey:Any]?=nil)->Bool {
        #if DEBUG && targetEnvironment(simulator)
        EmptyLaunchProbe.begin()
        #endif
        UNUserNotificationCenter.current().delegate=ShareReceiver.shared
        ProcessingWindow.shared.register()
        // Only registration belongs to launch. A visible scene will start
        // its own read. Headless sessions and BG tasks have separate entry points.
        SystemDiagnostics.start()
        return true
    }
    func applicationDidReceiveMemoryWarning(_ application:UIApplication) {
        DiagnosticLog.record(.memoryWarning,count:Transfers.shared.activeCount,
                             fields:["state":String(application.applicationState.rawValue)])
        Task {
            await ImagePipeline.shared.trimMemory()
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

    enum Destination {
        case preview(ShareLinks,origin:String)
        case text(String)
        case downloads(URL)
        case delivery(ShareRequest)
    }

    struct Change:Equatable {
        let id=UUID()
        let automatic:Bool
    }

    @Published private(set) var change=Change(automatic:false)
    @Published var recentBatch:LinkBatchSession?
    private(set) var pending:Destination?
    private var deliveries=[ShareRequest]()

    // The most recent explicit action owns navigation. Pending handoffs still
    // need to enqueue their transfers even when a later preview wins.
    private func stage(_ destination:Destination?,automatic:Bool=true) {
        pending=destination
        change=Change(automatic:automatic)
    }

    // Keep the Intent entry point independent of SwiftUI subscription timing.
    var links:ShareLinks? {
        get {
            if case .preview(let input,_)?=pending {return input}
            return nil
        }
        set {
            if let input=newValue {stage(.preview(input,origin:"intent"))}
            else if case .preview?=pending {takeControl()}
        }
    }
    func receive(_ request:ShareRequest) {
        deliveries.append(request)
        stage(.delivery(request))
    }
    func receive(_ url:URL) {
        guard url.scheme?.lowercased()=="tide" else {stage(.text(url.absoluteString));return}
        switch url.host?.lowercased() {
        case "downloads":stage(.downloads(url))
        case "download":
            let args=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
            if let text=args.first(where:{$0.name=="url" || $0.name=="text"})?.value,!text.isEmpty {
                stage(.text(text))
            }
        default:break
        }
    }
    /// A link can be parsed without a transfer inventory. Never consume
    /// queued handoffs or resolve a download destination against an empty store.
    func takePreview() -> Destination? {
        switch pending {
        case .preview?, .text?:
            defer {pending=nil}
            return pending
        default:return nil
        }
    }
    func takeControl() {
        guard pending != nil else{return}
        stage(nil,automatic:!deliveries.isEmpty)
    }
    func needsFreshQueue(in scene:String?)->Bool {
        if case .downloads?=pending {return true}
        return hasDelivery(in:scene)
    }
    func hasDelivery(in scene:String?)->Bool {
        deliveries.contains{$0.scene==nil || $0.scene==scene}
    }

    /// Only claim deliveries once the destination scene has a fresh inventory.
    func take(in scene:String?)->(packets:[ShareRequest],destination:Destination?) {
        let ready=deliveries.filter{$0.scene==nil || $0.scene==scene}
        deliveries.removeAll{$0.scene==nil || $0.scene==scene}
        if case .delivery(let request)?=pending,!ready.contains(where:{$0.id==request.id}) {
            return (ready,nil)
        }
        defer {pending=nil}
        return (ready,pending)
    }
}

private struct RootPreview:Identifiable {
    enum RecordDocument {
        case selected(RecordFiles.Selection)
        case unsupported
    }
    enum Content {
        case post(Post,URL?)
        case batch(LinkBatchSession)
        case records(RecordDocument)
    }
    let id=UUID()
    let content:Content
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
    @State private var historyRevision:UInt=0
    @State private var value=""
    @State private var hint=""
    @State private var parsedInput=ShareLinks()
    @State private var clipboardInput=ShareLinks()
    @State private var preview:RootPreview?
    @State private var card:Post?
    @State private var link:URL?
    @State private var busy=false
    @State private var lastChange = -1
    @State private var lookup:Task<Void,Never>?
    @State private var clipTask:Task<Void,Never>?
    @State private var scanningChange:Int?
    @State private var clipboardPreview=ClipboardPreview<Post>()
    @State private var resumeClipboard=false
    @State private var firstDisplay=false
    @State private var needsActivation=true
    @State private var historyWarmup=HistoryWarmup()
    @State private var permissionsReady=false
    @State private var queueReady=false
    @State private var queueFailed=false
    @State private var foreground:Task<Void,Never>?
    @State private var requestingAccess=false
    @State private var sceneActive=false
    @State private var shareSceneID:String?
    @State private var downloadDestination:DownloadDestination?
    @FocusState private var focused:Bool
    private var tabs:some View {
        TabView(selection:Binding(get:{tab},set:{next in
            guard next != tab else{return}
            // Switching to the retry placeholder must not discard its input.
            if !queueFailed {incoming.takeControl()}
            tab=next
        })) {
            Tab("提取",systemImage:"link",value:0){home.tabRoot(preview==nil)}
            Tab("下载",systemImage:"arrow.down.circle",value:1){
                if queueReady { QueueView(center:center,windowWidth:windowWidth,destination:$downloadDestination) }
                else { queuePlaceholder }
            }
                .badge(center.events.summary.activeCount)
            Tab("历史",systemImage:"clock",value:2){
                if queueReady {
                    Timeline(revision:historyRevision,center:center){
                        historyRevision &+= 1;tab=1
                    }
                } else { queuePlaceholder }
            }
            Tab("设置",systemImage:"gearshape",value:3){Settings()}
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    private var queueRetry: ReadRetryBanner {
        ReadRetryBanner(source: .downloads) { resumeForeground() }
    }

    private var queueWarning: some View {
        queueRetry.background(.regularMaterial)
    }

    var body:some View {
        tabs
        .safeAreaInset(edge:.top,spacing:0){
            if queueFailed && preview == nil && (queueReady || tab==0 || tab==3) {queueWarning}
        }
        .background {
            ShareSceneReader(identifier:$shareSceneID,onFirstDisplay:{ firstDisplayReady() })
        }
        .onGeometryChange(for:CGFloat.self){$0.size.width} action:{width in windowWidth=width}
        .sheet(item:$preview,onDismiss:{historyRevision &+= 1}){shown in
            NavigationStack {
                switch shown.content {
                case .records(let document):
                    Group {
                        switch document {
                        case .selected(let selection):
                            // Each OS handoff owns its preview and scope, even if the
                            // previous document's review sheet was still on screen.
                            RecordBackupView(externalSelection: selection).id(shown.id)
                        case .unsupported:
                            ContentUnavailableView("请选择 .tidebackup 记录备份文件。", systemImage: "doc.badge.ellipsis")
                        }
                    }.toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { close(shown) }
                        }
                    }
                case .post(let post,let input):
                    Detail(post:post,center:center,input:input){_ in close(shown,submitted:true)}
                case .batch(let batch):
                    BatchReview(session:batch,center:center,close:{close(shown)}){_ in close(shown,submitted:true)}
                }
            }
            .safeAreaInset(edge:.top,spacing:0){
                if queueFailed {queueWarning}
            }
            .environment(\.downloadQueueReady,queueReady && !queueFailed && foreground==nil)
            .mediaPage(in:windowWidth)
        }
        .onReceive(NotificationCenter.default.publisher(for:LinkBatchSession.historyUpdated)){_ in
            historyRevision &+= 1
        }
        .onOpenURL { url in
            guard url.isFileURL else { incoming.receive(url); return }
            // A file URL is a document, never remote text for the link extractor.
            // Take its short-lived security scope before returning to UIKit.
            let document: RootPreview.RecordDocument
            do {
                document = .selected(try RecordFiles.Selection(url))
                RecordImportTrace.mark("document-open-received")
            } catch {
                // A provider delivering an unsupported file must not leave the
                // user on an unrelated screen with no explanation. Do not log
                // its name, contents or security-scoped URL.
                document = .unsupported
                RecordImportTrace.mark("document-open-rejected")
            }
            lookup?.cancel()
            busy = false
            incoming.takeControl()
            closePreview()
            preview = RootPreview(content: .records(document))
        }
        .onChange(of:incoming.change){_,change in
            guard change.automatic else{return}
            if incoming.pending != nil {lookup?.cancel();busy=false}
            if firstDisplay && sceneActive {resumeForeground()}
        }
        .onChange(of:shareSceneID){_,_ in
            if firstDisplay && sceneActive && incoming.hasDelivery(in:shareSceneID) {resumeForeground()}
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
            historyWarmup.cancel()
        }
        .task(id:phase == .active && queueReady && !queueFailed){
            guard phase == .active,queueReady,!queueFailed else{return}
            WebCacheReclaimer.resume()
            await LocalStorage.scheduleMaintenance()
        }
        .onChange(of:phase,initial:true){_,now in
            sceneActive=now == .active
            if now == .active {activate()}
            if now == .background {
                foreground?.cancel()
                foreground=nil
                needsActivation=true
                historyWarmup.cancel()
                if !busy {stopClipboardPreview(resume:true)}
                center.requireRefreshOnActivation()
            }
        }
        .onChange(of:tab){_,current in
            if current != 1 {downloadDestination=nil}
            if current==0 {readPasteboard()}
            else if !busy {stopClipboardPreview(resume:true)}
        }
        .onChange(of:autoClip){_,on in
            lastChange = -1
            if on {readPasteboard()} else {stopClipboardPreview();link=nil;card=nil;clipboardInput=ShareLinks()}
        }
        .onChange(of:showActivity){_,enabled in center.activityPreferenceChanged(enabled)}
        .onChange(of:showActivityCover){_,_ in center.liveDownloads.coverPreferenceChanged(rows:center.rows)}
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {EmptyLaunchProbe.rootAppeared()}
        .task {await runSimulatorProbe()}
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private func runSimulatorProbe() async {
        let args=ProcessInfo.processInfo.arguments
        guard args.contains("-TideUITest") else{return}
        await center.prepare()
        queueReady=true
        if args.contains("-BackgroundProbe"){await BackgroundProbe.run();return}
        if args.contains("-ActivityProbe"){await ActivityProbe.run();return}
        if args.contains("-WebTransferProbe"){present(await WebProbe.run());return}
        var sample=SimulatorProbe.example()
        card=sample;link=sample.source
        if args.contains("-LinkBatchProbe") || args.contains("-ClipboardBatchProbe") {
            clipboardInput=BatchProbe.sample
            card=nil;link=nil
            if args.contains("-LinkBatchProbe") {
                let session=BatchProbe.session()
                incoming.recentBatch=session;present(session)
            }
            return
        }
        if args.contains("-PadHistoryProbe"){
            let work=SimulatorProbe.mixedExample()
            HistoryItem.record(work)
            historyRevision &+= 1
            tab=2
            return
        }
        if args.contains("-RecordSwipeProbe"), let image = sample.images.first,
           let file = image.urls.first, file.isFileURL {
            // Exercise the real download list in a simulator without Photos
            // access, a network request or an externally supplied file.
            var item = Transfer(title: "海边的日落", site: .web, asset: image,
                                album: false, retries: 0, source: sample.source)
            item.phase = .finished
            item.progress = 1
            do {
                try FileManager.default.createDirectory(at: item.folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: file, to: item.primary)
                center.put(item)
            } catch { hint = error.localizedDescription }
            tab = 1
            return
        }
        if args.contains("-GalleryProbe"){present(sample)}
        else if args.contains("-CheckVersions"){present(SimulatorProbe.photoExample())}
        else if args.contains("-CheckPaging") || args.contains("-GalleryPagesProbe"){
            var pages=sample
            let black=SimulatorProbe.blackPhoto().images
            pages.images=args.contains("-GalleryPagesProbe") ? black+sample.images:sample.images+black
            present(pages)
        }
        else if args.contains("-GalleryDarkProbe") || args.contains("-CheckAlbumLink"){
            do {present(try await SimulatorProbe.blackAlbumPhoto())}
            catch {hint=error.localizedDescription}
        }
        else if args.contains("-PhotoProbe"){present(SimulatorProbe.photoExample())}
        else if args.contains("-DuplicateProbe"){present(SimulatorProbe.duplicateExample())}
        else if args.contains("-MixedProbe"){present(SimulatorProbe.mixedExample())}
        else if args.contains("-PreviewProbe"){present(sample)}
        else if args.contains("-FormatsProbe"){
            let cover=sample.cover
            let specs:[(Int,Int,Double)]=[(15360,8640,50),(3840,2160,60000.0/1001),(3840,2160,50),(1920,1080,30000.0/1001),(1920,1080,24000.0/1001),(1080,1920,25)]
            sample.videos=specs.enumerated().map{index,spec in
                let url=URL(string:"https://media.example.org/debug-\(index).mp4")!
                let rate=[88000000,26600000,22500000,9900000,7200000,5200000][index]
                SizeHeader.record(url,metadata:["contentLength":rate*10])
                return Resource(kind:.video,urls:[url],preview:cover,w:spec.0,h:spec.1,rate:rate,fps:spec.2,codec:"HEVC")
            }
            present(sample)
        }
        else if args.contains("-FavoritesProbe"){
            let record=SimulatorProbe.historyExample()
            HistoryItem.record(record)
            HistoryItem.setFavorite(HistoryItem(record),favorite:true)
            historyRevision &+= 1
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

    private func queueUnavailable(){
        queueFailed=true
    }

    @ViewBuilder private var queuePlaceholder:some View {
        if queueFailed {
            ContentUnavailableView {
                Label(ReadRetryBanner.Source.downloads.message, systemImage:"exclamationmark.triangle")
            } actions:{
                queueRetry.button
            }
        } else {ProgressView()}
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
                                incoming.takeControl();focused=false;present(recentBatch)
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
            Button {incoming.takeControl();openLinks(input,origin:"clipboard")} label:{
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
                            MediaThumbnail(source:PreviewSource(item,site:post.site,source:post.source),postCover:true,thumbnailPixels:280)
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
                incoming.takeControl()
                let input=clipboardInput.first==u && !clipboardInput.multiple ? clipboardInput:ShareLinks(u.absoluteString)
                openLinks(input,origin:"clipboard")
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
                #if DEBUG && targetEnvironment(simulator)
                .onChange(of:value){_,text in FirstInputProbe.current?.typed(text)}
                #endif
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
                    incoming.takeControl()
                    if busy {lookup?.cancel();busy=false} else {open(value)}
                } label:{
                    if busy {Label("取消解析",systemImage:"xmark").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                    else {Label(parsedInput.multiple ? tr("批量预览"):tr("解析链接"),systemImage:"arrow.right").foregroundStyle(Color.onAction).frame(maxWidth:.infinity)}
                }.buttonStyle(.glassProminent).controlSize(.large).tint(.action)
                    #if DEBUG && targetEnvironment(simulator)
                    .accessibilityIdentifier(FirstInputProbe.current?.marker(
                        ready:queueReady && !queueFailed && foreground == nil
                    ) ?? "home.parse")
                    #else
                    .accessibilityIdentifier("home.parse")
                    #endif
            }
        }.panel()
    }
    private func closePreview() {
        if case .batch(let active)?=preview?.content {active.stop()}
        preview=nil
    }
    private func close(_ original:RootPreview,submitted:Bool=false) {
        guard preview?.id==original.id else{return}
        closePreview()
        if submitted {tab=1}
    }
    private func present(_ post:Post?,input:URL?=nil) {
        closePreview()
        if let post {preview=RootPreview(content:.post(post,input))}
    }
    private func present(_ session:LinkBatchSession) {
        if case .batch(let active)?=preview?.content,active === session {return}
        closePreview()
        preview=RootPreview(content:.batch(session))
    }
    private func route(_ destination:Incoming.Destination) {
        switch destination {
        case .preview(let input,let origin):
            openLinks(input,origin:origin)
        case .text(let text):
            closePreview()
            tab=0
            open(text)
        case .downloads(let url):
            showDownloads(.activity(url,in:center))
        case .delivery(let request):
            if let batch=request.resultBatch {showDownloads(.result(batch,in:center))}
            else {
                let ids=request.packet.selection.map(\.id)
                showDownloads(.init(ids:ids.isEmpty ? nil:ids))
            }
        }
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
        // Preview, selection and text export do not depend on disk recovery.
        // The presentation environment gates the media commit until dedup is safe.
        guard let url=input.first else{DiagnosticLog.record(.resolveFailed,fields:["reason":"input.no_url"]);hint=tr("没有识别到有效链接");return}
        if input.multiple {
            lookup?.cancel();busy=false;focused=false;tab=0;hint=""
            if let recentBatch=incoming.recentBatch,recentBatch.input.urls==input.urls {present(recentBatch);return}
            let session=LinkBatchSession(input,origin:origin)
            incoming.recentBatch=session;present(session)
            return
        }
        closePreview()
        lookup?.cancel();focused=false;busy=true;tab=0;hint=""
        lookup=Task {
            defer{if !Task.isCancelled {busy=false}}
            guard !Task.isCancelled else{return}
            // A clipboard tap can join its in-flight preview. An explicit
            // manual refresh still resolves the URL again.
            if url==link,card==nil || origin=="clipboard" {
                if card==nil {await clipboardPreview.waitForCandidate()}
                guard !Task.isCancelled else{return}
                if url==link,let card {present(card,input:url);return}
            }
            do {
                let post=try await Resolver.resolve(url,retries:retries,preview:true)
                if !Task.isCancelled {present(post,input:url)}
            } catch {
                if !Task.isCancelled {
                    if let last=await HistoryItem.preview(for:url),!Task.isCancelled {
                        RequestTrace.action("parse.snapshot_fallback",trace:last.id,values:TracePrivacy.endpoint(url))
                        present(last,input:url)
                    }else if !Task.isCancelled {hint=error.localizedDescription}
                }
            }
        }
    }
    private func firstDisplayReady(){
        guard !firstDisplay else{return}
        firstDisplay=true
        #if DEBUG && targetEnvironment(simulator)
        EmptyLaunchProbe.frameCommitted()
        #endif
        if sceneActive {activate()}
    }

    private func activate(){
        guard firstDisplay,sceneActive else{return}
        if needsActivation {
            Task(priority: .utility) { await DownloadNotifications.removeStaleResults() }
            // Warm just the first history page. A foreground search or a
            // queued handoff takes precedence over speculative work.
            if tab==0 && incoming.pending==nil && !incoming.hasDelivery(in:shareSceneID) {
                historyWarmup.start()
            }
            WebSessions.shared.begin()
        }
        resumeForeground()
        #if DEBUG && targetEnvironment(simulator)
        // Keep permissions pending without a real prompt or clipboard access.
        if FirstInputProbe.current != nil {return}
        #endif
        guard !permissionsReady,!requestingAccess else{return}
        requestingAccess=true
        Task { @MainActor in
            await LaunchAccess.request()
            permissionsReady=true
            requestingAccess=false
            // Do not gate the entire window or resume the queue twice when
            // the system prompt temporarily makes this scene inactive.
            if sceneActive && UIApplication.shared.applicationState == .active {readPasteboard()}
        }
    }
    private func showDownloads(_ destination:DownloadDestination) {
        stopClipboardPreview(resume:true);lookup?.cancel();busy=false
        closePreview();focused=false
        downloadDestination=destination
        tab=1
    }
    private func resumeForeground(){
        guard firstDisplay && sceneActive else{return}
        if let destination=incoming.takePreview() {route(destination)}
        guard foreground==nil else{return}
        let fresh=incoming.needsFreshQueue(in:shareSceneID)
        guard needsActivation || fresh || queueFailed || !queueReady else {
            readPasteboard()
            return
        }
        needsActivation=false
        let requested=incoming.change.id
        foreground=Task { @MainActor in
            guard !Task.isCancelled else{return}
            if fresh {await center.reload(requireFresh:true)}
            else {await center.activateQueue()}
            guard !Task.isCancelled else{return}
            foreground=nil
            // Publish readiness independently of navigation. A user can
            // switch tabs or replace a link while the single read is in flight.
            guard center.inventoryCurrent else{queueUnavailable();return}
            queueReady=true;queueFailed=false
            BackgroundStatus.shared.start()
            center.warmForegroundSession()
            #if DEBUG && targetEnvironment(simulator)
            EmptyLaunchProbe.activated(center.rows.count)
            #endif
            historyRevision &+= 1
            guard sceneActive else{return}
            // A handoff may have arrived since the snapshot began, or the
            // reader may only now know which window owns the delivery.
            if incoming.needsFreshQueue(in:shareSceneID) && (!fresh || requested != incoming.change.id) {
                resumeForeground()
                return
            }
            guard requested==incoming.change.id else{
                if let destination=incoming.takePreview() {route(destination)}
                return
            }
            let next=incoming.take(in:shareSceneID)
            for request in next.packets where !request.packet.selection.isEmpty {
                Self.acceptShare(request.packet,center:center)
            }
            if let destination=next.destination {route(destination)}
            else if next.packets.isEmpty && incoming.pending==nil {readPasteboard()}
        }
    }
    static func clipboardParts()->[String] {
        let board=UIPasteboard.general
        return ShareLinks.clipboardParts(board.strings ?? [],urls:board.hasURLs ? (board.urls ?? []):[])
    }
    private var canReadClipboard:Bool {
        firstDisplay && permissionsReady && sceneActive && incoming.pending==nil && autoClip && tab==0 && preview==nil && !busy && !focused
    }
    private func stopClipboardPreview(resume:Bool=false) {
        if !resume {resumeClipboard=false}
        else if link != nil,card==nil,clipboardPreview.isLoading {resumeClipboard=true}
        clipTask?.cancel()
        clipTask=nil
        scanningChange=nil
        clipboardPreview.cancel()
    }
    func readPasteboard(){
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TideUITest") || ProcessInfo.processInfo.arguments.contains("-GalleryProbe"){return}
        #endif
        guard canReadClipboard else{return}
        let pb=UIPasteboard.general
        let change=pb.changeCount
        // Permission completion and disk recovery can race. The first reader
        // already owns this board revision until its async scan returns.
        if scanningChange==change {return}
        if lastChange==change {
            // Continue only an interrupted preview. Reuse the parsed URL
            // without reading clipboard contents a second time.
            if resumeClipboard,let link,!clipboardInput.multiple {startClipboardPreview(link)}
            return
        }
        stopClipboardPreview();link=nil;card=nil;clipboardInput=ShareLinks()
        guard pb.hasStrings || pb.hasURLs else{lastChange=change;return}
        scanningChange=change
        clipTask=Task {
            defer {
                if !Task.isCancelled && scanningChange==change {
                    clipTask=nil
                    scanningChange=nil
                }
            }
            guard !Task.isCancelled,canReadClipboard,pb.changeCount==change else{return}
            let links=await ShareLinks.scan(pb.strings ?? [],representations:pb.hasURLs ? (pb.urls ?? []):[])
            guard !Task.isCancelled,canReadClipboard,pb.changeCount==change else{return}
            lastChange=change
            guard let u=links.first else{return}
            clipboardInput=links
            if links.multiple {link=u;return}
            link=u
            startClipboardPreview(u)
        }
    }
    private func startClipboardPreview(_ u:URL) {
        resumeClipboard=false
        let direct=["mp4","mov","m4v","jpg","jpeg","webp","png","heic"].contains(u.pathExtension.lowercased())
        let allowed=Site.detect(u) != .web || direct || u.host?.lowercased()=="t.cn"
        let remote:ClipboardPreview<Post>.Load?
        if allowed {
            remote={try? await Resolver.resolve(u,retries:0,origin:"clipboard")}
        } else {remote=nil}
        clipboardPreview.start(cached:{await HistoryItem.preview(for:u)},remote:remote,
                               containsMedia:{!$0.images.isEmpty || !$0.videos.isEmpty}) { post,source in
            guard autoClip, link==u else{return}
            card=post
            if source == .history {
                RequestTrace.action("clipboard.snapshot",trace:post.id,values:TracePrivacy.endpoint(u))
            }
        }
    }
}
