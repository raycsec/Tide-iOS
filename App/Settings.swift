import SwiftUI
import WebKit

struct Settings:View {
    @Environment(\.openURL) private var openURL
    @AppStorage("theme",store:Space.defaults) var theme=0
    @AppStorage("autoClip",store:Space.defaults) var clip=true
    @AppStorage("liveImport",store:Space.defaults) var liveImport=false
    @AppStorage("activity",store:Space.defaults) var activity=true
    @AppStorage("album",store:Space.defaults) var album=true
    @AppStorage("retries",store:Space.defaults) var retries=2
    @AppStorage("lanes",store:Space.defaults) var lanes=4
    @AppStorage("copy",store:Space.defaults) var copy=false
    @AppStorage("video",store:Space.defaults) var video=0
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
                    NavigationLink {StorageView()} label:{Label("储存空间",systemImage:"internaldrive")}
                }
                Section("常用") {
                    Toggle("剪贴板识别",isOn:$clip)
                    Toggle("保存到相册",isOn:$album)
                    Toggle("实时活动",isOn:$activity)
                    Toggle("自动接收实况下载链接",isOn:$liveImport)
                    Toggle("默认勾选文案",isOn:$copy)
                }
                Section("下载偏好"){
                    LabeledContent("图片",value:tr("保留源文件"))
                    Picker("视频",selection:$video){ForEach([0,4320,2160,1440,1080,720,480],id:\.self){v in Text(v==0 ? tr("最高"):"\(v)p").tag(v)}}
                    Stepper("失败重试 \(retries) 次",value:$retries,in:0...3)
                    Picker("并行下载",selection:$lanes){
                        ForEach([1,2,4,6,8],id:\.self){n in Text(n==1 ? tr("单路"):fmt("%ld 路",n)).tag(n)}
                    }
                    Text("支持分段的大视频会并行下载。实际并发由系统和服务器决定。").font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(AccountCheck.sites,id:\.self){site in
                        Button {login=site} label:{
                            HStack{SiteBadge(site:site);Text(site.label).foregroundStyle(.primary);Spacer();Text((accounts[site] ?? .checking).text).font(.subheadline).foregroundStyle(accounts[site] == .signedIn ? Color.green:accounts[site] == .expired ? Color.orange:Color.secondary);Image(systemName:"chevron.right").font(.caption)}
                        }.contextMenu{Button("清除此平台登录状态",role:.destructive){clear(site)}}
                    }
                } header:{Text("平台账号")}
                Section {
                    Text("登录后点「完成」同步，长按平台可清除登录状态。").font(.footnote).foregroundStyle(.secondary).padding(.vertical,4)
                }
            }.scrollContentBackground(.hidden).background(TideBackground()).navigationTitle("设置")
            .sheet(isPresented:Binding(get:{login != nil},set:{if !$0 {login=nil}})){
                if let s=login {Browser(site:s){sync(s)}}
            }.task(id:checkID){await validate()}
            #if DEBUG && targetEnvironment(simulator)
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-StorageProbe"))){
                NavigationStack {StorageView()}
            }
            #endif
            .onChange(of:phase){_,new in if new == .active && login==nil {refresh()}}
            .refreshable{await validate()}
        }
    }
    func refresh(){checkID+=1}
    func validate() async {
        let pass=checkID
        for site in AccountCheck.sites {accounts[site] = .checking}
        await withTaskGroup(of:(Site,AccountState).self) { group in
            for s in AccountCheck.sites {group.addTask{(s,await AccountCheck.state(s))}}
            for await (s,result) in group where !Task.isCancelled && pass==checkID {accounts[s]=result}
        }
    }
    static func site(_ cookie:HTTPCookie)->Site? {
        let domain=cookie.domain.trimmingCharacters(in:CharacterSet(charactersIn:"."))
        return URL(string:"https://"+domain).map(Site.detect)
    }
    func sync(_ s:Site){
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies{list in
            let storage=HTTPCookieStorage.shared
            for c in storage.cookies ?? [] where Self.site(c)==s {storage.deleteCookie(c)}
            for c in list where Self.site(c)==s {storage.setCookie(c)}
            login=nil;refresh()
        }
    }
    func clear(_ s:Site){
        let stage=WKWebsiteDataStore.default()
        for c in HTTPCookieStorage.shared.cookies ?? [] where Self.site(c)==s {HTTPCookieStorage.shared.deleteCookie(c)}
        stage.fetchDataRecords(ofTypes:WKWebsiteDataStore.allWebsiteDataTypes()){records in
            let remove=records.filter{($0.displayName.isEmpty ? nil:URL(string:"https://"+$0.displayName)).map(Site.detect)==s}
            stage.removeData(ofTypes:WKWebsiteDataStore.allWebsiteDataTypes(),for:remove){}
        }
        refresh()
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
            let links:[Site:String]=[.bili:"https://passport.bilibili.com/h5-app/passport/login",.red:"https://www.xiaohongshu.com/explore",.weibo:"https://passport.weibo.cn/signin/login",.douyin:"https://www.douyin.com/"]
            if site == .red || site == .douyin {v.customUserAgent=Resolver.desktop}
            if let u=links[site]?.address {v.load(URLRequest(url:u))}
            return v
        }
        func updateUIView(_ v:WKWebView,context:Context){}
    }
}
