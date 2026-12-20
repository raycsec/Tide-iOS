import SwiftUI
import WebKit

struct Settings:View {
    @Environment(\.openURL) private var openURL
    @AppStorage("theme",store:Space.defaults) var theme=0
    @AppStorage("autoClip",store:Space.defaults) var clip=true
    @AppStorage("activity",store:Space.defaults) var activity=true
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
    var body:some View {
        NavigationStack {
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
                    NavigationLink {AutomationGuide()} label:{Label("Siri 与快捷指令",systemImage:"waveform")}
                    NavigationLink {StorageView()} label:{Label("储存空间",systemImage:"internaldrive")}
                }
                Section("常用") {
                    Toggle("剪贴板识别",isOn:$clip)
                    Toggle("保存到相册",isOn:$album)
                    Toggle("实时活动",isOn:$activity)
                    Toggle("默认勾选文案",isOn:$copy)
                }
                Section("下载偏好"){
                    Picker("图片格式偏好",selection:$photoPreference){
                        ForEach(PhotoVersion.preferences,id:\.self){name in Text(verbatim:name).tag(name)}
                    }
                    Text("AUTO 优先最高分辨率。没有偏好格式时自动回退，保留源文件。").font(.footnote).foregroundStyle(.secondary)
                    Picker("视频分辨率偏好",selection:$video) {
                        ForEach(VideoProfile.limits,id:\.self){v in Text(verbatim:VideoProfile.label(v)).tag(v)}
                    }
                    Text("AUTO 优先最高分辨率，同分辨率优先高帧率。指定档位时，优先选短边不超过该值的最高规格，若都超出则选最低档。").font(.footnote).foregroundStyle(.secondary)
                    Stepper("失败重试 \(retries) 次",value:$retries,in:0...RetryPolicy.limit)
                    Picker("并行下载",selection:$lanes){
                        ForEach([1,2,4,6,8],id:\.self){n in Text(n==1 ? tr("单路"):fmt("%ld 路",n)).tag(n)}
                    }
                    Text("支持分段的大视频会并行下载。实际并发由系统和服务器决定。").font(.footnote).foregroundStyle(.secondary)
                }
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
                    NavigationLink {
                        YouTubeAccountView()
                    } label:{
                        HStack{SiteBadge(site:.youtube);Text("YouTube");Spacer();Text(google.state.text).foregroundStyle(.secondary).font(.subheadline)}
                    }
                } header:{Text("平台账号")}
                Section {
                    Text("登录后点「完成」同步，长按平台可清除登录状态。").font(.footnote).foregroundStyle(.secondary).padding(.vertical,4)
                }
            }.scrollContentBackground(.hidden).background(TideBackground()).navigationTitle("设置")
            .sheet(isPresented:Binding(get:{login != nil},set:{if !$0 {if let s=login {WebSessions.shared.resume(s)};login=nil;refresh()}})){
                if login == .red {
                    RedLoginView {state in accounts[.red]=state;login=nil;refresh()}
                } else if let s=login {Browser(site:s){sync(s)}}
            }.task(id:checkID){await validate()}
            #if DEBUG && targetEnvironment(simulator)
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-GuideProbe"))){
                NavigationStack {AutomationGuide()}
            }
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-StorageProbe"))){
                NavigationStack {StorageView()}
            }
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-YouTubeProbe"))){
                NavigationStack {YouTubeAccountView()}
            }
            #endif
            .onChange(of:phase){_,new in if new == .active && login==nil {refresh()}}
            .refreshable{await validate(force:true)}
        }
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
    func sync(_ site:Site){
        Task {
            await WebSessions.shared.accept(site)
            if login==site {login=nil}
            refresh()
        }
    }
    func clear(_ site:Site){
        if site == .red {RedPage.invalidate()}
        Task{await WebSessions.shared.signOut(site);refresh()}
    }
}
struct Browser:View {
    let site:Site
    let done:()->Void
    @Environment(\.dismiss) var dismiss
    @State var address=""
    var body:some View {
        NavigationStack {
            Web(site:site,host:$address).navigationTitle(address).navigationBarTitleDisplayMode(.inline)
                .toolbar{
                    ToolbarItem(placement:.cancellationAction){Button("取消"){dismiss()}}
                    ToolbarItem(placement:.confirmationAction){Button("完成",action:done)}
                }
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
            v.navigationDelegate=context.coordinator
            v.allowsBackForwardNavigationGestures=true
            let links:[Site:String]=[.bili:"https://passport.bilibili.com/h5-app/passport/login",.weibo:"https://passport.weibo.cn/signin/login",.douyin:"https://www.douyin.com/"]
            if site == .douyin {v.customUserAgent=Resolver.desktop}
            if let u=links[site]?.address {v.load(URLRequest(url:u))}
            return v
        }
        func updateUIView(_ v:WKWebView,context:Context){}
    }
}
