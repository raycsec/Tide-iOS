import Foundation

enum PageText {
    /// Count UTF-8 bytes rather than characters. A single extended grapheme
    /// can contain many thousands of combining scalars.
    static func limit(_ raw: String, bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        if raw.utf8.count <= bytes { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        var prefix = raw.utf8.prefix(bytes)
        while !prefix.isEmpty {
            if let value = String(bytes: prefix, encoding: .utf8) {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            prefix = prefix.dropLast()
        }
        return ""
    }

    private static let entity = try! NSRegularExpression(pattern: #"&(#(?:[xX][\da-fA-F]{1,6}|\d{1,8})|[a-zA-Z]{2,8});"#)
    private static let names = ["amp":"&", "lt":"<", "gt":">", "apos":"'", "quot":"\"", "nbsp":" ",
                                "hellip":"…", "mdash":"—", "ndash":"–", "ldquo":"“", "rdquo":"”",
                                "lsquo":"‘", "rsquo":"’", "copy":"©", "middot":"·"]
    static func entities(_ source: String) -> String {
        guard source.contains("&") else { return source }
        let text = source as NSString
        var result = "", offset = 0
        entity.enumerateMatches(in: source, range: NSRange(location: 0, length: text.length)) { item, _, stop in
            guard let item, !Task.isCancelled else { stop.pointee = true; return }
            let code = text.substring(with: item.range(at: 1)).lowercased()
            var decoded = names[code]
            if code.hasPrefix("#") {
                let hex = code.hasPrefix("#x")
                if let value = UInt32(code.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                   let scalar = Unicode.Scalar(value), value >= 32 || [9,10,13].contains(value) {
                    decoded = String(scalar)
                }
            }
            guard let decoded else { return }
            result += text.substring(with: NSRange(location: offset, length: item.range.location - offset))
            result += decoded
            offset = NSMaxRange(item.range)
        }
        if offset == 0 { return source }
        return result + text.substring(from: offset)
    }

    private static let captionTag = try! NSRegularExpression(pattern: #"<(/?)([a-zA-Z][a-zA-Z0-9:_-]{0,95})\b[^<>]*>"#)
    private static let excluded: Set<String> = ["script","style","nav","aside","form","noscript","footer","button","textarea","template"]
    private static let breaks: Set<String> = ["p","div","br","li","tr","blockquote","h1","h2","h3","h4","h5","h6"]

    struct Body {
        let text: String
        let limited: Bool
        init(_ raw: String, limited: Bool = false) {
            self.limited = limited || raw.utf8.count > WebLimits.captionBytes
            text = PageText.limit(raw, bytes: WebLimits.captionBytes)
        }
    }

    // Only needed once for a large article. Return a scalar-safe UTF-16
    // offset for the HTML scanner, without copying the rest of the page.
    static func articleBoundary(in html: String, from start: Int) -> Int {
        let bytes = html.utf8
        let begin = String.Index(utf16Offset: start, in: html)
        guard var end = bytes.index(begin, offsetBy: 3 * WebLimits.captionBytes,
                                    limitedBy: bytes.endIndex) else { return html.utf16.count }
        while end.samePosition(in: html.utf16) == nil { bytes.formIndex(before: &end) }
        return end.utf16Offset(in: html)
    }

    static func html(_ raw: String) -> String { article(raw).text }

    static func article(_ raw: String, limited: Bool = false) -> Body {
        let source = limit(raw, bytes: 3 * WebLimits.captionBytes)
        var clipped = limited || raw.utf8.count > 3 * WebLimits.captionBytes
        let text = source as NSString
        var content = "", offset = 0, hidden: String?, nested = 0, count = 0
        // One pass, including malformed documents with no closing script.
        captionTag.enumerateMatches(in: source, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let match, count < WebLimits.markupMatches, !Task.isCancelled else {
                clipped = true
                offset = text.length
                stop.pointee = true
                return
            }
            count += 1
            let name = text.substring(with: match.range(at: 2)).lowercased()
            let closing = match.range(at: 1).length > 0
            if let skipped = hidden {
                if name == skipped {
                    nested += closing ? -1 : 1
                    if nested == 0 { hidden = nil }
                }
            } else {
                content += text.substring(with: NSRange(location: offset, length: match.range.location - offset))
                if !closing && excluded.contains(name) { hidden = name; nested = 1 }
                else if breaks.contains(name) { content += "\n" }
            }
            offset = NSMaxRange(match.range)
        }
        if hidden == nil { content += text.substring(from: offset) }
        let lines = entities(content).split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            let line = raw.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }
        return Body(lines.joined(separator: "\n"), limited: clipped)
    }
}

extension Post {
    mutating func replaceCaption(_ value: PageText.Body) {
        text = value.text
        captionLimited = value.limited ? true : nil
    }
}

private struct HTMLTag {
    let name:String
    let closing:Bool
    let attr:[String:String]
    subscript(_ key:String)->String? {attr[key]}
    var width:Int {dimension("width")}
    var height:Int {dimension("height")}
    func dimension(_ name:String)->Int {
        guard let raw=attr[name],!raw.contains("%"),let n=Int(raw.prefix(while:\.isNumber)),n>0,n<=131072 else{return 0}
        return n
    }
    static let tags=try! NSRegularExpression(pattern:#"(?is)<(/?)([a-z][a-z0-9:_-]*)\b((?:[^<>"']++|"[^"]*"|'[^']*')*)>"#)
    static let attributes=try! NSRegularExpression(pattern:#"([:\w.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))"#)
    init(_ match:NSTextCheckingResult,_ body:NSString,_ original:String) {
        closing=match.range(at:1).length>0
        name=body.substring(with:match.range(at:2)).lowercased()
        var fields=[String:String]()
        let attrs=match.range(at:3)
        if !closing,attrs.length>0,attrs.length<524288 {
            Self.attributes.enumerateMatches(in:original,range:attrs){item,_,_ in
                guard let m=item else{return}
                let key=body.substring(with:m.range(at:1)).lowercased()
                guard fields[key]==nil else{return}
                for index in 2...4 where m.range(at:index).location != NSNotFound {
                    fields[key]=body.substring(with:m.range(at:index))
                }
            }
        }
        attr=fields
    }
}

extension WebCatalog {
    private static let literal=try! NSRegularExpression(pattern:#"(?i)["'\x60]([^\s"'\x60<>]{1,4096}\.(?:jpe?g|gif|bmp|avif|webp|heif|heic|png|apng|svg|jxl|tiff?|mp4|m4v|webm|mov|mkv|m3u8|mpd|ogv|avi|3gp)(?:[?#][^"'\x60<>\s]{0,4096})?)["'\x60]"#)
    private static let background=try! NSRegularExpression(pattern:#"(?i)\burl\(\s*["']?([^"')\r\n]{1,8192}?)["']?\s*\)"#)
    private static let cssImport=try! NSRegularExpression(pattern:#"(?i)@import\s+(?:url\(\s*)?["']?([^\s"');]{1,2048})"#)

    private static func strings(_ text:String,matching regex:NSRegularExpression)->[String] {
        var values=[String]()
        regex.enumerateMatches(in:text,range:NSRange(text.startIndex...,in:text)){match,_,stop in
            guard let match,let r=Range(match.range(at:1),in:text) else{return}
            values.append(String(text[r]))
            if Task.isCancelled || values.count >= WebLimits.markupMatches {stop.pointee=true}
        }
        return values
    }
    mutating func css(_ text:String,base:URL,depth:Int) {
        guard !text.isEmpty else{return}
        let css=text.replacingOccurrences(of:#"(?s)/\*.*?\*/"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?is)@font-face\s*\{[^}]*\}"#,with:"",options:.regularExpression)
        for item in Self.strings(css,matching:Self.cssImport) {
            if let u=WebLink.target(item,at:base) {dependency(u,mode:.css,depth:depth+1)}
        }
        for item in Self.strings(css,matching:Self.background) {
            guard let u=WebLink.target(item.trimmingCharacters(in:.whitespaces),at:base) else{continue}
            if WebLink.mediaKind(u) != nil {reference(u,origin:.background)}
            else if WebLink.suffix(u).isEmpty || ["php","ashx"].contains(WebLink.suffix(u)) {
                image([u],origin:.background)
            }
        }
        // CSS image-set() can use quoted strings in place of url().
        if css.localizedCaseInsensitiveContains("image-set(") {
            for raw in Self.strings(css,matching:Self.literal) {
                if let u=WebLink.target(raw,at:base),WebLink.mediaKind(u) == .image {image([u],origin:.background)}
            }
        }
    }
    mutating func script(_ text:String,base:URL) {
        // Literal media URLs only. No execution or reading browser storage.
        guard !text.isEmpty else{return}
        for raw in Self.strings(text,matching:Self.literal)
        where !raw.contains("{") && !raw.contains("}") && !raw.contains("%d") && !raw.contains("*") {
            if let u=WebLink.target(raw,at:base) {reference(u,origin:.script)}
        }
    }
    /// Only traverse content-bearing properties. Publisher logos,
    /// site navigation, related posts and player pages are not media.
    mutating func schema(_ root: Any, at base: URL, depth: Int = 0,
                         hint: Kind? = nil, includeText: Bool = true) {
        guard depth < 12, !Task.isCancelled else { return }
        if let array = root as? [Any] {
            for value in array.prefix(WebLimits.media) {
                schema(value, at: base, depth: depth + 1, hint: hint, includeText: includeText)
            }
            return
        }
        if let text = root as? String, let url = WebLink.target(text, at: base) {
            if hint == .image { image([url], origin: .page) }
            else { reference(url, origin: .page) }
            return
        }
        guard let row = root as? Object else { return }
        let types = (row["@type"] as? [String]) ?? [row.str("@type")]
        let labels = Set(types.prefix(16).map { $0.split(separator: "/").last?.lowercased() ?? "" })
        let article = labels.contains(where: { $0.contains("article") || $0.hasSuffix("posting") ||
            ["blog","review","creativework","recipe","comment","answer","question"].contains($0) }) ||
            row["articleBody"] != nil
        let format = row.firstText("encodingFormat","fileFormat").lowercased()
        let videoType = labels.contains("videoobject") || (labels.contains("mediaobject") && format.hasPrefix("video/"))
        let photoType = labels.contains("imageobject") || (labels.contains("mediaobject") && format.hasPrefix("image/"))
        if includeText && (article || videoType || photoType || labels.contains("webpage")) {
            let name = row.firstText("headline","name","title")
            if !name.isEmpty && (post.title.isEmpty || (article && !structuredTitle)) {
                post.title = PageText.limit(name.cleaned, bytes: 4096)
                structuredTitle = article
            }
            let text = row.firstText("articleBody","text","reviewBody","description")
            if !text.isEmpty && (post.text.isEmpty || (article && !structuredBody)) {
                post.replaceCaption(PageText.article(text))
                let excerpt = row.firstText("articleBody","text","reviewBody").isEmpty
                structuredBody = article && !excerpt
                info.captionIsExcerpt = excerpt
            }
            var author = row.obj("author").str("name")
            if author.isEmpty { author = row.rows("author").first?.str("name") ?? row.str("author") }
            if !author.isEmpty && (post.author.isEmpty || article) { post.author = PageText.limit(author.cleaned, bytes: 1024) }
        }
        guard !row.protectedMedia else { return }
        if photoType || videoType || hint != nil {
            let type: Kind = videoType ? .video : photoType ? .image : hint ?? .image
            let thumbnails = (row["thumbnailUrl"] as? [String]) ?? [row.str("thumbnailUrl")]
            let preview = thumbnails.prefix(WebLimits.alternatives).compactMap { WebLink.target($0, at: base) }
            for url in preview { image([url], origin: .page) }
            // Only contentUrl or a recognizable direct media URL. A
            // VideoObject's regular URL is often just the watch page.
            var group: String?
            func address(_ item: Object) -> URL? {
                if let direct = WebLink.target(item.firstText("contentUrl","contentURL"), at: base) { return direct }
                guard let url = WebLink.target(item.str("url"), at: base),
                      type == .image || WebLink.mediaKind(url) == .video else { return nil }
                return url
            }
            if let url = address(row) {
                if type == .video {
                    video(url, origin: .page, poster: preview.first, meta: row, type: format)
                    group = videoGroup(for: url)
                } else if !format.hasPrefix("video/") && !format.hasPrefix("audio/") {
                    image([url], origin: .page, w: row.num("width"), h: row.num("height"))
                }
            }
            if type == .video, let raw = row["encoding"] ?? row["encodings"] {
                let encodings = raw as? [Any] ?? [raw]
                for entry in encodings.prefix(WebLimits.alternatives) {
                    guard !Task.isCancelled, let variant = entry as? Object, !variant.protectedMedia,
                          let url = address(variant) else { continue }
                    let variantType = variant.firstText("encodingFormat","fileFormat").lowercased()
                    guard variantType.hasPrefix("video/") || WebLink.stream(url, type: variantType) != nil ||
                          (variantType.isEmpty && WebLink.mediaKind(url) == .video) else { continue }
                    video(url, origin: .page, group: group, poster: preview.first, meta: variant, type: variantType)
                    if group == nil { group = videoGroup(for: url) }
                }
            }
        }
        for key in ["@graph","mainEntity","associatedMedia","image","video","primaryImageOfPage","itemListElement","item","hasPart"] {
            guard let value = row[key] else { continue }
            let child: Kind? = key == "video" ? .video : (key == "image" || key == "primaryImageOfPage") ? .image : nil
            schema(value, at: base, depth: depth + 1, hint: child, includeText: includeText && child == nil)
        }
    }

    static func srcset(_ input:String,base:URL,width:Int=0)->[(URL,Double)] {
        // A comma may occur inside a URL. Split on descriptor boundaries.
        var candidates=[(URL,Double)]()
        var rest=input[...]
        while !rest.isEmpty && !Task.isCancelled && candidates.count < WebLimits.alternatives {
            rest=rest.drop(while:{$0.isWhitespace || $0==","})
            let name=rest.prefix(while:{!$0.isWhitespace})
            if name.isEmpty {break}
            rest=rest.dropFirst(name.count)
            let raw=name.last=="," ? String(name.dropLast()):String(name)
            if raw.contains(",") && !raw.lowercased().hasPrefix("data:") && !raw.contains("?") {
                let links=raw.split(separator:",",maxSplits:WebLimits.alternatives).prefix(WebLimits.alternatives).compactMap{WebLink.target(String($0),at:base)}
                if links.count>1 && links.allSatisfy({WebLink.mediaKind($0) == .image}) {
                    for u in links.prefix(WebLimits.alternatives - candidates.count) {candidates.append((u,0))}
                    continue
                }
            }
            var scale=0.0
            if name.last != "," {
                let token=rest.prefix(while:{$0 != ","})
                rest=rest.dropFirst(token.count)
                if let tag=token.split(whereSeparator:\.isWhitespace).first,let n=Double(tag.dropLast()),n.isFinite,n>0,n<=131072 {
                    scale=tag.last=="x" ? n*Double(max(1,width)):n
                }
            }
            if let u=WebLink.target(raw,at:base) {candidates.append((u,scale))}
        }
        return candidates
    }
    private static func sources(_ tag:HTMLTag,at base:URL)->[(URL,Double)] {
        var list=[(URL,Double)]()
        for key in ["data-srcset","data-lazy-srcset","srcset","imagesrcset"] {
            if let raw=tag[key] {list+=srcset(raw,base:base,width:tag.width)}
        }
        for key in ["data-orig-file","data-full-url","data-large-file","data-medium-file",
                    "data-original","data-original-src","data-full-src","data-large-image","data-zoom-image",
                    "data-src","data-lazy-src","data-lazy","data-actualsrc","data-url","data-cfsrc","data-echo",
                    "data-original-url","data-hi-res-src","src","href","xlink:href"] {
            guard let u=WebLink.target(tag[key],at:base) else{continue}
            if key=="data-url",WebLink.mediaKind(u)==nil {continue}
            if !list.isEmpty && key=="src",
               ["blank.","loading.","placeholder.","spacer.","pixel.","transparent."].contains(where:{u.lastPathComponent.lowercased().hasPrefix($0)}) {continue}
            let original = key == "data-orig-file" || key == "data-full-url"
            list.append((u,original ? Double.greatestFiniteMagnitude : 0))
        }
        return list
    }

    mutating func html(_ input:String,base document:URL,origin:WebOrigin,depth:Int) {
        guard !input.isEmpty else{return}
        let body=input.replacingOccurrences(of:#"(?s)<!--.*?-->"#,with:"",options:.regularExpression)
        let text=body as NSString
        var base=document,baseRead=false
        var picture:[(URL,Double)]?
        var insideVideo=false,clip:String?,poster:URL?,anchor:URL?
        var openGraphVideo:URL?
        var openGraphType=""
        var openGraphMeta=Object()
        var openTag:HTMLTag?,start=0
        var article: (name: String, start: Int, level: Int, explicit: Bool, end: Int?)?, articleText = PageText.Body(""), tags = 0
        // A plain static article may use only one h1 followed by paragraphs.
        // Restrict the fallback to simple text documents without navigation,
        // controls, media, hidden content or unrelated page sections.
        var simple = depth == 0 && body.utf8.count <= WebLimits.captionBytes * 2
        var headingStart: Int?, headingEnd: Int?, proseStart: Int?, proseEnd: Int?
        // Iterate in document order. Treat script, style and title as raw text.
        var catalog=self
        func saveOpenGraphVideo() {
            guard let url = openGraphVideo else { return }
            if WebLink.mediaKind(url) == .video || openGraphType.hasPrefix("video/") ||
                WebLink.stream(url, type: openGraphType) != nil {
                catalog.video(url, origin: origin, poster: catalog.post.cover, meta: openGraphMeta, type: openGraphType)
            }
            openGraphVideo = nil
            openGraphType = ""
            openGraphMeta = [:]
        }
        HTMLTag.tags.enumerateMatches(in:body,range:NSRange(location:0,length:text.length)){match,_,stop in
            guard let m=match else{return}
            tags += 1
            if Task.isCancelled || tags > WebLimits.markupMatches * 4 {
                catalog.info.omitted += 1
                stop.pointee=true
                return
            }
            // Walk complete tags already identified by the parser. If the
            // byte limit splits one, exclude just that tag. Plain '<' and
            // encoded markup in the body must remain ordinary source text.
            if let active = article, NSMaxRange(m.range) - active.start > WebLimits.captionBytes {
                let end = active.end ?? PageText.articleBoundary(in: body, from: active.start)
                article?.end = m.range.location < end && end < NSMaxRange(m.range) ? m.range.location : end
            }
            if let open=openTag {
                guard m.range(at:1).length>0,text.substring(with:m.range(at:2)).lowercased()==open.name else{return}
                let raw=text.substring(with:NSRange(location:start,length:m.range.location-start))
                if open.name=="style" {catalog.css(raw,base:base,depth:depth)}
                else if open.name=="title" {
                    if catalog.post.title.isEmpty && depth==0 {catalog.post.title=PageText.limit(raw.cleaned, bytes:4096)}
                } else {
                    let type = open["type"]?.lowercased() ?? ""
                    if type.contains("ld+json") || type == "application/json" {
                        if let json = PageJSON.decode(raw) { catalog.schema(json, at: base, includeText: depth == 0) }
                    } else { catalog.script(raw,base:base) }
                }
                openTag=nil
                return
            }
            let tag=HTMLTag(m,text,body)
            let name=tag.name
            func link(_ key:String)->URL? {WebLink.target(tag[key],at:base)}
            func storePicture(_ entries:[(URL,Double)]) {
                let ranked=entries.sorted{$0.1>$1.1}.map(\.0)
                if let anchor,WebLink.mediaKind(anchor) == .video {
                    catalog.video(anchor,origin:origin,poster:ranked.first)
                }else if depth==0,let anchor {catalog.linkedImage(anchor)}
                catalog.image(ranked,origin:origin)
            }
            if simple {
                switch name {
                case "h1":
                    if tag.closing { headingEnd = m.range.location }
                    else if headingStart == nil { headingStart = NSMaxRange(m.range) }
                    else { simple = false }
                case "p":
                    if tag.closing { proseEnd = m.range.location }
                    else if headingEnd != nil && proseStart == nil { proseStart = m.range.location }
                case "html","head","body","title","meta","link","style","div","span","b","em","strong","i","br","code","small","sup","sub": break
                default: simple = false
                }
                if simple && !tag.closing &&
                    (tag["aria-hidden"]?.lowercased() == "true" || tag["style"] != nil ||
                     text.substring(with:m.range(at:3)).localizedCaseInsensitiveContains("hidden")) {
                    simple = false
                }
            }
            if depth == 0, !catalog.structuredBody, articleText.text.isEmpty {
                let explicit = tag["itemprop"]?.lowercased() == "articlebody" && name != "meta"
                if !tag.closing && (article == nil || (explicit && article?.explicit != true) ||
                                    (name == "article" && article?.name == "main" && article?.explicit != true)),
                   explicit || name == "article" || name == "main" {
                    article = (name, NSMaxRange(m.range), 1, explicit, nil)
                } else if let active = article, name == active.name {
                    if !tag.closing { article?.level += 1 }
                    else if active.level > 1 { article?.level -= 1 }
                    else {
                        let length = m.range.location - active.start
                        let count = min(length, (active.end ?? m.range.location) - active.start)
                        if count > 0 {
                            let raw = text.substring(with: NSRange(location: active.start, length: count))
                            if active.explicit || active.name != "main" || raw.localizedCaseInsensitiveContains("<p") {
                                articleText = PageText.article(raw, limited: count < length)
                            }
                        }
                        article = nil
                    }
                }
            }
            if tag.closing {
                if name=="a" {anchor=nil}
                if name=="video" {insideVideo=false;clip=nil;poster=nil}
                if name=="picture" {if let picture {storePicture(picture)};picture=nil}
                return
            }
            if let style=tag["style"] {catalog.css(style,base:base,depth:depth)}
            for key in ["data-bg","data-background","data-background-image","background","data-bg-src","data-bg-url"] {
                if let raw=tag[key],raw.contains("url(") {catalog.css(raw,base:base,depth:depth)}
                else if let u=link(key),WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.background)}
            }
            for key in ["data-mfp-src","data-fancybox-href","data-href","data-full","data-image",
                        "data-lightbox-src","data-large","data-video-url","data-video","data-zoom","data-hls","data-mp4"] {
                if let u=link(key) {
                    if WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.original)}
                    else if ["data-mfp-src","data-fancybox-href"].contains(key),["html","htm","xhtml"].contains(WebLink.suffix(u)) {
                        catalog.dependency(u,mode:.embed,depth:depth+1)
                    }
                }
            }
            for (key,raw) in tag.attr where key.hasPrefix("on") && (key=="onclick" || key=="onmouseover" || key=="onload") {
                catalog.script(raw,base:base)
            }
            switch name {
            case "base":
                if !baseRead,let u=link("href") {base=u;baseRead=true}
            case "style","title","script":
                if name=="script",let src=link("src"),!["jquery.min.js","slick.min.js","bootstrap.min.js","vue.min.js","react.min.js"].contains(src.lastPathComponent.lowercased()) {
                    catalog.dependency(src,mode:.script,depth:depth+1)
                }
                start=NSMaxRange(m.range);openTag=tag
            case "meta":
                guard let value=tag["content"]?.cleaned,!value.isEmpty else{return}
                let field=(tag["property"] ?? tag["name"] ?? tag["itemprop"] ?? "").lowercased()
                switch field {
                case "og:title","twitter:title","headline":
                    if depth == 0 && !catalog.structuredTitle { catalog.post.title = PageText.limit(value, bytes: 4096) }
                case "author","article:author","twitter:creator":
                    if depth == 0, catalog.post.author.isEmpty, value.address == nil { catalog.post.author = PageText.limit(value, bytes: 1024) }
                case "articlebody":
                    if depth == 0 && !catalog.structuredBody {
                        catalog.post.replaceCaption(.init(value))
                        catalog.structuredBody = true
                        catalog.info.captionIsExcerpt = false
                    }
                case "description","og:description","twitter:description":
                    if depth==0 && !catalog.structuredBody && (catalog.post.text.isEmpty || field=="og:description") {
                        catalog.post.replaceCaption(.init(value))
                        catalog.info.captionIsExcerpt = true
                    }
                case "og:image","og:image:url","og:image:secure_url","twitter:image","twitter:image:src","image","thumbnailurl":
                    if let u=link("content") {catalog.image([u],origin:origin)}
                case "og:video:type","twitter:player:stream:content_type":openGraphType=value.lowercased()
                case "og:video:width":openGraphMeta["width"]=value
                case "og:video:height":openGraphMeta["height"]=value
                case "og:video:fps":openGraphMeta["fps"]=value
                case "og:video","og:video:url","og:video:secure_url","twitter:player:stream","contenturl":
                    if let u=link("content") {
                        if field == "contenturl", WebLink.mediaKind(u) == .image {
                            catalog.image([u],origin:origin)
                        } else {
                            if openGraphVideo != u { saveOpenGraphVideo() }
                            openGraphVideo = u
                        }
                    }
                default:break
                }
            case "link":
                let rel=(tag["rel"] ?? "").lowercased()
                if let u=link("href") {
                    if rel.contains("stylesheet") {catalog.dependency(u,mode:.css,depth:depth+1)}
                    else if rel.contains("icon") {catalog.image([u],origin:.icon)}
                    else if rel=="image_src" || tag["as"]=="image" {catalog.image([u],origin:origin)}
                    else if tag["as"]=="video" {catalog.video(u,origin:origin,type:tag["type"] ?? "")}
                }
                if let values=tag["imagesrcset"] {storePicture(Self.srcset(values,base:base))}
            case "a","area":
                anchor=link("href") ?? link("data-mfp-src")
                if let u=anchor {
                    let type = (tag["type"] ?? "").lowercased()
                    if type.hasPrefix("image/") { catalog.image([u],origin:.original) }
                    else if type.hasPrefix("video/") || WebLink.stream(u,type:type) != nil {
                        catalog.video(u,origin:.original,type:type)
                    } else if WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.original)}
                    else if depth==0 {catalog.related(u)}
                }
            case "picture":picture=[]
            case "img","image","source","video","input","embed","object","iframe","frame":
                if name=="input" && tag["type"]?.lowercased() != "image" {return}
                if name=="video" {
                    insideVideo=true;clip=nil;poster=link("poster") ?? link("data-poster")
                    if let poster {catalog.image([poster],origin:origin)}
                }
                if ["img","image","input"].contains(name) || (name=="source" && (picture != nil || tag["type"]?.hasPrefix("image/")==true)) {
                    let entries=Self.sources(tag,at:base)
                    if let count = picture?.count { picture?.append(contentsOf: entries.prefix(max(0, WebLimits.alternatives - count))) }
                    else {storePicture(entries)}
                } else if let u=link("data-src") ?? link("src") ?? link("data") ?? link("data-lazy-src") {
                    let type=(tag["type"] ?? "").lowercased()
                    if name=="iframe" || name=="frame" {
                        if WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.embed)}
                        else {catalog.dependency(u,mode:.embed,depth:depth+1)}
                    }else if name=="video" || (name=="source" && insideVideo) || type.hasPrefix("video/") || WebLink.stream(u,type:type) != nil {
                        guard !type.hasPrefix("audio/") else{return}
                        catalog.video(u,origin:origin,group:insideVideo ? clip:nil,poster:poster,
                                      meta:["width":tag.width,"height":tag.height],type:type)
                        // An invalid placeholder must not give multiple
                        // independent video elements a shared group ID.
                        if insideVideo && clip == nil { clip = catalog.videoGroup(for: u) }
                    } else {catalog.reference(u,origin:origin)}
                }
            default:
                for key in ["data-original","data-src","data-lazy","data-url","data-poster"] {
                    if let u=link(key) {catalog.reference(u,origin:origin)}
                }
            }
        }
        if let picture {catalog.image(picture.sorted{$0.1>$1.1}.map(\.0),origin:origin)}
        saveOpenGraphVideo()
        if !catalog.structuredBody && !articleText.text.isEmpty {
            catalog.post.replaceCaption(articleText)
            catalog.info.captionIsExcerpt = false
        }
        if simple, catalog.post.text.isEmpty,
           let a=headingStart,let b=headingEnd,let c=proseStart,let d=proseEnd,
           a < b, b <= c, c < d {
            let heading=PageText.html(text.substring(with:NSRange(location:a,length:b-a)))
            let prose=PageText.article(text.substring(with:NSRange(location:c,length:d-c)))
            if !heading.isEmpty && !prose.text.isEmpty {
                if catalog.post.title.isEmpty {catalog.post.title=PageText.limit(heading,bytes:4096)}
                catalog.post.replaceCaption(prose)
            }
        }
        self=catalog
    }
}
