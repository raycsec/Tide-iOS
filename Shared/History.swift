import CryptoKit
import Foundation

enum HistoryFavorites {
    private static let storage = "history.favorites.v1"
    private static let volatile: Set<String> = [
        "sig", "sign", "signature", "expires", "expire", "access_token", "token",
        "auth_key", "authkey", "deadline", "wssecret", "wstime", "policy", "key-pair-id",
        "xsec_token", "xsec_source", "x-signature", "x-expires"
    ]
    static func key(_ record: HistoryItem) -> String {
        // Reuse platform IDs (including Bilibili's part number). Only store a
        // digest, never titles, signed links or account data in preferences.
        let url = record.url
        guard !url.isFileURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return record.hashKey }
        parts.fragment = nil
        parts.host = parts.host?.lowercased()
        let query = parts.queryItems ?? []
        let opaque = record.site == .web && url.pathExtension.isEmpty && !query.contains {
            ["id","file","file_id","video_id","media_id","asset_id","item_id","path","v","url","key"].contains($0.name.lowercased()) && $0.value?.isEmpty == false
        }
        let retained = query.filter {
            let name = $0.name.lowercased()
            if opaque && (name == "token" || name == "access_token") { return true }
            return !volatile.contains(name) && !name.hasPrefix("utm_")
                && !name.hasPrefix("x-amz-") && !name.hasPrefix("x-goog-")
        }.sorted { $0.name < $1.name }
        parts.queryItems = retained.isEmpty ? nil : retained
        let normalized = parts.url ?? url
        let work = record.site == .web || normalized.pathComponents.allSatisfy({ $0 == "/" })
            ? normalized.absoluteString : HistoryItem.identity(site: record.site, url: normalized, title: "")
        return Data(SHA256.hash(data: Data((record.site.rawValue + "|" + work).utf8))).base64EncodedString()
    }

    static func load() -> Set<String> {
        Set(Space.defaults.stringArray(forKey: storage) ?? [])
    }
    fileprivate static func save(_ keys: Set<String>) {
        Space.defaults.set(Array(keys), forKey: storage)
    }
}

