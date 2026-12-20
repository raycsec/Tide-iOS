import CryptoKit
import Foundation

extension Transfer {
    var contentIdentity:String {
        let item=asset
        let post=HistoryItem(self).id
        let sound=item.audio.first?.lastPathComponent ?? ""
        let base=item.urls.first
        var media=item.key.isEmpty ? (base?.path ?? ""):item.key
        if item.kind == .video && [.bili,.youtube,.douyin].contains(site) {
            media=[String(item.w),String(item.h),item.fpsLabel,item.codec ?? "",item.tag,String(item.rate),sound].joined(separator:"-")
        } else if site == .web && item.key.isEmpty {
            media=base?.absoluteString ?? ""
        }
        return [post,item.kind.rawValue,media].joined(separator:"|")
    }
    static func deduplicated(_ transfers:[Transfer])->[Transfer] {
        var result=[Transfer](),slots=[String:Int]()
        for t in transfers {
            let key=t.contentIdentity
            if let old=slots[key] {
                if result[old].phase != .finished && t.phase == .finished {result[old]=t}
            } else {
                slots[key]=result.count;result.append(t)
            }
        }
        return result
    }
}

struct HistoryItem:Codable,Identifiable {
    var url:URL
    var title:String
    var site:Site
    var summary:String
    var thumb:URL?
    var date=Date()
    var id:String {Self.identity(site:site,url:url,title:title)}
    static func identity(site:Site,url:URL,title:String)->String {
        let path=url.pathComponents.filter{$0 != "/"}
        switch site {
        case .red:
            if let number=path.last,number.range(of:"^[0-9A-Fa-f]{24}$",options:.regularExpression) != nil {
                return "xhs:"+number.lowercased()
            }
        case .bili:
            if let code=path.first(where:{$0.hasPrefix("BV") || $0.hasPrefix("av")}){
                let part=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name=="p"})?.value ?? "1"
                return "bili:"+code+":"+part
            }
        case .youtube:
            if let canonical=YouTubeSource.canonical(url){return canonical.absoluteString}
        case .douyin,.weibo:
            if let number=path.last,number.count>8,number.allSatisfy(\.isNumber) {return site.rawValue+":"+number}
        case .web:break
        }
        if url.isFileURL || path.isEmpty {return site.rawValue+"|"+title}
        var parts=URLComponents(url:url,resolvingAgainstBaseURL:false)
        parts?.fragment=nil
        return parts?.string ?? url.absoluteString
    }
    var hashKey:String {SHA256.hash(data:Data(id.utf8)).map{String(format:"%02x",$0)}.joined()}
    var snapshotURL:URL {Space.root.appendingPathComponent("Details",isDirectory:true).appendingPathComponent(hashKey+".json")}
    var hiddenBefore:Date? {Space.defaults.object(forKey:"history.hidden."+hashKey) as? Date}
    func snapshot() async -> Post? {
        let file=snapshotURL
        return await Task.detached(priority:.userInitiated) {
            guard let data=try? Data(contentsOf:file,options:.mappedIfSafe) else{return nil}
            return try? JSONDecoder().decode(Post.self,from:data)
        }.value
    }
    init(_ post:Post) {
        url=post.source;title=post.title;site=post.site;summary=post.summary;thumb=post.cover
    }
    init(_ t:Transfer) {
        url=t.source ?? t.resultURL
        title=t.title;site=t.site;date=t.created
        thumb=t.asset.kind == .video ? t.asset.preview:t.resultURL
        summary=t.asset.kind == .live ? tr("实况照片"):t.asset.kind == .video ? tr("视频"):tr("图片")
        summary += " · "+t.asset.resolution
    }
    static var path:URL {Space.root.appendingPathComponent("history.json")}
    static func load()->[HistoryItem] {
        guard let bytes=try? Data(contentsOf:path) else{return []}
        return (try? JSONDecoder().decode([HistoryItem].self,from:bytes)) ?? []
    }
    static func write(_ items:[HistoryItem]){
        try? JSONEncoder().encode(Array(items.prefix(60))).write(to:path,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    func updateSnapshot(_ post:Post) {
        let file=snapshotURL
        Self.snapshotQueue.async {
            guard self.hiddenBefore==nil else{return}
            try? FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try? JSONEncoder().encode(post).write(to:file,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        }
    }
    static func record(_ post:Post){
        let item=HistoryItem(post)
        let previous=load().filter{$0.id != item.id}
        write([item]+previous)
        Space.defaults.removeObject(forKey:"history.hidden."+item.hashKey)
        let file=item.snapshotURL
        let expired=previous.dropFirst(59).map(\.snapshotURL)
        snapshotQueue.async {
            for old in expired {try? FileManager.default.removeItem(at:old)}
            try? FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try? JSONEncoder().encode(post).write(to:file,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        }
    }
    private static let snapshotQueue=DispatchQueue(label:"app.raycsec.tide.history",qos:.utility)
    static func remove(_ item:HistoryItem){
        write(load().filter{$0.id != item.id})
        Space.defaults.set(Date(),forKey:"history.hidden."+item.hashKey)
        let file=item.snapshotURL
        snapshotQueue.async {try? FileManager.default.removeItem(at:file)}
    }
}

struct HistoryEntry:Identifiable {
    let record:HistoryItem
    var files:[Transfer]
    var id:String {record.id}
    var date:Date {max(record.date,files.first?.created ?? .distantPast)}
    static func joined(records:[HistoryItem],transfers:[Transfer])->[HistoryEntry] {
        var entries=[String:HistoryEntry]()
        for record in records where entries[record.id]==nil {
            entries[record.id]=HistoryEntry(record:record,files:[])
        }
        for item in Transfer.deduplicated(transfers.filter{$0.phase == .finished}) {
            let record=HistoryItem(item)
            let key=record.id
            if entries[key]==nil {
                if let hidden=record.hiddenBefore,hidden>=item.created {continue}
                entries[key]=HistoryEntry(record:record,files:[])
            }
            entries[key]?.files.append(item)
        }
        return entries.values.sorted{$0.date>$1.date}
    }
}
