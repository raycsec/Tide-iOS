import SwiftUI
import WebKit

/// The document can change as the user scrolls. Read media addresses from an
/// isolated content world, never page storage, input elements, or request bodies.
enum RenderedMedia {
    struct Item:Decodable,Sendable {
        var url:String
        var kind:String
        var group:String?
        // Distinguish two elements whose first source is the same invalid placeholder.
        var element: Int?
        var type:String?
        var poster:String?
        var alternatives:[String]?
        var caption: String?
        var captionLimited: Bool?
        var captionDocument: String?
    }
    static let script = #"""
    (() => {
      const out=[], visited=new Set(), batches=[];
      // Each view has its own isolated content world. Repeated passes only
      // return new addresses to Swift, even when all previous nodes remain.
      const seen=(globalThis.__tideSeen ||= new Set());
      const styled=(globalThis.__tideStyles ||= new WeakMap());
      let size=0, nodes=0, styles=0;
      const budget=(globalThis.__tideBudget ||= {bytes:0, clipped:false});
      const cap=16384, maxBytes=4194304;
      function exhausted() {return seen.size>=cap || budget.bytes>=maxBytes}
      function push(row) {
        if (row.length>196608 || row.length+budget.bytes>maxBytes) {budget.clipped=true;return}
        if (size+row.length>196608) flush();
        out.push(row); size+=row.length; budget.bytes+=row.length;
      }
      function flush() {
        if (!out.length) return;
        batches.push("["+out.join(",")+"]"); out.length=0; size=0
      }
      function address(value,base) {
        if (!value || typeof value!=='string' || value.length>8192 || value.startsWith('#')) return '';
        try { const u=new URL(value,base); if (!['http:','https:'].includes(u.protocol) || u.username || u.password) return ''; u.hash='';return u.href.length<=8192 ? u.href : '' } catch {return ''}
      }
      function emit(value,kind,doc,extra={}) {
        if (exhausted()) {budget.clipped=true;return}
        const url=address(value,doc.baseURI);
        if (!url || seen.has(url)) return;
        if (kind==='auto' && !/\.(?:apng|png|jpe?g|gif|bmp|avif|webp|heic|heif|svg|jxl|tiff?|m3u8|mpd|mp4|mov|webm|m4v|mkv|avi|ogv|3gp)(?:[?#]|$)/i.test(url)) return;
        seen.add(url);
        push(JSON.stringify({url,kind,...extra}));
      }
      // Choose one primary document only. A feed, iframe or second story
      // cannot provide the continuation of the selected article.
      let article=null, ambiguous=false;
      function readCaption(root) {
        const parts=[], lines=document.createTreeWalker(root,NodeFilter.SHOW_ELEMENT);
        let count=0, clipped=false;
        for (let i=0; i<2048; ++i) {
          const line=lines.nextNode();
          if (!line) break;
          if (i===2047) {
            if (line.firstElementChild) clipped=true;
            for (let node=line; node && node!==root && !clipped; node=node.parentElement) {
              if (node.nextElementSibling) clipped=true;
            }
          }
          if (!['p','blockquote','h2','h3'].includes(line.localName) ||
              line.closest('form,nav,aside,button,footer,[hidden],[aria-hidden="true"],[contenteditable]') ||
              line.parentElement?.closest('blockquote,p,h2,h3')) continue;
          const raw=line.innerText || '', sep=parts.length?1:0, room=49152-count-sep;
          if (!raw) continue;
          if (room<=0) {clipped=true;break}
          const text=raw.slice(0,room).replace(/[\uD800-\uDBFF]$/,'').replace(/[\uD800-\uDFFF]/gu,'\uFFFD').trim();
          if (text) {parts.push(text);count+=text.length+sep}
          if (raw.length>room) {clipped=true;break}
        }
        if (parts.length) {
          seen.add('caption');
          const captionDocument=(document.URL||'').slice(0,8193);
          push(JSON.stringify({kind:'caption',url:'caption',captionDocument,captionLimited:clipped,caption:parts.join('\n')}));
        } else if (clipped) budget.clipped=true;
      }
      function visit(root,doc,depth) {
        if (!root || depth>7 || visited.has(root) || visited.size>=64) return;
        visited.add(root);
        const w=doc.defaultView;
        const cursor=doc.createTreeWalker(root,NodeFilter.SHOW_ELEMENT);
        let el;
        while ((el=cursor.nextNode())) {
          if (++nodes>32768 || exhausted()) {budget.clipped=true;return}
          const tag=el.localName, attr=k=>el.getAttribute(k);
          if (root===document && !seen.has('caption') &&
              (tag==='article' || attr('itemprop')==='articleBody')) {
            if (!article) article=el;
            else if (tag!=='article' && article.localName==='article' && article.contains(el)) article=el;
            else ambiguous=true;
          }
          if (tag==='img') {
            let list=[], scans=0;
            for (const node of el.parentElement?.localName==='picture' ? el.parentElement.children:[el]) {
              if (++scans>64 || list.length>=128) break;
              const set=(node.getAttribute('srcset') || node.getAttribute('data-srcset') || '').slice(0,65536);
              for (const m of set.matchAll(/(?:^|,\s*)([^\s,]+)(?:\s+([\d.]+)[wx])?/g)) {
                if (list.length>=128) break;
                list.push([address(m[1],doc.baseURI),Number(m[2]||0)])
              }
            }
            list.sort((a,b)=>b[1]-a[1]);
            const links=[attr('data-orig-file'),attr('data-full-url'),attr('data-original'),attr('data-src'),attr('data-lazy-src'),...list.map(x=>x[0]),attr('data-large-file'),attr('data-medium-file'),el.currentSrc,attr('src')].map(x=>address(x,doc.baseURI)).filter(Boolean);
            if (links.length) {
              let total=0;
              const alternatives=Array.from(new Set(links)).filter(u=>(total+=u.length)<=98304);
              emit(links[0],'image',doc,{alternatives})
            }
          }
          if (tag==='video') {
            const poster=address(el.poster,doc.baseURI);
            if (poster) emit(poster,'image',doc);
            const src=new Map();
            function add(value,type) {
              const u=address(value,doc.baseURI);
              if (u && !src.has(u)) src.set(u,(type || '').slice(0,128))
            }
            add(attr('src') || attr('data-src'),attr('type'));
            for (let i=0; i<Math.min(el.children.length,128); ++i) {
              const node=el.children[i];
              if (node.localName==='source') add(node.getAttribute('src') || node.getAttribute('data-src'),node.type)
            }
            add(el.currentSrc);
            const group=src.keys().next().value;
            const element=globalThis.__tideVideoElement=(globalThis.__tideVideoElement || 0)+1;
            for (const [u,type] of src) emit(u,'video',doc,{poster,group,element,type});
          }
          if (['a','area','image','use'].includes(tag)) {
            const type=(attr('type') || '').slice(0,128).toLowerCase();
            const kind=type.startsWith('image/') ? 'image' : /^(video\/|application\/(vnd\.apple\.mpegurl|x-mpegurl|dash\+xml))/.test(type) ? 'video' : 'auto';
            emit(attr('href')||attr('xlink:href'),kind,doc,{type});
          }
          for (const key of ['data-mfp-src','data-full','data-large','data-zoom-image','data-video','data-hls','data-bg','data-src','data-original']) {
            if (el.hasAttribute(key)) emit(attr(key),'auto',doc)
          }
          if (w && styles<4096 && !['script','style','link','meta','head','source'].includes(tag)) {
            const stamp=(attr('class') || '').slice(0,256)+'|'+(attr('style') || '').slice(0,512);
            if (styled.get(el)!==stamp) {
              styled.set(el,stamp); styles+=1;
              for (const pseudo of [null,'::before','::after']) {
              const cs=w.getComputedStyle(el,pseudo);
              if (!cs) continue;
              const data=(cs.backgroundImage+' '+cs.content+' '+(cs.maskImage || '')).slice(0,32768);
              for (const m of data.matchAll(/url\(["']?([^"')]+)["']?\)/gi)) emit(m[1],'image',doc);
              }
            }
          }
          if (el.shadowRoot) visit(el.shadowRoot,doc,depth+1);
          if (tag==='iframe') {try {if(el.contentDocument) visit(el.contentDocument,el.contentDocument,depth+1)}catch{}}
        }
        if (root===doc) {
          for (const res of (w?.performance?.getEntriesByType('resource') || []).slice(-4096)) {
            if (/\.(?:png|jpe?g|gif|avif|webp|heic|m3u8|mpd|mp4|mov|webm|m4v)(?:[?#]|$)/i.test(res.name))
              emit(res.name,'auto',doc)
          }
        }
      }
      visit(document,document,0);
      if (article && !ambiguous && nodes<=32768 && !exhausted()) readCaption(article);
      if (budget.clipped && !seen.has('limit')) {
        seen.add('limit');
        out.push(JSON.stringify({kind:'limit',url:'limit'}));
      }
      flush();
      globalThis.__tidePages=batches.reverse();
      return globalThis.__tidePages.pop() || ""
    })()
    """#
    // Only metadata excerpts or explicitly truncated captions are candidates.
    // Complete source text and short or title-only matches are authoritative.
    private static func continuation(_ item: Item, of catalog: WebCatalog) -> PageText.Body? {
        let prior = catalog.post
        guard let raw = item.caption, !raw.isEmpty, item.captionDocument == prior.source.absoluteString else { return nil }
        let body = PageText.Body(raw, limited: item.captionLimited == true)
        guard !prior.text.isEmpty else { return body }
        guard prior.site == .web, prior.captionLimited == true || catalog.info.captionIsExcerpt else { return nil }
        func normalized(_ value: String) -> String {
            var out = "", space = false
            out.reserveCapacity(value.utf8.count)
            for scalar in value.unicodeScalars {
                if scalar.properties.isWhitespace { space = !out.isEmpty; continue }
                if space { out.append(" "); space = false }
                out.unicodeScalars.append(scalar)
            }
            return out
        }
        var prefix = normalized(prior.text)
        if catalog.info.captionIsExcerpt {
            if prefix.hasSuffix("…") { prefix.removeLast() }
            else if prefix.hasSuffix("...") { prefix.removeLast(3) }
            prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let title = prior.generatedTitle == true ? "" : normalized(prior.title)
        let evidence = prefix.dropFirst(!title.isEmpty && prefix.hasPrefix(title) ? title.count : 0)
        guard evidence.unicodeScalars.lazy.filter({ CharacterSet.alphanumerics.contains($0) }).prefix(12).count == 12 else { return nil }
        let next = normalized(body.text)
        guard next.hasPrefix(prefix),
              next.dropFirst(prefix.count).unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return body
    }

    static func merge(_ items:[Item],into post:Post)async throws->Post {
        var c=WebCatalog(post,scope:.dynamic)
        c.info.dynamic=true
        var groups = [Int: String]()
        for item in items.prefix(WebLimits.media + 2) {
            try Task.checkCancellation()
            if item.kind == "limit" { c.info.omitted += 1; continue }
            if item.kind == "caption" {
                if let body = continuation(item, of: c) {
                    c.post.replaceCaption(body)
                    c.info.captionIsExcerpt = false
                }
                continue
            }
            guard let url=WebLink.target(item.url,at:post.source) else{continue}
            switch item.kind {
            case "image":
                let choices=(item.alternatives ?? []).prefix(WebLimits.alternatives).compactMap{WebLink.target($0,at:post.source)}
                c.image([url]+choices,origin:.dynamic)
            case "video":
                let accepted = WebLink.target(item.group,at:post.source).flatMap { c.videoGroup(for: $0) }
                let group = item.element.flatMap { groups[$0] } ?? accepted
                let poster=WebLink.target(item.poster,at:post.source)
                c.video(url,origin:.dynamic,group:group,poster:poster,type:item.type ?? "")
                if let element = item.element, let id = c.videoGroup(for: url) { groups[element] = id }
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
        var bytes = 0
        for _ in 0..<48 {
            try Task.checkCancellation()
            guard let value=try await evaluate(request) as? String else{throw Problem("扫描失败，请等网页加载后重试。")}
            if value.isEmpty {return result}
            bytes += value.utf8.count
            guard bytes <= WebLimits.addressBudget, result.count < WebLimits.media + 2 else {
                result.append(.init(url: "limit", kind: "limit"))
                return result
            }
            let chunk=try await Task.detached(priority:.userInitiated){
                try JSONDecoder().decode([RenderedMedia.Item].self,from:Data(value.utf8))
            }.value
            result += chunk.prefix(WebLimits.media + 2 - result.count)
            request="globalThis.__tidePages?.pop() || ''"
        }
        result.append(.init(url: "limit", kind: "limit"))
        return result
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
        // A quiet page normally finishes in a few passes. Cap infinite feeds.
        let stop = ContinuousClock.now.advanced(by: .seconds(45))
        while step < 128 && ContinuousClock.now < stop && seen.count < WebLimits.media {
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
                if quiet>=4 || seen.contains("limit") {break}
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
                let stop = ContinuousClock.now.advanced(by: .seconds(90))
                while n < 200 && ContinuousClock.now < stop && seen.count < WebLimits.media {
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
                    if !scroll || atEnd || seen.contains("limit") {break}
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
