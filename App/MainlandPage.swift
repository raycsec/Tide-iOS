import SwiftUI
import WebKit
import Combine

/// Use the domestic website's own sign-in UI and website data store. The page
/// check returns one status only. It never reads form fields or returns an ID.
@MainActor final class MainlandPage:NSObject,ObservableObject,WKNavigationDelegate {
    let view:WKWebView
    @Published private(set) var status:AccountState = .checking
    @Published private(set) var host=MainlandSite.entry.host ?? ""
    @Published private(set) var saving=false
    private var committed=false
    private var navigationID=0
    private var failure:AccountState?
    private static var verified:ContinuousClock.Instant?
    static func invalidate(){verified=nil}
    override init(){
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.mediaTypesRequiringUserActionForPlayback = .all
        view=WKWebView(frame:CGRect(x:0,y:0,width:960,height:720),configuration:config)
        super.init()
        view.navigationDelegate=self
        view.allowsBackForwardNavigationGestures=true
    }
    func start(){
        navigationID+=1
        failure=nil;committed=false;status = .checking
        var request=URLRequest(url:MainlandSite.entry,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        request.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")
        view.load(request)
    }
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void){
        guard let u=action.request.url else{decisionHandler(.cancel);return}
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(["https","about","data","blob"].contains(u.scheme ?? "") ? .allow:.cancel)
            return
        }
        let h=u.host?.lowercased() ?? ""
        guard u.scheme=="https",u.user==nil,u.password==nil,u.port==nil || u.port==443,
              h=="xiaohongshu.com" || h.hasSuffix(".xiaohongshu.com") else{
            if h=="rednote.com" || h.hasSuffix(".rednote.com"){failure = .mainlandOnly}
            decisionHandler(.cancel);return
        }
        if action.targetFrame==nil {decisionHandler(.cancel);webView.load(action.request);return}
        decisionHandler(.allow)
    }
    func webView(_ webView:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!){
        navigationID+=1;committed=false;failure=nil;status = .checking
    }
    func webView(_ webView:WKWebView,didCommit navigation:WKNavigation!){
        committed=true;host=webView.url?.host ?? ""
    }
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){failed(error)}
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){failed(error)}
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView){failure = .networkError}
    private func failed(_ error:Error){
        let e=error as NSError
        if e.domain==NSURLErrorDomain && e.code==NSURLErrorCancelled {return}
        if failure==nil {failure = .networkError}
    }
    // Restrict DOM signals to account navigation. A feed author's profile or
    // the guest identity issued on first visit must never count as sign-in.
    static let script = #"""
    (() => {
        if (!['https://www.xiaohongshu.com','https://xiaohongshu.com'].includes(location.origin)) return 'unknown';
        const visible = el => !!el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
        const shown = selector => Array.from(document.querySelectorAll(selector)).some(visible);
        if (/\/(captcha|website-login\/verify|security\/verify)(\/|$)/.test(location.pathname) ||
            shown('#captchaBox, .captcha-container, .verify-container, iframe[src*="/captcha/"]')) return 'challenge';
        if (shown('.login-container, .login-modal, .login-box, .login-mask, [role="dialog"] .login-form')) return 'guest';
        const mine = Array.from(document.querySelectorAll('.side-bar a[href*="/user/profile/"], nav a[href*="/user/profile/"], header .user a[href*="/user/profile/"]')).some(a => {
            if (!visible(a) || a.origin !== location.origin || !/^\/user\/profile\/[a-z0-9_-]{6,}\/?$/i.test(a.pathname)) return false;
            return !!a.querySelector('img, .avatar') || /^(我|我的|个人中心|個人中心|Me|Profile)$/i.test(a.textContent.trim());
        });
        const user = window.__INITIAL_STATE__?.user;
        const info = user?.userInfo;
        const identified = [info?.userId,info?.user_id,info?.redId].some(v =>
            (typeof v === 'string' || typeof v === 'number') && !/^(0|null|undefined)?$/i.test(String(v).trim()));
        if (Array.from(document.querySelectorAll('.side-bar button, header button, .side-bar .login-btn')).some(b =>
            visible(b) && /^(登录|登入|登錄|Log in|Sign in)$/i.test(b.textContent.trim()))) return 'guest';
        if (mine || shown('.side-bar .user.side-bar-component img, .side-bar .user.side-bar-component .avatar')) return 'member';
        if (user?.loggedIn === true && identified && info?.guest !== true) return 'member';
        return user?.loggedIn === false || info?.guest === true ? 'guest' : 'unknown';
    })()
    """#
    private func sample()async->AccountState {
        if let failure {return failure}
        guard committed,let url=view.url else{return .checking}
        guard MainlandSite.accepts(url) else{return .challenge}
        let revision=navigationID
        let signal=try? await view.evaluateJavaScript(Self.script)
        guard revision==navigationID,view.url==url else{return .checking}
        return MainlandSite.result(signal as? String ?? "",at:url)
    }
    func watch()async{
        if view.url==nil {start()}
        while !Task.isCancelled {
            if !saving {
                let result=await sample()
                if !saving && !Task.isCancelled && status != result &&
                    !(status == .syncPending && result == .signedIn) {status=result}
            }
            try? await Task.sleep(for:.milliseconds(750))
        }
    }
    func confirm()async->Bool {
        guard !saving else{return false}
        saving=true
        defer {saving=false}
        status = .checking
        for _ in 0..<5 {
            let now=await sample()
            guard !Task.isCancelled else{return false}
            if now == .signedIn {
                let revision=navigationID
                let synced=await WebSessions.shared.accept(.red)
                if synced && revision==navigationID && !Task.isCancelled {
                    status = .signedIn;Self.verified = .now;return true
                }
                if !Task.isCancelled {WebSessions.shared.pause(.red);status = .syncPending}
                return false
            }
            if now == .challenge || now == .networkError || now == .mainlandOnly {status=now;return false}
            status=now
            try? await Task.sleep(for:.milliseconds(350))
        }
        if status == .checking {status = .confirmWeb}
        return false
    }
    /// Recheck using the same WebKit origin, without the cross-host JSON call.
    static func check(force:Bool) async ->AccountState {
        let sessions=WebSessions.shared
        guard sessions.mayValidate(.red) else{return .offline}
        if !force,let verified,verified.duration(to:.now) < Duration.seconds(45),
           await sessions.mainlandSynced(){return .signedIn}
        let page=MainlandPage()
        page.start()
        defer {page.view.stopLoading()}
        var guests=0
        for _ in 0..<24 {
            guard !Task.isCancelled,sessions.mayValidate(.red) else{return .offline}
            try? await Task.sleep(for:.milliseconds(350))
            let value=await page.sample()
            guard !Task.isCancelled,sessions.mayValidate(.red) else{return .offline}
            switch value {
            case .signedIn:
                await sessions.synchronize(.red)
                guard await sessions.mainlandSynced() else{return .syncPending}
                verified = .now
                return .signedIn
            case .guest:
                guests = page.view.isLoading ? 0 : guests+1
                if guests>=5 {invalidate();return .guest}
            case .mainlandOnly,.networkError,.challenge:invalidate();return value
            default:guests=0
            }
        }
        invalidate()
        if guests>0 {return .guest}
        return page.committed ? .confirmWeb:.networkError
    }
}

private struct MainlandWebView:UIViewRepresentable {
    let page:MainlandPage
    func makeUIView(context:Context)->WKWebView {page.view}
    func updateUIView(_ view:WKWebView,context:Context){}
    static func dismantleUIView(_ view:WKWebView,coordinator:()){view.stopLoading()}
}

struct MainlandLoginView:View {
    @StateObject private var page=MainlandPage()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var confirmation:Task<Void,Never>?
    let completed:()->Void
    var body:some View {
        NavigationStack {
            VStack(spacing:0){
                HStack(spacing:10){
                    Text("中国大陆 +86").foregroundStyle(.secondary)
                    Spacer()
                    if page.saving || page.status == .checking {ProgressView().controlSize(.small)}
                    Text(page.status.text).foregroundStyle(page.status == .signedIn ? Color.green:Color.primary)
                    Button {page.start()} label:{Image(systemName:"arrow.clockwise")}
                        .accessibilityLabel("重新加载").disabled(page.saving)
                }.font(.subheadline).padding(.horizontal).padding(.vertical,10)
                Divider()
                MainlandWebView(page:page)
            }
            .navigationTitle(page.host).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction){Button("取消"){dismiss()}.disabled(page.saving)}
                ToolbarItem(placement:.confirmationAction){
                    Button("完成"){
                        confirmation=Task {if await page.confirm(),!Task.isCancelled {completed()}}
                    }.disabled(page.saving)
                }
            }
        }
        .task(id:phase){if phase == .active {await page.watch()}}
        .interactiveDismissDisabled(page.saving)
        .onDisappear {confirmation?.cancel()}
    }
}
