import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Parse static ISO-BMFF presentations. No entity resolution, remote xlinks,
/// license requests, or assumptions about segment numbers outside the MPD.
enum DASH {
    private final class Node {
        let name:String
        let attrs:[String:String]
        var content=""
        var children=[Node]()
        init(_ name:String,_ attrs:[String:String]) {self.name=name;self.attrs=attrs}
        func all(_ name:String)->[Node]{children.filter{$0.name==name}}
        func first(_ name:String)->Node? {children.first{$0.name==name}}
    }
    private final class Reader:NSObject,XMLParserDelegate {
        var nodes=[Node("root",[:])]
        var elements=0,representations=0
        var error:StreamIssue?
        func parser(_ parser:XMLParser,didStartElement elementName:String,namespaceURI:String?,
                    qualifiedName qName:String?,attributes attrs:[String:String]=[:]){
            let name=elementName.split(separator:":").last.map(String.init) ?? elementName
            if name.lowercased()=="contentprotection" || name.lowercased()=="pssh" {error = .protected;parser.abortParsing();return}
            elements+=1
            if name=="Representation" {representations+=1}
            if Task.isCancelled || nodes.count>=32 || elements>3*StreamLimits.slices ||
                representations>StreamLimits.variants || attrs.count>128 {
                error = .tooLarge;parser.abortParsing();return
            }
            let n=Node(name,attrs)
            nodes.last?.children.append(n);nodes.append(n)
        }
        func parser(_ parser:XMLParser,didEndElement elementName:String,namespaceURI:String?,qualifiedName qName:String?){
            if nodes.count>1 {nodes.removeLast()}
        }
        func parser(_ parser:XMLParser,foundCharacters string:String){
            guard let node=nodes.last,node.name=="BaseURL" else{return}
            guard node.content.utf8.count+string.utf8.count<=8192 else{error = .tooLarge;parser.abortParsing();return}
            node.content+=string
        }
    }
    private struct Track {
        var id:String
        var base:URL
        var direct:Bool
        var attributes:[String:String]
        var nodes:[Node]
        var seconds:Double?
        var rate:Int {max(0,Int(attributes["bandwidth"] ?? "") ?? 0)}
        var meta:Object {["width":attributes["width"] ?? "","height":attributes["height"] ?? "",
                          "codecs":attributes["codecs"] ?? "","frameRate":attributes["frameRate"] ?? ""]}
    }
    private static func duration(_ raw:String?) -> Double? {
        guard let raw,raw.hasPrefix("P"),raw.utf8.count<=80 else{return nil}
        var result=0.0,n=""
        for char in raw.dropFirst() {
            if char=="T" {continue}
            if char.isNumber || char=="." {n.append(char);continue}
            guard let num=Double(n),let scale=["D":86400.0,"H":3600,"M":60,"S":1][String(char)] else{return nil}
            result+=num*scale;n=""
        }
        return result.isFinite && result>0 && result<=864000 ? result:nil
    }
    private static func tracks(_ page:Resolver.Page)throws->([Track],Track?) {
        try Task.checkCancellation()
        guard page.body.utf8.count<=StreamLimits.documentBytes else{throw StreamIssue.tooLarge}
        guard !page.body.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !page.body.localizedCaseInsensitiveContains("<!ENTITY") else{throw StreamIssue.invalid}
        let reader=Reader(),parser=XMLParser(data:Data(page.body.utf8))
        parser.delegate=reader;parser.shouldResolveExternalEntities=false
        let parsed=parser.parse()
        try Task.checkCancellation()
        guard parsed,reader.error==nil,let root=reader.nodes.first?.first("MPD") else{throw reader.error ?? StreamIssue.invalid}
        guard root.attrs["type"] != "dynamic" else{throw StreamIssue.live}
        guard root.all("Period").count==1,let period=root.first("Period") else{throw StreamIssue.conversion}
        let seconds=duration(period.attrs["duration"]) ?? duration(root.attrs["mediaPresentationDuration"])
        var videos=[Track](),audios=[Track]()
        for (a,set) in period.all("AdaptationSet").enumerated(){
            for (i,rep) in set.all("Representation").enumerated() {
                try Task.checkCancellation()
                if let id=rep.attrs["id"],id.utf8.count>8192 {throw StreamIssue.tooLarge}
                var base=page.url,explicit=false
                let lineage=[root,period,set,rep]
                for level in lineage {
                    if let text=level.first("BaseURL")?.content.cleaned,!text.isEmpty {
                        guard let u=WebLink.target(text,at:base) else{throw StreamIssue.invalid}
                        base=u;explicit=true
                    }
                }
                let attrs=set.attrs.merging(rep.attrs){_,b in b}
                let type=(attrs["mimeType"] ?? "").lowercased()
                if type.contains("webm") || type.contains("text") {continue}
                let content=attrs["contentType"]?.lowercased() ?? type
                let track=Track(id:"\(a)/"+(rep.attrs["id"] ?? "#\(i)"),base:base,direct:explicit,
                                attributes:attrs,nodes:lineage,seconds:seconds)
                if content.hasPrefix("video") || attrs["width"] != nil {videos.append(track)}
                else if content.hasPrefix("audio") {audios.append(track)}
            }
        }
        guard !videos.isEmpty else{throw StreamIssue.invalid}
        let aac=audios.filter{($0.attributes["codecs"] ?? "mp4a").hasPrefix("mp4a")}
        return (videos,(aac.isEmpty ? audios:aac).max{$0.rate<$1.rate})
    }
    static func variants(_ page:Resolver.Page,seed:Resource)throws->[Resource] {
        let (videos,audio)=try tracks(page)
        return videos.map{row in
            var v=seed
            v.id=UUID();v.urls=[page.url];v.tag="DASH"
            v.stream=StreamRef(kind:.dash,videoID:row.id,audioID:audio?.id)
            let d=row.meta
            v.w=d.num("width");v.h=d.num("height");v.rate=row.rate;v.codec=d.encoding;v.fps=d.frames
            return v
        }.sorted(by:VideoProfile.higher)
    }
    private static func interval(_ text:String?)throws->StreamSlice.Interval? {
        guard let text else{return nil}
        let parts=text.components(separatedBy:"-")
        guard parts.count==2,let left=Int64(parts[0]),let right=Int64(parts[1]),left>=0,right>=left,right<Int64.max,
              let result=StreamSlice.Interval(left,right-left+1) else{throw StreamIssue.invalid}
        return result
    }
    private static let token=try! NSRegularExpression(pattern:#"\$(Number|Time|RepresentationID|Bandwidth)(?:%0([1-9][0-9]?)d)?\$|\$\$"#)
    private static func expand(_ input:String,_ track:Track,number:Int64,time:Int64)throws->URL{
        guard !input.isEmpty,input.utf8.count<=4096 else{throw StreamIssue.invalid}
        let result=NSMutableString(string:input),original=input as NSString
        let matches=token.matches(in:input,range:NSRange(location:0,length:original.length))
        guard matches.count<=32 else{throw StreamIssue.tooLarge}
        for match in matches.reversed(){
            let name=match.range(at:1)
            var v="$"
            if name.location != NSNotFound {
                switch original.substring(with:name) {
                case "RepresentationID":v=track.attributes["id"] ?? ""
                case "Bandwidth":v=String(track.rate)
                case "Time":v=String(time)
                default:v=String(number)
                }
                if match.range(at:2).location != NSNotFound,let digits=Int(original.substring(with:match.range(at:2))),digits>v.count {
                    v=String(repeating:"0",count:digits-v.count)+v
                }
            }
            result.replaceCharacters(in:match.range,with:v)
            if result.length>8192 {throw StreamIssue.tooLarge}
        }
        guard let url=WebLink.target(result as String,at:track.base) else{throw StreamIssue.invalid}
        return url
    }
    private static func segments(_ track:Track,budget:inout StreamLimits.Budget)throws->[StreamSlice] {
        var slices=[StreamSlice]()
        func append(_ slice:StreamSlice)throws {
            try budget.add(slice)
            slices.append(slice)
        }
        if let list=track.nodes.reversed().compactMap({$0.first("SegmentList")}).first {
            for node in list.children where node.name=="Initialization" || node.name=="SegmentURL" {
                let header=node.name=="Initialization"
                let value=node.attrs[header ? "sourceURL":"media"]
                let link=value == nil ? (track.direct ? track.base:nil):WebLink.target(value,at:track.base)
                guard let url=link else{throw StreamIssue.invalid}
                try append(StreamSlice(url:url,range:try interval(node.attrs[header ? "range":"mediaRange"]),isInit:header))
            }
            guard slices.contains(where:{!$0.isInit}) else{throw StreamIssue.invalid}
            return slices
        }
        let templates=track.nodes.compactMap{$0.first("SegmentTemplate")}
        guard !templates.isEmpty else{
            guard track.direct,!track.base.hasDirectoryPath else{throw StreamIssue.invalid}
            try append(StreamSlice(url:track.base))
            return slices
        }
        var attr=[String:String]()
        for element in templates {attr.merge(element.attrs){_,last in last}}
        guard let media=attr["media"],let scale=Int64(attr["timescale"] ?? "1"),scale>0,scale<=1_000_000_000,
              var num=Int64(attr["startNumber"] ?? "1"),num>=0,
              let origin=Int64(attr["presentationTimeOffset"] ?? "0"),origin>=0,origin<=Int64.max/2
        else{throw StreamIssue.invalid}
        var t:Int64=0
        if let initPattern=attr["initialization"] {
            try append(StreamSlice(url:try expand(initPattern,track,number:num,time:0),isInit:true))
        }
        let end=track.seconds.map{Int64(ceil($0*Double(scale)))+origin}
        func add(_ d:Int64)throws {
            guard num<Int64.max,t>=0,d>0,t<=Int64.max-d else{throw StreamIssue.invalid}
            let u=try expand(media,track,number:num,time:t)
            try append(StreamSlice(url:u))
            num+=1;t+=d
        }
        // Compute ceil((end - t) / d) without overflowing Int64.
        func until(_ end:Int64,step d:Int64)throws {
            guard end>t else{throw StreamIssue.invalid}
            guard (end-t-1)/d<Int64(budget.remaining) else{throw StreamIssue.tooLarge}
            while t<end {try add(d)}
        }
        if let timeline=templates.reversed().compactMap({$0.first("SegmentTimeline")}).first {
            let entries=timeline.all("S")
            for (i,n) in entries.enumerated(){
                guard let d=Int64(n.attrs["d"] ?? ""),d>0,
                      let repeatCount=Int(n.attrs["r"] ?? "0"),repeatCount >= -1
                else{throw StreamIssue.invalid}
                if let raw=n.attrs["t"] {guard let start=Int64(raw),start>=0 else{throw StreamIssue.invalid};t=start}
                if repeatCount == -1 {
                    let next=i+1<entries.count ? Int64(entries[i+1].attrs["t"] ?? ""):end
                    guard let next else{throw StreamIssue.invalid}
                    try until(next,step:d)
                }else{
                    guard repeatCount<budget.remaining else{throw StreamIssue.tooLarge}
                    for _ in 0...repeatCount {try add(d)}
                }
            }
        }else {
            guard let d=Int64(attr["duration"] ?? ""),d>0 else{throw StreamIssue.invalid}
            t=origin
            if let raw=attr["endNumber"] {
                guard let last=Int64(raw),last>=num else{throw StreamIssue.invalid}
                guard last-num<Int64(budget.remaining) else{throw StreamIssue.tooLarge}
                while num<=last {try add(d)}
            } else if let end {try until(end,step:d)}
            else{throw StreamIssue.invalid}
        }
        guard slices.contains(where:{!$0.isInit}) else{throw StreamIssue.invalid}
        return slices
    }
    static func plan(_ page:Resolver.Page,ref:StreamRef)throws->StreamPlan {
        let (videos,audio)=try tracks(page)
        guard let track=videos.first(where:{$0.id==ref.videoID}),audio?.id==ref.audioID else{throw StreamIssue.invalid}
        var budget=StreamLimits.Budget()
        let video=try segments(track,budget:&budget)
        let sound=try audio.map{try segments($0,budget:&budget)} ?? []
        guard !video.contains(where:{$0.url==page.url}),!sound.contains(where:{$0.url==page.url}) else{throw StreamIssue.invalid}
        return try StreamPlan(video:video,sound:sound).validated()
    }
}
