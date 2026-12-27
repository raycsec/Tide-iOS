import Combine
import SafariServices
import SwiftUI
import WebKit

/// YouTube content stays inside the app. Authentication uses a separate
/// system browser session. Neither page receives the app's OAuth credentials.
@MainActor private final class YouTubeWebSession:NSObject,ObservableObject,WKNavigationDelegate {
    let web:WKWebView
    let page:YouTubePage
    @Published var showingAccount=false
    @Published var problem=""
    @Published private(set) var needsAccount=false
    @Published private(set) var loading=true
    @Published private(set) var canGoBack=false
    @Published private(set) var canGoForward=false
    private var subscriptions=Set<AnyCancellable>()
    private var started=false

    init(_ page:YouTubePage){
        self.page=page
        let configuration=WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback=true
        configuration.websiteDataStore = .default()
        web=WKWebView(frame:.zero,configuration:configuration)
        super.init()
        web.navigationDelegate=self
        web.allowsBackForwardNavigationGestures=true
        web.publisher(for:\.isLoading).receive(on:RunLoop.main)
            .sink{[weak self] in self?.loading=$0}.store(in:&subscriptions)
        web.publisher(for:\.canGoBack).receive(on:RunLoop.main)
            .sink{[weak self] in self?.canGoBack=$0}.store(in:&subscriptions)
        web.publisher(for:\.canGoForward).receive(on:RunLoop.main)
            .sink{[weak self] in self?.canGoForward=$0}.store(in:&subscriptions)
    }
    func start(){
        guard !started else{return}
        started=true
        web.load(URLRequest(url:page.address))
    }
    func reload(){
        problem=""
        needsAccount=false
        if web.url != nil && YouTubeNavigation.destination(web.url) == .website {web.reload()}
        else {web.load(URLRequest(url:page.address))}
    }
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
        if action.targetFrame?.isMainFrame==false {
            let url=action.request.url
            let safe=url?.scheme=="https" && YouTubeNavigation.destination(url) != .account
            decisionHandler(safe || url?.absoluteString=="about:blank" ? .allow:.cancel)
            return
        }
        switch YouTubeNavigation.destination(action.request.url) {
        case .website:
            needsAccount=false
            problem=""
            if action.targetFrame==nil {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated && action.request.httpMethod=="GET" {
                    webView.load(action.request)
                }
            }else{decisionHandler(.allow)}
        case .account:
            decisionHandler(.cancel)
            needsAccount=true
            if action.navigationType == .linkActivated && action.sourceFrame.isMainFrame {
                showingAccount=true
            }
        case .reject:
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated {problem=tr("仅在此浏览 YouTube 页面。")}
        }
    }
    private func failed(_ error:Error) {
        let ns=error as NSError
        if needsAccount || (ns.domain==NSURLErrorDomain && ns.code==NSURLErrorCancelled)
            || (ns.domain=="WebKitErrorDomain" && ns.code==102) {return}
        problem=tr("网页加载失败")
        report("network unavailable")
    }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){failed(error)}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){failed(error)}
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView){problem=tr("网页加载失败")}
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
        if YouTubeNavigation.destination(webView.url) == .website {report("loaded")}
    }
    private func report(_ value:String){
        #if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.arguments.contains("-YouTubeProbe") else{return}
        try? ("YouTube WKWebView: "+value+"\n").write(
            to:URL.documentsDirectory.appendingPathComponent("youtube.txt"),atomically:true,encoding:.utf8)
        #endif
    }
}

private struct YouTubeWebsite:UIViewRepresentable {
    let session:YouTubeWebSession
    func makeUIView(context:Context)->WKWebView {
        WebCacheReclaimer.opened(session.web)
        session.start()
        return session.web
    }
    func updateUIView(_ uiView:WKWebView,context:Context){}
    static func dismantleUIView(_ uiView:WKWebView,coordinator:()){
        uiView.stopLoading()
        WebCacheReclaimer.closed(uiView)
    }
}

private struct WebAccountSheet:UIViewControllerRepresentable {
    let page:YouTubePage
    @Binding var presented:Bool
    final class Coordinator:NSObject,SFSafariViewControllerDelegate {
        let presented:Binding<Bool>
        init(_ binding:Binding<Bool>){presented=binding}
        func safariViewControllerDidFinish(_ controller:SFSafariViewController){presented.wrappedValue=false}
    }
    func makeCoordinator()->Coordinator {Coordinator($presented)}
    func makeUIViewController(context:Context)->SFSafariViewController {
        let controller=SFSafariViewController(url:page.accountAddress)
        controller.dismissButtonStyle = .done
        controller.delegate=context.coordinator
        return controller
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context){}
}

struct YouTubeBrowser:View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session:YouTubeWebSession
    init(page:YouTubePage){_session=StateObject(wrappedValue:YouTubeWebSession(page))}
    var body:some View {
        NavigationStack {
            YouTubeWebsite(session:session)
                .overlay(alignment:.top){if session.loading {ProgressView().padding(10).background(.regularMaterial,in:Capsule()).padding(6)}}
                .safeAreaInset(edge:.top,spacing:0) {
                    if session.needsAccount {
                        HStack {
                            Text("Google 登录使用系统浏览器。").font(.footnote)
                            Spacer()
                            Button("打开账号"){session.showingAccount=true}
                        }.padding().background(.regularMaterial)
                    }else if !session.problem.isEmpty {
                        HStack {
                            Text(session.problem).font(.footnote)
                            Spacer()
                            Button("重试"){session.reload()}
                        }.padding().background(.regularMaterial)
                    }
                }
                .navigationTitle(session.page.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.topBarLeading){
                        Button("YouTube 账号",systemImage:"person.crop.circle"){session.showingAccount=true}
                    }
                    ToolbarItem(placement:.confirmationAction){Button("完成"){dismiss()}}
                    ToolbarItemGroup(placement:.bottomBar){
                        Button("后退",systemImage:"chevron.backward"){session.web.goBack()}.disabled(!session.canGoBack)
                        Spacer()
                        Button("前进",systemImage:"chevron.forward"){session.web.goForward()}.disabled(!session.canGoForward)
                        Spacer()
                        Button("重新加载",systemImage:"arrow.clockwise"){session.reload()}
                    }
                }
        }
        .sheet(isPresented:$session.showingAccount) {
            WebAccountSheet(page:session.page,presented:$session.showingAccount).ignoresSafeArea()
        }
    }
}
