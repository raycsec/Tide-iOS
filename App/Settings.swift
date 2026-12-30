import SwiftUI
import WebKit

struct Settings:View {
    @Environment(\.openURL) private var openURL
    @AppStorage("theme",store:Space.defaults) var theme=0
    @AppStorage("autoClip",store:Space.defaults) var clip=true
    @AppStorage("activity",store:Space.defaults) var activity=true
    @AppStorage("activity.cover",store:Space.defaults) private var showActivityCover=true
    @AppStorage("activity.minutes",store:Space.defaults) private var activityMinutes=ActivityTiming.standard
    @AppStorage("web.render",store:Space.defaults) private var webRender=true
    @AppStorage("web.workers",store:Space.defaults) private var webWorkers=4
    @AppStorage("web.gallery",store:Space.defaults) private var webGallery=true
    @AppStorage("album",store:Space.defaults) var album=true
    @AppStorage("retries",store:Space.defaults) var retries=2
    @AppStorage("lanes",store:Space.defaults) var lanes=4
    @AppStorage("copy",store:Space.defaults) var copy=false
    @AppStorage("video",store:Space.defaults) var video=0
    @AppStorage("photoPreference",store:Space.defaults) private var photoPreference="AUTO"
    @StateObject private var google=YouTubeAccount.shared
    @State private var login:Site?
    @Environment(\.scenePhase) var phase
    @State private var accounts:[Site:AccountState]=[:]
    @State private var checkID=0
    @State private var path:[SettingsPage]=[]
    var body:some View {
        NavigationStack(path:$path) {
            Form {
                Section("显示与语言") {
                    Picker("外观",selection:$theme){Text("跟随系统").tag(0);Text("浅色").tag(1);Text("深色").tag(2)}
                    Button {
                        if let u=URL(string:UIApplication.openSettingsURLString){openURL(u)}
                    }label:{
                        HStack{
                            Label("应用语言",systemImage:"globe").foregroundStyle(.primary)
                            Spacer()
                            Text(Locale.current.localizedString(forIdentifier:Bundle.main.preferredLocalizations.first ?? "zh-Hans") ?? "").foregroundStyle(.secondary)
                            Image(systemName:"arrow.up.right").font(.footnote)
                        }
                    }
                }
                Section {
                    NavigationLink(value:SettingsPage.guide){Label("Siri 与快捷指令",systemImage:"waveform")}
                    NavigationLink(value:SettingsPage.storage){Label("储存空间",systemImage:"internaldrive")}
                    NavigationLink(value:SettingsPage.records){Label("记录备份与恢复",systemImage:"arrow.up.arrow.down.circle")}.accessibilityIdentifier("settings.records")
                    NavigationLink(value:SettingsPage.logs){Label("诊断日志",systemImage:"doc.text.magnifyingglass")}
                    NavigationLink(value:SettingsPage.permissions){Label("权限管理",systemImage:"hand.raised")}
                }
                Section("常用") {
                    TideToggle("剪贴板识别",isOn:$clip)
                    TideToggle("保存到相册",isOn:$album)
                    TideToggle("下载时默认复制文案",isOn:$copy)
                }
                Section {
                    TideToggle("实时活动",isOn:$activity)
                    TideToggle("显示缩略图和封面",isOn:$showActivityCover)
                    if activity {
                        Picker("完成后锁屏保留",selection:$activityMinutes) {
                            ForEach(ActivityTiming.minutes,id:\.self){value in
                                Text(ActivityTiming.label(value)).tag(value)
                            }
                        }
                    }
                } header: {
                    Text("下载状态")
                } footer: {
                    VStack(alignment:.leading,spacing:4) {
                        if showActivityCover {
                            Text("实时活动显示当前下载的缩略图，结果通知附上可用的任务封面。")
                        }
                        Text("允许通知后，每批只在完成或出错时提醒一次。")
                    }
                }
                downloadPreferences
                webPreferences
                Section {
                    ForEach(AccountCheck.sites,id:\.self){site in
                        Button {
                            if site == .red {RedPage.invalidate()}
                            WebSessions.shared.pause(site);login=site
                        } label:{
                            HStack{
                                SiteBadge(site:site)
                                VStack(alignment:.leading,spacing:2){
                                    Text(site.label).foregroundStyle(.primary)
                                    if site == .red {Text(RedSite.label(RedSite.entry)).font(.caption).foregroundStyle(.secondary)}
                                }
                                Spacer()
                                Text((accounts[site] ?? .checking).text).font(.subheadline).foregroundStyle(accounts[site] == .signedIn ? Color.green:accounts[site] == .expired ? Color.orange:Color.secondary)
                                Image(systemName:"chevron.right").font(.caption)
                            }
                        }.contextMenu{Button("清除此平台登录状态",role:.destructive){clear(site)}}
                    }
                    NavigationLink(value:SettingsPage.youtube){
                        HStack{SiteBadge(site:.youtube);Text("YouTube");Spacer();Text(google.settingsStatus).foregroundStyle(.secondary).font(.subheadline)}
                    }
                } header:{Text("平台账号")}
                footer:{Text("长按清除登录状态。YouTube 单独管理。")}
                Section("关于"){
                    NavigationLink(value:SettingsPage.about){
                        LabeledContent {
                            Text(verbatim:AboutView.version)
                        } label:{Label("关于拾流",systemImage:"info.circle")}
                    }
                }
            }.scrollContentBackground(.hidden).background(TideBackground()).navigationTitle("设置")
            .navigationDestination(for:SettingsPage.self){page in page.destination}
            .sheet(isPresented:Binding(get:{login != nil},set:{if !$0 {if let s=login {WebSessions.shared.resume(s)};login=nil;refresh()}})){
                if login == .red {
                    RedLoginView {state in accounts[.red]=state;login=nil;refresh()}
                } else if let s=login {Browser(site:s)}
            }.task(id:checkID){await validate()}
            #if DEBUG && targetEnvironment(simulator)
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-PrefsProbe"))){
                NavigationStack {Form {downloadPreferences;webPreferences}.navigationTitle("设置")}
            }
            #endif
            .onChange(of:phase){_,new in if new == .active && login==nil {refresh()}}
            .refreshable{await validate(force:true)}
        }.tabRoot(path.isEmpty && login==nil)
        #if DEBUG && targetEnvironment(simulator)
        .task {
            let args=ProcessInfo.processInfo.arguments
            guard args.contains("-TideUITest") else{return}
            let targets:[String:[SettingsPage]]=[
                "-LogsProbe":[.logs],"-LogDetailProbe":[.logs],"-AccessProbe":[.permissions],"-GuideProbe":[.guide],"-AboutProbe":[.about],
                "-LicenseProbe":[.about,.license],"-StorageProbe":[.storage],
                "-YouTubeProbe":[.youtube],"-AccountProbe":[.youtube]
            ]
            guard let selected=targets.first(where:{args.contains($0.key)}) else{return}
            try? await Task.sleep(for:.milliseconds(350))
            if selected.key=="-LogDetailProbe",let recent=await DiagnosticLog.packages().first(where:{$0.count>=4}) {
                path=[.logs,.logDetail(recent.id)]
            } else {
                path=selected.value
            }
            if selected.key=="-LicenseProbe" {
                if await SimulatorProbe.awaitSignal("licenseBack") {path=[.about]}
                if await SimulatorProbe.awaitSignal("settingsBack") {path=[]}
            }
        }
        #endif
    }
    private var webPreferences:some View {
        Section {
            TideToggle("静默扫描动态内容",isOn:$webRender)
            TideToggle("自动补充关联图集",isOn:$webGallery)
            Stepper(value:$webWorkers,in:1...WebConcurrency.maximum){
                setting(fmt("并行解析 %ld 路",webWorkers),tr("适用于多条链接和网页扫描，结果不限条数。"))
            }
        }header:{Text("链接解析与网页扫描")}
        footer:{Text("关联图集仅扫描同目录的图片入口。")}
    }
    private var downloadPreferences:some View {
        Section("下载偏好"){
            Picker(selection:$photoPreference){
                ForEach(PhotoVersion.preferences,id:\.self){name in Text(verbatim:name).tag(name)}
            } label:{
                setting(tr("图片格式偏好"),tr("格式不可用时选最高分辨率原图。"))
            }
            Picker(selection:$video){
                ForEach(VideoProfile.limits,id:\.self){v in Text(verbatim:VideoProfile.label(v)).tag(v)}
            } label:{
                setting(tr("视频分辨率偏好"),tr("AUTO 先选分辨率，再选帧率。"))
            }
            Stepper(value:$retries,in:0...RetryPolicy.limit) {
                setting(fmt("失败重试 %ld 次",retries),retries==0 ? tr("失败后直接尝试备用地址。"):fmt("含首次，主地址最多尝试 %ld 次。",retries+1))
            }
            Stepper(value:$lanes,in:1...8) {
                setting(fmt("并行下载 %ld 路",lanes),lanes==1 ? tr("分片按顺序下载。"):tr("适用于分片流和支持分段的大视频。"))
            }
        }
    }
    private func setting(_ title:String,_ hint:String)->some View {
        VStack(alignment:.leading,spacing:4){
            Text(title).monospacedDigit()
            Text(hint).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(.vertical,3)
    }
    func refresh(){checkID+=1}
    func validate(force:Bool=false) async {
        let pass=checkID
        await WebSessions.shared.synchronize()
        guard !Task.isCancelled && pass==checkID else{return}
        Task{await google.check()}
        for site in AccountCheck.sites {accounts[site] = .checking}
        await withTaskGroup(of:(Site,AccountState).self) { group in
            for s in AccountCheck.sites {group.addTask{(s,await AccountCheck.state(s,force:force))}}
            for await (s,result) in group where !Task.isCancelled && pass==checkID && login != s {accounts[s]=result}
        }
    }
    func clear(_ site:Site){
        if site == .red {RedPage.invalidate()}
        Task{await WebSessions.shared.signOut(site);refresh()}
    }
}
struct Browser:View {
    let site:Site
    @Environment(\.dismiss) var dismiss
    @State private var address=""
    @State private var syncing:Task<Void,Never>?
    @State private var failed=false
    var body:some View {
        NavigationStack {
            Web(site:site,host:$address).navigationTitle(address).navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge:.top,spacing:0){
                    if failed {
                        Label("未能同步，请完成网页登录后重试。",systemImage:"exclamationmark.circle")
                            .font(.footnote).padding(12).frame(maxWidth:.infinity)
                            .background(.regularMaterial)
                    }
                }
                .toolbar{
                    ToolbarItem(placement:.cancellationAction){Button("取消"){syncing?.cancel();dismiss()}}
                    ToolbarItem(placement:.confirmationAction){
                        if syncing != nil {ProgressView()}
                        else {Button(failed ? tr("重试"):tr("完成"),action:synchronize)}
                    }
                }
        }.onDisappear{syncing?.cancel()}
    }
    private func synchronize(){
        guard syncing==nil else{return}
        failed=false
        syncing=Task { @MainActor in
            defer {syncing=nil}
            let copied=await WebSessions.shared.accept(site)
            guard !Task.isCancelled else{return}
            // Settings checks the account with the platform after dismissal.
            guard copied else{failed=true;return}
            dismiss()
        }
    }
    struct Web:UIViewRepresentable {
        let site:Site
        @Binding var host:String
        final class Coordinator:NSObject,WKNavigationDelegate {
            var parent:Web
            init(_ p:Web){parent=p}
            func webView(_ webView:WKWebView,didCommit navigation:WKNavigation!){parent.host=webView.url?.host ?? ""}
            func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void){
                let scheme=navigationAction.request.url?.scheme
                decisionHandler(scheme=="https" || scheme=="about" || scheme=="data" ? .allow:.cancel)
            }
        }
        func makeCoordinator()->Coordinator{Coordinator(self)}
        func makeUIView(context:Context)->WKWebView {
            let v=WKWebView()
            WebCacheReclaimer.opened(v)
            v.navigationDelegate=context.coordinator
            v.allowsBackForwardNavigationGestures=true
            let links:[Site:String]=[.bili:"https://passport.bilibili.com/h5-app/passport/login",.weibo:"https://passport.weibo.cn/signin/login",.douyin:"https://www.douyin.com/"]
            if site == .douyin {v.customUserAgent=Resolver.desktop}
            if let u=links[site]?.address {v.load(URLRequest(url:u))}
            return v
        }
        func updateUIView(_ v:WKWebView,context:Context){}
        static func dismantleUIView(_ view:WKWebView,coordinator:Coordinator) {
            view.stopLoading()
            WebCacheReclaimer.closed(view)
        }
    }
}
