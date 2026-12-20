import SwiftUI
import WebKit

/// The document can change as the user scrolls. Read media addresses from an
/// isolated content world, never page storage, input elements, or request bodies.
enum RenderedMedia {
    struct Item:Decodable,Sendable {
        var url:String
        var kind:String
        var group:String?
        var type:String?
        var poster:String?
        var alternatives:[String]?
    }
    static let script = #"""
    (() => {
      const out=[], visited=new Set(), batches=[];
      // Each view has its own isolated content world. Repeated passes only
      // return new addresses to Swift, even when all previous nodes remain.
      const seen=(globalThis.__tideSeen ||= new Set());
      const styled=(globalThis.__tideStyles ||= new WeakMap());
      let size=0;
      function flush() {
        if (!out.length) return;
        batches.push("["+out.join(",")+"]"); out.length=0; size=0
      }
      function address(value,base) {
        if (!value || value.startsWith('#') || value.length>8192) return '';
        try { const u=new URL(value,base); if (!['http:','https:'].includes(u.protocol) || u.username || u.password) return ''; u.hash='';return u.href } catch {return ''}
      }
      function emit(value,kind,doc,extra={}) {
        const url=address(value,doc.baseURI);
        if (!url || seen.has(url)) return;
        seen.add(url);
        const row=JSON.stringify({url,kind,...extra});
        if (size+row.length>196608) flush();
        out.push(row); size+=row.length
      }
      function visit(root,doc,depth) {
        if (!root || depth>7 || visited.has(root)) return;
        visited.add(root);
        const w=doc.defaultView;
        for (const el of root.querySelectorAll('*')) {
          const tag=el.localName, attr=k=>el.getAttribute(k);
          if (tag==='img') {
            let list=[];
            for (const node of el.parentElement?.localName==='picture' ? el.parentElement.querySelectorAll('img,source'):[el]) {
              const set=node.getAttribute('srcset') || node.getAttribute('data-srcset') || '';
              for (const m of set.matchAll(/(?:^|,\s*)([^\s,]+)(?:\s+([\d.]+)[wx])?/g)) {
                list.push([address(m[1],doc.baseURI),Number(m[2]||0)])
              }
            }
            list.sort((a,b)=>b[1]-a[1]);
            const links=[attr('data-original'),attr('data-src'),attr('data-lazy-src'),...list.map(x=>x[0]),el.currentSrc,attr('src')].map(x=>address(x,doc.baseURI)).filter(Boolean);
            if (links.length) emit(links[0],'image',doc,{alternatives:Array.from(new Set(links))})
          }
          if (tag==='video') {
            const poster=address(el.poster,doc.baseURI);
            if (poster) emit(poster,'image',doc);
            const src=[attr('src'),...Array.from(el.querySelectorAll('source'),s=>s.getAttribute('src')),el.currentSrc].map(v=>address(v,doc.baseURI)).filter(Boolean);
            for (const u of src) {
              const type=Array.from(el.querySelectorAll('source')).find(s=>s.src===u)?.type;
              emit(u,'video',doc,{poster,group:src[0],type})
            }
          }
          if (['a','area','image','use'].includes(tag)) emit(attr('href')||attr('xlink:href'),'auto',doc);
          for (const key of ['data-mfp-src','data-full','data-large','data-zoom-image','data-video','data-hls','data-bg','data-src','data-original']) {
            if (el.hasAttribute(key)) emit(attr(key),'auto',doc)
          }
          if (w && !['script','style','link','meta','head','source'].includes(tag)) {
            const stamp=(attr('class') || '')+'|'+(attr('style') || '');
            if (styled.get(el)!==stamp) {
              styled.set(el,stamp);
              for (const pseudo of [null,'::before','::after']) {
              const cs=w.getComputedStyle(el,pseudo);
              if (!cs) continue;
              const data=cs.backgroundImage+' '+cs.content+' '+(cs.maskImage || '');
              for (const m of data.matchAll(/url\(["']?([^"')]+)["']?\)/gi)) emit(m[1],'image',doc);
              }
            }
          }
          if (el.shadowRoot) visit(el.shadowRoot,doc,depth+1);
          if (tag==='iframe') {try {if(el.contentDocument) visit(el.contentDocument,el.contentDocument,depth+1)}catch{}}
        }
        if (root===doc) {
          for (const res of (w?.performance?.getEntriesByType('resource') || [])) {
            if (/\.(?:png|jpe?g|gif|avif|webp|heic|m3u8|mpd|mp4|mov|webm|m4v)(?:[?#]|$)/i.test(res.name))
              emit(res.name,'auto',doc)
          }
        }
      }
      visit(document,document,0);
      flush();
      globalThis.__tidePages=batches.reverse();
      return globalThis.__tidePages.pop() || ""
    })()
    """#
    static func merge(_ items:[Item],into post:Post)async throws->Post {
        var c=WebCatalog(post,scope:.dynamic)
        c.info.dynamic=true
        for item in items {
            try Task.checkCancellation()
            guard let url=WebLink.target(item.url,at:post.source) else{continue}
            switch item.kind {
            case "image":
                let choices=(item.alternatives ?? []).compactMap{WebLink.target($0,at:post.source)}
                c.image([url]+choices,origin:.dynamic)
            case "video":
                let group=WebLink.target(item.group,at:post.source)?.absoluteString
                let poster=WebLink.target(item.poster,at:post.source)
                c.video(url,origin:.dynamic,group:group,poster:poster,type:item.type ?? "")
            default:c.reference(url,origin:.dynamic)
            }
        }
        return try await ExpandedWeb.expand(c.result(),skipKnown:post)
    }
}

@MainActor final class RenderedPage:NSObject,ObservableObject,WKNavigationDelegate {
    let view:WKWebView
    let initial:URL
    @Published var busy=true
    @Published var message=""
    @Published var scanning=false
    @Published var step=0
    var worker:Task<Void,Never>?
    init(_ url:URL,automatic:Bool=false) {
        initial=url
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.allowsInlineMediaPlayback=true
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.preferences.javaScriptCanOpenWindowsAutomatically=false
        // A finite viewport lets WebKit evaluate responsive/lazy content even
        // when no view controller is presented. It is never added to a window.
        view=WKWebView(frame:automatic ? CGRect(x:0,y:0,width:390,height:830):.zero,configuration:cfg)
        super.init()
        view.navigationDelegate=self
        if automatic {view.uiDelegate=self}
        view.load(URLRequest(url:url,timeoutInterval:20))
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void){
        guard let u=navigationAction.request.url else{decisionHandler(.cancel);return}
        if u.absoluteString=="about:blank" {decisionHandler(.allow);return}
        guard WebLink.isPublic(u),navigationAction.targetFrame != nil else{decisionHandler(.cancel);return}
        if navigationAction.targetFrame?.isMainFrame == true && !WebLink.sameOrigin(initial,u){
            message=tr("请单独解析其他网站的链接。")
            decisionHandler(.cancel);return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!){busy=true;message=""}
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!){busy=false}
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){failed(error)}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){failed(error)}
    private func failed(_ error:Error){
        busy=false
        if (error as? URLError)?.code != .cancelled {message=tr("页面未加载完成，可重试或扫描当前内容。")}
    }
    // Use the explicit callback overload of evaluateJavaScript(_:in:in:).
    // Omitting its defaulted completion handler discards the result.
    private func evaluate(_ script:String)async throws->Any {
        try await withCheckedThrowingContinuation { reply in
            view.evaluateJavaScript(script,in:nil,in:.defaultClient){result in
                reply.resume(with:result)
            }
        }
    }
    func read()async throws->[RenderedMedia.Item] {
        var result=[RenderedMedia.Item]()
        var request=RenderedMedia.script
        while true {
            try Task.checkCancellation()
            guard let value=try await evaluate(request) as? String else{throw Problem("扫描失败，请等网页加载后重试。")}
            if value.isEmpty {return result}
            let chunk=try await Task.detached(priority:.userInitiated){
                try JSONDecoder().decode([RenderedMedia.Item].self,from:Data(value.utf8))
            }.value
            result+=chunk
            request="globalThis.__tidePages?.pop() || ''"
        }
    }
    /// Headless pass initiated only by an explicit work preview. Never click
    /// links, start playback, or accept a permission on behalf of the user.
    typealias Delivery = @MainActor ([RenderedMedia.Item])async throws->Void
    static func silent(_ url:URL,using loaded:RenderedPage?=nil,deliver:Delivery?=nil) async throws->[RenderedMedia.Item] {
        let page=loaded ?? RenderedPage(url,automatic:true)
        defer {
            page.view.stopLoading()
            page.view.navigationDelegate=nil
            page.view.uiDelegate=nil
        }
        for _ in 0..<120 {
            if !page.busy && page.view.url != nil {break}
            try await Task.sleep(for:.milliseconds(100))
        }
        var found=[RenderedMedia.Item](),seen=Set<String>()
        var quiet=0,step=0
        // Stop on a stable page, not a fixed number of screens or resources.
        // Long/infinite feeds keep yielding new results until the user stops.
        while true {
            try Task.checkCancellation()
            try await Task.sleep(for:.milliseconds(step==0 ? 420:275))
            let script="(() => {const el=document.scrollingElement;if(!el)return true;const y=el.scrollTop;window.scrollBy(0,Math.max(innerHeight*0.88,420));return el.scrollTop===y||el.scrollTop+innerHeight>=el.scrollHeight-2})()"
            guard let bottom=try await page.evaluate(script) as? Bool else{throw Problem("扫描失败，请等网页加载后重试。")}
            if step%4==0 || bottom {
                let sample=try await page.read()
                var extra=[RenderedMedia.Item]()
                for row in sample where seen.insert(row.url).inserted {extra.append(row)}
                if !extra.isEmpty {
                    if let deliver {try await deliver(extra)}
                    else {found+=extra}
                }
                quiet=(extra.isEmpty && bottom && (!page.busy || step>=24)) ? quiet+1:0
                if quiet>=4 {break}
            }
            step+=1
        }
        try Task.checkCancellation()
        return found
    }

    func scan(scroll:Bool,done:@escaping ([RenderedMedia.Item])->Void) {
        guard !scanning else{return}
        scanning=true;step=0;message=""
        worker=Task{
            let page=view.scrollView,original=page.contentOffset
            defer {
                if scroll {page.setContentOffset(original,animated:false)}
                scanning=false;worker=nil
            }
            do {
                var found=[RenderedMedia.Item](),seen=Set<String>()
                if scroll {page.setContentOffset(.zero,animated:false)}
                var n=0
                while true {
                    n+=1
                    try Task.checkCancellation()
                    step=n
                    if scroll {try await Task.sleep(for:.milliseconds(380))}
                    let last=max(0,page.contentSize.height-page.bounds.height)
                    let atEnd=page.contentOffset.y>=last-2
                    if !scroll || n==1 || n%4==0 || atEnd {
                        let items=try await read()
                        for item in items where seen.insert(item.url).inserted {found.append(item)}
                    }
                    if !scroll || atEnd {break}
                    let next=min(last,page.contentOffset.y+max(120,page.bounds.height*0.86))
                    page.setContentOffset(.init(x:0,y:next),animated:false)
                }
                try Task.checkCancellation()
                done(found)
            }catch{
                if !Task.isCancelled {message=tr("扫描失败，请等网页加载后重试。")}
            }
        }
    }
}
extension RenderedPage:WKUIDelegate {
    func webView(_ webView:WKWebView,requestMediaCapturePermissionFor origin:WKSecurityOrigin,
                 initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,
                 decisionHandler:@escaping(WKPermissionDecision)->Void){decisionHandler(.deny)}
    func webView(_ webView:WKWebView,requestDeviceOrientationAndMotionPermissionFor origin:WKSecurityOrigin,
                 initiatedByFrame frame:WKFrameInfo,decisionHandler:@escaping(WKPermissionDecision)->Void){
        decisionHandler(.deny)
    }
}
private struct PageSurface:UIViewRepresentable {
    let model:RenderedPage
    func makeUIView(context:Context)->WKWebView {model.view}
    func updateUIView(_ view:WKWebView,context:Context){}
}

struct WebReader:View {
    @StateObject private var model:RenderedPage
    let completion:([RenderedMedia.Item])->Void
    @Environment(\.dismiss) private var dismiss
    init(url:URL,completion:@escaping([RenderedMedia.Item])->Void){
        _model=StateObject(wrappedValue:RenderedPage(url));self.completion=completion
    }
    var body:some View {
        NavigationStack {
            PageSurface(model:model)
                .navigationTitle(model.initial.host ?? tr("网页"))
                .navigationBarTitleDisplayMode(.inline)
                .overlay(alignment:.top){if model.busy {ProgressView().controlSize(.small).padding(10).background(.thinMaterial,in:.capsule)}}
                .toolbar{
                    ToolbarItem(placement:.cancellationAction){Button("关闭",systemImage:"xmark"){dismiss()}}
                    ToolbarItem(placement:.topBarTrailing){Button("重新加载",systemImage:"arrow.clockwise"){model.view.reload()}.disabled(model.scanning)}
                }
                .safeAreaBar(edge:.bottom){
                    VStack(spacing:8){
                        if !model.message.isEmpty {Text(model.message).font(.footnote).foregroundStyle(.secondary)}
                        if model.scanning {
                            HStack {ProgressView();Text(fmt("正在扫描第 %ld 屏",model.step));Spacer();Button("停止"){model.worker?.cancel()}}
                        }else{
                            HStack {
                                Button {run(true)} label:{Label("滚动扫描",systemImage:"arrow.down.to.line").frame(maxWidth:.infinity)}
                                    .buttonStyle(.glass)
                                Button {run(false)} label:{Label("扫描此页",systemImage:"viewfinder").frame(maxWidth:.infinity)}
                                    .buttonStyle(.glassProminent).tint(.action).foregroundStyle(Color.onAction)
                            }.controlSize(.large)
                        }
                    }.padding(.horizontal,16).padding(.vertical,6)
                }
        }.onDisappear{model.worker?.cancel();model.view.stopLoading()}
    }
    private func run(_ scroll:Bool){
        model.scan(scroll:scroll){items in dismiss();completion(items)}
    }
}
