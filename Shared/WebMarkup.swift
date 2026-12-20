import Foundation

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
            if Task.isCancelled {stop.pointee=true}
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
    private mutating func schema(_ root:Any,at base:URL,depth:Int=0) {
        guard depth<12 else{return}
        if let row=root as? Object {
            let type=row.str("@type").lowercased()
            if type.contains("imageobject") || type.contains("videoobject") {
                if post.title.isEmpty {post.title=row.str("name")}
                if post.text.isEmpty {post.text=row.str("description")}
                let thumbnails=(row["thumbnailUrl"] as? [String]) ?? [row.str("thumbnailUrl")]
                let preview=thumbnails.compactMap{WebLink.target($0,at:base)}
                for u in preview {image([u],origin:.page)}
                if let u=WebLink.target(row.str("contentUrl"),at:base) ?? WebLink.target(row.str("url"),at:base) {
                    if type.contains("video") {video(u,origin:.page,poster:preview.first,meta:row,type:row.str("encodingFormat"))}
                    else {image([u],origin:.page,w:row.num("width"),h:row.num("height"))}
                }
            }
            for key in ["@graph","mainEntity","associatedMedia","image","video","itemListElement","item"] {
                if let object=row[key]{schema(object,at:base,depth:depth+1)}
            }
        } else if let array=root as? [Any] {
            for value in array {schema(value,at:base,depth:depth+1)}
        } else if let text=root as? String,let url=WebLink.target(text,at:base) {reference(url,origin:.page)}
    }
    static func srcset(_ input:String,base:URL,width:Int=0)->[(URL,Double)] {
        // A comma may occur inside a URL. Split on descriptor boundaries.
        var candidates=[(URL,Double)]()
        var rest=input[...]
        while !rest.isEmpty && !Task.isCancelled {
            rest=rest.drop(while:{$0.isWhitespace || $0==","})
            let name=rest.prefix(while:{!$0.isWhitespace})
            if name.isEmpty {break}
            rest=rest.dropFirst(name.count)
            let raw=name.last=="," ? String(name.dropLast()):String(name)
            if raw.contains(",") && !raw.lowercased().hasPrefix("data:") && !raw.contains("?") {
                let links=raw.components(separatedBy:",").compactMap{WebLink.target($0,at:base)}
                if links.count>1 && links.allSatisfy({WebLink.mediaKind($0) == .image}) {
                    for u in links {candidates.append((u,0))}
                    continue
                }
            }
            var scale=0.0
            if name.last != "," {
                let token=rest.prefix(while:{$0 != ","})
                rest=rest.dropFirst(token.count)
                if let tag=token.split(whereSeparator:\.isWhitespace).first,let n=Double(tag.dropLast()),n.isFinite,n>0 {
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
        for key in ["data-original","data-original-src","data-full-src","data-large-image","data-zoom-image",
                    "data-src","data-lazy-src","data-lazy","data-actualsrc","data-url","data-cfsrc","data-echo",
                    "data-original-url","data-hi-res-src","src","href","xlink:href"] {
            guard let u=WebLink.target(tag[key],at:base) else{continue}
            if key=="data-url",WebLink.mediaKind(u)==nil {continue}
            if !list.isEmpty && key=="src",
               ["blank.","loading.","placeholder.","spacer.","pixel.","transparent."].contains(where:{u.lastPathComponent.lowercased().hasPrefix($0)}) {continue}
            list.append((u,0))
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
        // Iterate in document order. Treat script, style and title as raw text.
        var catalog=self
        HTMLTag.tags.enumerateMatches(in:body,range:NSRange(location:0,length:text.length)){match,_,stop in
            guard let m=match else{return}
            if Task.isCancelled {stop.pointee=true;return}
            if let open=openTag {
                guard m.range(at:1).length>0,text.substring(with:m.range(at:2)).lowercased()==open.name else{return}
                let raw=text.substring(with:NSRange(location:start,length:m.range.location-start))
                if open.name=="style" {catalog.css(raw,base:base,depth:depth)}
                else if open.name=="title" {
                    if catalog.post.title.isEmpty && depth==0 {catalog.post.title=String(raw.cleaned.prefix(1024))}
                } else {
                    if open["type"]?.lowercased().contains("ld+json")==true,
                       let json=try? JSONSerialization.jsonObject(with:Data(raw.utf8)) {catalog.schema(json,at:base)}
                    catalog.script(raw,base:base)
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
                case "og:title","twitter:title":if depth==0 {catalog.post.title=String(value.prefix(1024))}
                case "description","og:description","twitter:description":
                    if depth==0 && (catalog.post.text.isEmpty || field=="og:description") {catalog.post.text=String(value.prefix(20000))}
                case "og:image","og:image:url","og:image:secure_url","twitter:image","twitter:image:src","image","thumbnailurl":
                    if let u=link("content") {catalog.image([u],origin:origin)}
                case "og:video:type","twitter:player:stream:content_type":openGraphType=value
                case "og:video:width":openGraphMeta["width"]=value
                case "og:video:height":openGraphMeta["height"]=value
                case "og:video:fps":openGraphMeta["fps"]=value
                case "og:video","og:video:url","og:video:secure_url","twitter:player:stream","contenturl":
                    if let u=link("content") {
                        openGraphVideo=u
                        catalog.reference(u,origin:origin,poster:catalog.post.cover)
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
                    if WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.original)}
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
                    if picture != nil {picture?.append(contentsOf:entries)}
                    else {storePicture(entries)}
                } else if let u=link("data-src") ?? link("src") ?? link("data") ?? link("data-lazy-src") {
                    let type=(tag["type"] ?? "").lowercased()
                    if name=="iframe" || name=="frame" {
                        if WebLink.mediaKind(u) != nil {catalog.reference(u,origin:.embed)}
                        else {catalog.dependency(u,mode:.embed,depth:depth+1)}
                    }else if name=="video" || (name=="source" && insideVideo) || type.hasPrefix("video/") || WebLink.stream(u,type:type) != nil {
                        guard !type.hasPrefix("audio/") else{return}
                        if insideVideo && clip==nil {clip=u.absoluteString}
                        catalog.video(u,origin:origin,group:insideVideo ? clip:nil,poster:poster,
                                      meta:["width":tag.width,"height":tag.height],type:type)
                    } else {catalog.reference(u,origin:origin)}
                }
            default:
                for key in ["data-original","data-src","data-lazy","data-url","data-poster"] {
                    if let u=link(key) {catalog.reference(u,origin:origin)}
                }
            }
        }
        if let picture {catalog.image(picture.sorted{$0.1>$1.1}.map(\.0),origin:origin)}
        if let u=openGraphVideo,WebLink.mediaKind(u) == .video || openGraphType.hasPrefix("video/") ||
            WebLink.stream(u,type:openGraphType) != nil {
            catalog.video(u,origin:origin,poster:catalog.post.cover,meta:openGraphMeta,type:openGraphType)
        }
        self=catalog
    }
}