// A work offers a set of photos plus one selectable video track. Alternate
// encodes of that track and the motion component of a Live Photo are not new items.
extension Resource {
    func historyKey(site:Site)->String {
        if kind == .video {return "video"}
        let uri=photoSource ?? urls.first
        let path:String
        if !key.isEmpty {path=key}
        else if site == .web {path=uri?.absoluteString ?? id.uuidString}
        else {path=uri?.path.trimmingCharacters(in:CharacterSet(charactersIn:"/")) ?? id.uuidString}
        let kindKey=kind == .live || !motion.isEmpty ? "live:":"photo:"
        return kindKey+Data(SHA256.hash(data:Data(path.utf8)).prefix(16)).base64EncodedString()
    }
}
extension Post {
    var historyKeys:Set<String> {
        var keys=Set(images.map{$0.historyKey(site:site)})
        if !videos.isEmpty {keys.insert("video")}
        return keys
    }
}
struct DownloadCoverage:Equatable {
    let completed:Int
    let total:Int
    var partial:Bool {completed>0 && completed<total}
    var label:String {completed==0 ? tr("有本机文件"):partial ? tr("已部分下载"):tr("已下载")}
}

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
        if item.kind != .video,let format=item.codec {
            media=item.historyKey(site:site)+"|\(format)|\(item.w)x\(item.h)"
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
    var mediaKeys:Set<String>?=nil
    // Queue-only bookmarks survive removal of the transfer without using a
    // slot in the recent parses. Older history records decode this as nil.
    var favoriteOnly:Bool?=nil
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
    private var hiddenKey:String {"history.hidden.work."+HistoryFavorites.key(self)}
    var hiddenBefore:Date? {
        (Space.defaults.object(forKey:hiddenKey) as? Date)
            ?? (Space.defaults.object(forKey:"history.hidden."+hashKey) as? Date)
    }
    func snapshot() async -> Post? {
        let file=snapshotURL
        return await Task.detached(priority:.userInitiated) {
            guard let data=try? Data(contentsOf:file,options:.mappedIfSafe) else{return nil}
            return try? JSONDecoder().decode(Post.self,from:data)
        }.value
    }
    init(_ post:Post) {
        url=post.source;title=post.title;site=post.site;summary=post.summary;thumb=post.cover
        mediaKeys=post.historyKeys
    }
    init(_ t:Transfer) {
        url=t.source ?? t.resultURL
        title=t.title;site=t.site;date=t.created
        thumb=t.asset.kind == .video ? t.asset.preview:t.resultURL
        summary=t.asset.kind == .live ? tr("实况照片"):t.asset.kind == .video ? tr("视频"):tr("图片")
        summary += " · "+t.asset.resolution
    }
    static var path:URL {Space.root.appendingPathComponent("history.json")}
    private static let snapshotQueue=DispatchQueue(label:"app.raysec.tide.history",qos:.utility)
    private static let mutationLock=NSLock()
    private static func read() -> [HistoryItem]? {
        do {return try JSONDecoder().decode([HistoryItem].self,from:Data(contentsOf:path))}
        catch CocoaError.fileReadNoSuchFile {return []}
        catch {return nil}
    }
    static func load()->[HistoryItem] {read() ?? []}

    /// Input is newest first. A favorite in the recent 60 counts once.
    static func retained(_ items:[HistoryItem],favorites:Set<String>)->[HistoryItem] {
        var seen=Set<String>(), recent=0
        return items.filter {item in
            let key=HistoryFavorites.key(item)
            guard seen.insert(key).inserted else{return false}
            if item.favoriteOnly != true {
                recent+=1
                if recent<=60 {return true}
            }
            return favorites.contains(key)
        }
    }

    // Persist the index first. A locked, corrupt or full store must not turn
    // into an empty history, a hidden row or a scheduled snapshot deletion.
    private static func commit(_ items:[HistoryItem],previous:[HistoryItem],favorites:Set<String>,
                               snapshot:(HistoryItem,Post)?=nil,removed:HistoryItem?=nil)->Bool {
        let kept=retained(items,favorites:favorites)
        do {
            try JSONEncoder().encode(kept).write(to:path,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        }catch{return false}
        if snapshot==nil && previous.count==kept.count && removed==nil {return true}
        snapshotQueue.async {
            if let (item,post)=snapshot {
                let file=item.snapshotURL
                do {
                    try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                    try JSONEncoder().encode(post).write(to:file,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                }catch{return}
            }
            let protected=Set(kept.map(\.snapshotURL))
            var stale=Set(previous.map(\.snapshotURL))
            if let removed {stale.insert(removed.snapshotURL)}
            for file in stale.subtracting(protected) {try? FileManager.default.removeItem(at:file)}
        }
        return true
    }

    @discardableResult
    static func setFavorite(_ item:HistoryItem,favorite:Bool)->Bool {
        mutationLock.lock();defer{mutationLock.unlock()}
        guard let previous=read() else{return false}
        let key=HistoryFavorites.key(item)
        var favorites=HistoryFavorites.load(), items=previous
        if favorite {
            favorites.insert(key)
            if !previous.contains(where:{HistoryFavorites.key($0)==key}) {
                var bookmark=item
                bookmark.favoriteOnly=true
                if bookmark.thumb?.isFileURL==true {bookmark.thumb=nil}
                items.append(bookmark)
            }
        }else{favorites.remove(key)}
        guard commit(items,previous:previous,favorites:favorites) else{return false}
        HistoryFavorites.save(favorites)
        if favorite {
            Space.defaults.removeObject(forKey:item.hiddenKey)
            Space.defaults.removeObject(forKey:"history.hidden."+item.hashKey)
        }
        return true
    }
    func updateSnapshot(_ post:Post) {
        Self.mutationLock.lock();defer{Self.mutationLock.unlock()}
        guard let previous=Self.read(),let i=previous.firstIndex(where:{$0.id==id}) else{return}
        var items=previous
        items[i].mediaKeys=post.historyKeys
        items[i].summary=post.summary
        if let cover=post.cover {items[i].thumb=cover}
        _=Self.commit(items,previous:previous,favorites:HistoryFavorites.load(),snapshot:(items[i],post))
    }
    static func record(_ post:Post){
        mutationLock.lock();defer{mutationLock.unlock()}
        guard let previous=read() else{return}
        let item=HistoryItem(post)
        guard commit([item]+previous,previous:previous,favorites:HistoryFavorites.load(),snapshot:(item,post)) else{return}
        Space.defaults.removeObject(forKey:item.hiddenKey)
        Space.defaults.removeObject(forKey:"history.hidden."+item.hashKey)
    }
    @discardableResult
    static func remove(_ item:HistoryItem)->Bool{
        mutationLock.lock();defer{mutationLock.unlock()}
        guard let previous=read() else{return false}
        let key=HistoryFavorites.key(item)
        var favorites=HistoryFavorites.load()
        favorites.remove(key)
        let items=previous.filter{HistoryFavorites.key($0) != key}
        guard commit(items,previous:previous,favorites:favorites,removed:item) else{return false}
        HistoryFavorites.save(favorites)
        Space.defaults.set(Date(),forKey:item.hiddenKey)
        return true
    }
}

struct HistoryEntry:Identifiable {
    let record:HistoryItem
    var files:[Transfer]
    var id:String {HistoryFavorites.key(record)}
    var date:Date {max(record.date,files.first?.created ?? .distantPast)}
    func coverage(keys:Set<String>?=nil)->DownloadCoverage {
        let delivered=Set(files.filter{$0.phase == .finished}.map{$0.asset.historyKey(site:$0.site)})
        if let expected=keys ?? record.mediaKeys,!expected.isEmpty {
            return DownloadCoverage(completed:delivered.intersection(expected).count,total:expected.count)
        }
        let count=files.compactMap(\.expectedCount).max() ?? 0
        return DownloadCoverage(completed:delivered.count,total:max(count,delivered.count))
    }
    static func joined(records:[HistoryItem],transfers:[Transfer])->[HistoryEntry] {
        var entries=[String:HistoryEntry]()
        for record in records {
            let key=HistoryFavorites.key(record)
            if entries[key]==nil {entries[key]=HistoryEntry(record:record,files:[])}
        }
        for item in Transfer.deduplicated(transfers.filter{$0.phase == .finished}) {
            let record=HistoryItem(item)
            let key=HistoryFavorites.key(record)
            if entries[key]==nil {
                if let hidden=record.hiddenBefore,hidden>=item.created {continue}
                entries[key]=HistoryEntry(record:record,files:[])
            }
            entries[key]?.files.append(item)
        }
        return entries.values.sorted{$0.date>$1.date}
    }
}
