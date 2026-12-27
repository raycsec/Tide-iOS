import SwiftUI
import WebKit
import Combine

/// Use the official website's own sign-in UI and website data store. The page
/// check returns one status only. It never reads form fields or returns an ID.
@MainActor final class RedPage:NSObject,ObservableObject,WKNavigationDelegate {
    let view:WKWebView
    @Published private(set) var status:AccountState = .checking
    @Published private(set) var host=RedSite.entry.host ?? ""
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
        var request=URLRequest(url:RedSite.entry,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:12)
        if RedSite.entry==RedSite.domestic {request.setValue("zh-CN,zh;q=0.9",forHTTPHeaderField:"Accept-Language")}
        view.load(request)
    }
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void){
        guard let u=action.request.url else{decisionHandler(.cancel);return}
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(["https","about","data","blob"].contains(u.scheme ?? "") ? .allow:.cancel)
            return
        }
        guard RedSite.permits(u) else {
            if u.scheme=="https" {failure = .foreignHost}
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
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView){
        DiagnosticLog.record(.operationError,fields:["operation":"account.webview.terminated","platform":Site.red.rawValue])
        failure = .networkError
    }
    private func failed(_ error:Error){
        let e=error as NSError
        if e.domain==NSURLErrorDomain && e.code==NSURLErrorCancelled {return}
        // Authentication diagnostics deliberately omit navigation data,
        // userInfo, the website's error description and all response fields.
        DiagnosticLog.record(.transportError,code:e.code,fields:["stage":"account.navigation",
            "platform":Site.red.rawValue,"error.domain":TracePrivacy.text(e.domain),"error.code":String(e.code)])
        if failure==nil {failure = .networkError}
    }
    // Restrict DOM signals to account navigation. A feed author's profile or
    // the guest identity issued on first visit must never count as sign-in.
    static let script = #"""
    (() => {
        if (!['https://www.xiaohongshu.com','https://xiaohongshu.com','https://www.rednote.com','https://rednote.com'].includes(location.origin)) return 'unknown';
        const visible = el => !!el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
        const shown = selector => Array.from(document.querySelectorAll(selector)).some(visible);
        if (/\/(captcha|website-login\/verify|security\/verify)(\/|$)/.test(location.pathname) ||
            shown('#captchaBox, .captcha-container, .verify-container, iframe[src*="/captcha/"]')) return 'challenge';
        if (shown('.login-container, .login-modal, .login-box, .login-mask, [role="dialog"] .login-form')) return 'guest';
        const mine = Array.from(document.querySelectorAll('.side-bar a[href*="/user/profile/"], nav a[href*="/user/profile/"], header .user a[href*="/user/profile/"]')).some(a => {
            if (!visible(a) || a.origin !== location.origin || !/^\/user\/profile\/[a-z0-9_-]{6,}\/?$/i.test(a.pathname)) return false;
            return !!a.querySelector('img, .avatar') || /^(我|我的|个人中心|個人中心|Me|Profile)$/i.test(a.textContent.trim());
        });
        const read = v => v?.__v_isRef === true ? (v.value ?? v._value) : v;
        const user = read(window.__INITIAL_STATE__?.user);
        const info = read(user?.userInfo);
        const loggedIn = read(user?.loggedIn);
        const guest = read(info?.guest);
        const identified = [info?.userId,info?.user_id,info?.redId].map(read).some(v =>
            (typeof v === 'string' || typeof v === 'number') && !/^(0|null|undefined)?$/i.test(String(v).trim()));
        if (Array.from(document.querySelectorAll('.side-bar button, header button, .side-bar .login-btn')).some(b =>
            visible(b) && /^(登录|登入|登錄|Log in|Sign in)$/i.test(b.textContent.trim()))) return 'guest';
        if (guest === true && !mine) return 'guest';
        if (mine || shown('.side-bar .user.side-bar-component img, .side-bar .user.side-bar-component .avatar')) return 'member';
        if (loggedIn === true && identified && guest !== true) return 'member';
        return loggedIn === false || guest === true ? 'guest' : 'unknown';
    })()
    """#
    private func sample()async->AccountState {
        if let failure {return failure}
        guard committed,let url=view.url else{return .checking}
        guard RedSite.accepts(url) else{return .challenge}
        let revision=navigationID
        let signal=try? await view.evaluateJavaScript(Self.script)
        guard revision==navigationID,view.url==url else{return .checking}
        return RedSite.result(signal as? String ?? "",at:url)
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
                guard let url=view.url,RedSite.accepts(url) else{return false}
                let synced=await WebSessions.shared.acceptRed(at:url)
                if (synced == .signedIn || synced == .webOnly),await sample() == .signedIn,
                   revision==navigationID,view.url==url,!Task.isCancelled {
                    WebSessions.shared.confirmRed(at:url)
                    status=synced;Self.verified = synced == .signedIn ? .now:nil;return true
                }
                if !Task.isCancelled {WebSessions.shared.pause(.red);status = .syncPending}
                return false
            }
            if now == .challenge || now == .networkError || now == .foreignHost {status=now;return false}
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
           await sessions.redSynced(at:RedSite.entry){return .signedIn}
        let page=RedPage()
        WebCacheReclaimer.opened(page.view)
        page.start()
        defer {
            page.view.stopLoading()
            WebCacheReclaimer.closed(page.view)
        }
        var guests=0
        for _ in 0..<24 {
            guard !Task.isCancelled,sessions.mayValidate(.red) else{return .offline}
            try? await Task.sleep(for:.milliseconds(350))
            let value=await page.sample()
            guard !Task.isCancelled,sessions.mayValidate(.red) else{return .offline}
            switch value {
            case .signedIn:
                guard let url=page.view.url,RedSite.accepts(url),sessions.mayValidate(.red) else{return .confirmWeb}
                RedSite.record(url)
                await sessions.synchronize(.red)
                guard await sessions.redSynced(at:url) else{return .webOnly}
                verified = .now
                return .signedIn
            case .guest:
                guests = page.view.isLoading ? 0 : guests+1
                if guests>=5 {invalidate();return .guest}
            case .foreignHost,.networkError,.challenge:invalidate();return value
            default:guests=0
            }
        }
        invalidate()
        if guests>0 {return .guest}
        return page.committed ? .confirmWeb:.networkError
    }
}

private struct RedWebView:UIViewRepresentable {
    let page:RedPage
    func makeUIView(context:Context)->WKWebView {
        WebCacheReclaimer.opened(page.view)
        return page.view
    }
    func updateUIView(_ view:WKWebView,context:Context){}
    static func dismantleUIView(_ view:WKWebView,coordinator:()){
        view.stopLoading()
        WebCacheReclaimer.closed(view)
    }
}

struct RedLoginView:View {
    @StateObject private var page=RedPage()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var confirmation:Task<Void,Never>?
    let completed:(AccountState)->Void
    var body:some View {
        NavigationStack {
            VStack(spacing:0){
                HStack(spacing:10){
                    Text(RedSite.label(page.view.url ?? RedSite.entry)).foregroundStyle(.secondary)
                    Spacer()
                    if page.saving || page.status == .checking {ProgressView().controlSize(.small)}
                    Text(page.status.text).foregroundStyle(page.status == .signedIn ? Color.green:Color.primary)
                    Button {page.start()} label:{Image(systemName:"arrow.clockwise")}
                        .accessibilityLabel("重新加载").disabled(page.saving)
                }.font(.subheadline).padding(.horizontal).padding(.vertical,10)
                Divider()
                RedWebView(page:page)
            }
            .navigationTitle(page.host).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction){Button("取消"){dismiss()}.disabled(page.saving)}
                ToolbarItem(placement:.confirmationAction){
                    Button("完成"){
                        confirmation=Task {if await page.confirm(),!Task.isCancelled {completed(page.status)}}
                    }.disabled(page.saving)
                }
            }
        }
        .task(id:phase){if phase == .active {await page.watch()}}
        .interactiveDismissDisabled(page.saving)
        .onDisappear {confirmation?.cancel()}
    }
}
