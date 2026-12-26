import Foundation

/// A paste can contain several share sentences, not necessarily one link per line.
/// Keep the original query (including its order) and the case of all path components.
struct ShareLinks:Equatable,Sendable {
    private(set) var urls=[URL]()
    private(set) var repeats=0
    var first:URL? {urls.first}
    var multiple:Bool {urls.count>1}
    var preferred:URL? {urls.first{Site.detect($0) != .web} ?? urls.first}

    // Match the outer link first. A bare host in ?next=... must not turn into
    // a second request. A comma or a semicolon can also be part of a signed URL.
    private static let pattern: NSRegularExpression = {
        let sites=#"(?:(?:www|m)\.)?(?:youtube\.com|youtu\.be|xhslink\.(?:com|cn)|xiaohongshu\.com|rednote\.com|bilibili\.com|b23\.tv|bili2233\.cn|(?:v\.)?douyin\.com|weibo\.(?:com|cn))/"#
        let explicit=#"(?<![a-z0-9_/@])https?://[a-z0-9._~-]+(?::[0-9]+)?(?![a-z0-9_~.@-]|:[a-z0-9])"#
        let prefix="(?:"+explicit+"|(?<![a-z0-9_./:@=-])"+sites+")"
        let path=#"(?:[a-z0-9_./?%&=+#~:@!$*'()\[\]\p{L}\p{M}-]|[,;](?!https?://|"#+sites+#"))*"#
        return try! NSRegularExpression(pattern:prefix+path,options:[.caseInsensitive])
    }()

    static func key(_ u:URL)->String {
        guard var parts=URLComponents(url:u,resolvingAgainstBaseURL:false) else{return u.absoluteString}
        parts.host=parts.host?.lowercased()
        if parts.port==443 {parts.port=nil}
        if parts.fragment?.hasPrefix("/") != true && parts.fragment?.hasPrefix("!") != true {parts.fragment=nil}
        return parts.string ?? u.absoluteString
    }

    private static func parse(_ token:Substring)->URL? {
        var value=token
        while let last=value.last,".,;!:'".contains(last) {value=value.dropLast()}
        // Balance Markdown and prose delimiters, leaving e.g. /cover(1).jpg unchanged.
        for (start,end) in [("(",")"),("[","]")] where value.hasSuffix(end) {
            var balance=0
            for c in value {
                if c==Character(start){balance+=1}
                if c==Character(end){balance-=1}
            }
            while balance<0 && value.hasSuffix(end) {value=value.dropLast();balance+=1}
        }
        guard !value.isEmpty else{return nil}
        var text=String(value)
        if let split=text.range(of:"://"),text[..<split.lowerBound].lowercased().hasPrefix("http") {
            text="https://"+text[split.upperBound...]
        } else {text="https://"+text}
        // Pasted note text is sometimes glued to a short code without a space.
        if let cut=text.range(of:#"(?i)^https://(?:xhslink\.(?:cn|com)/(?:[a-z]/)?|b23\.tv/|v\.douyin\.com/|youtu\.be/)[a-z0-9_-]+/?(?=[\p{Han}])"#,options:.regularExpression) {
            text=String(text[cut])
        }
        guard let url=text.address,WebLink.isPublic(url),url.port.map({(1...65535).contains($0)}) ?? true else{return nil}
        return url
    }

    init(_ text:String=""){self.init(parts:[text])}
    init(parts:[String],representations:[URL]=[]) {
        var found=Set<String>(), values=[URL](), duplicateCount=0
        for part in parts where !part.isEmpty {
            if Task.isCancelled {break}
            let string=part as NSString
            Self.pattern.enumerateMatches(in:part,range:NSRange(location:0,length:string.length)) { result,_,stop in
                if Task.isCancelled {stop.pointee=true;return}
                guard let result,let url=Self.parse(string.substring(with:result.range)[...]) else{return}
                if found.insert(Self.key(url)).inserted {values.append(url)} else {duplicateCount+=1}
            }
        }
        // Extra pasteboard representations do not count as repeated
        // links typed by the user. Compare entire links, including queries.
        for item in representations {
            if Task.isCancelled {break}
            guard let parsed=Self.representation(item) else{continue}
            if found.insert(Self.key(parsed)).inserted {values.append(parsed)}
        }
        urls=values;repeats=duplicateCount
    }

    private static func representation(_ url:URL)->URL? {
        guard let scheme=url.scheme?.lowercased(),scheme=="https" || scheme=="http" else{return nil}
        return parse(url.absoluteString[...])
    }

    // Some apps publish both text and URL representations. Only the
    // original text can contain an embedded URL. Appended URL strings
    // are deduplicated by exact value, never by a signed URL prefix.
    static func clipboardParts(_ text:[String],urls:[URL])->[String] {
        guard !urls.isEmpty else{return text}
        var output=text
        var seen=Set(text)
        var detected=Set(ShareLinks(parts:text).urls.map(Self.key))
        for url in urls {
            if Task.isCancelled {return []}
            let raw=url.absoluteString
            guard seen.insert(raw).inserted else{continue}
            if let parsed=Self.representation(url), !detected.insert(Self.key(parsed)).inserted {continue}
            output.append(raw)
        }
        return output
    }

    /// Pasting a long file should not block keyboard events on the main actor.
    static func scan(_ parts:[String],representations:[URL]=[])async->ShareLinks {
        let worker=Task.detached(priority:.userInitiated){
            ShareLinks(parts:parts,representations:representations)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel:{worker.cancel()}
    }
}
