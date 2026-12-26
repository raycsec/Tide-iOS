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
        if let key=record.workKey {return key}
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

// Independent web clips have separate identities. Renditions of one clip
// and the two tracks of a Live Photo still describe one logical item.
extension Resource {
    func historyKey(site:Site)->String {
        if kind == .video {
            guard let group=videoGroup else{return "video"}
            return "clip:"+Data(SHA256.hash(data:Data(group.utf8)).prefix(16)).base64EncodedString()
        }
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
        keys.formUnion(videos.map{$0.historyKey(site:site)})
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
            if let stream=item.stream {media+="|"+stream.rendition}
        }
        if item.kind != .video,let format=item.codec {
            media=item.historyKey(site:site)+"|\(format)|\(item.w)x\(item.h)"
        }
        return [post,item.kind.rawValue,media].joined(separator:"|")
    }
    static func deduplicated(_ transfers:[Transfer],shouldCancel:()->Bool={false})->[Transfer] {
        var result=[Transfer](),slots=[String:Int]()
        for t in transfers {
            if shouldCancel(){return []}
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
    var url:URL {didSet{workKey=nil}}
    var title:String {didSet{workKey=nil}}
    var site:Site {didSet{workKey=nil}}
    var summary:String
    var thumb:URL?
    var mediaKeys:Set<String>?=nil
    // Older queue-only bookmarks remain history even after being unstarred.
    var favoriteOnly:Bool?=nil
    var date=Date()
    // The optional digest maps a short share link to its resolved work without
    // saving clipboard text or another copy of an account-bearing query.
    private var inputDigest:String?=nil
    // Derived once per decoded row.
    fileprivate var workKey:String?
    private enum CodingKeys:String,CodingKey {
        case url,title,site,summary,thumb,mediaKeys,favoriteOnly,date,inputDigest
    }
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
    private static var details:URL {Space.root.appendingPathComponent("Details",isDirectory:true)}
    var snapshotURL:URL {Self.details.appendingPathComponent(hashKey+".json")}
    private var hiddenKey:String {"history.hidden.work."+HistoryFavorites.key(self)}
    var hiddenBefore:Date? {
        (Space.defaults.object(forKey:hiddenKey) as? Date)
            ?? (Space.defaults.object(forKey:"history.hidden."+hashKey) as? Date)
    }
    // A newly published index may be visible before its snapshot reaches
    // disk. Give readers the most recent value during that interval.
    private static var writing=[String:(version:UUID,post:Post)]()
    func pendingSnapshot()->Post? {
        let key=HistoryFavorites.key(self)
        Self.mutationLock.lock();defer{Self.mutationLock.unlock()}
        return Self.writing[key]?.post
    }
    #if DEBUG && targetEnvironment(simulator)
    static func withPendingSnapshots<T>(_ check:() async->T) async->T {
        snapshotQueue.suspend()
        defer {snapshotQueue.resume()}
        return await check()
    }
    static func waitForSnapshots() async {
        await withCheckedContinuation {continuation in
            snapshotQueue.async {continuation.resume()}
        }
    }
    #endif
    func readSnapshot()->Post? {
        if let queued=pendingSnapshot() {return queued}
        guard StorageMaintenance.directory(Space.root),
              let data=StorageMaintenance.read(snapshotURL,limit:StorageMaintenance.snapshotLimit) else{return nil}
        return try? JSONDecoder().decode(Post.self,from:data)
    }
    func snapshot() async -> Post? {
        await Task.detached(priority:.userInitiated) {readSnapshot()}.value
    }
    private static func digest(_ url:URL)->String {
        Data(SHA256.hash(data:Data(url.absoluteString.utf8))).base64EncodedString()
    }
    static func preview(for input:URL) async -> Post? {
        guard !Task.isCancelled,input.scheme=="https",input.path.count>1 || input.query != nil else{return nil}
        let job=Task.detached(priority:.userInitiated){ ()->Post? in
            let site=Site.detect(input)
            let key=Self.digest(input)
            let id=Self.identity(site:site,url:input,title:"")
            let match=Self.load().first { record in
                if record.inputDigest==key || record.url==input {return true}
                return site != .web && site==record.site && record.id==id
            }
            guard !Task.isCancelled,let match,let post=match.readSnapshot(),!post.images.isEmpty || !post.videos.isEmpty,
                  HistoryFavorites.key(HistoryItem(post))==HistoryFavorites.key(match) else{return nil}
            return post
        }
        return await withTaskCancellationHandler {
            let post=await job.value
            return Task.isCancelled ? nil:post
        } onCancel:{job.cancel()}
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
    // A growth limit, never a retention or read limit. Older, larger indexes
    // remain readable and can shrink without losing a single unrelated row.
    private static let indexGrowthLimit=64*1024*1024
    // All accesses are protected by mutationLock. References normally share
    // the items buffer. Legacy duplicates can name distinct snapshot files.
    private enum ReadMode {case update,display,snapshots}
    private static var cached:(data:Data,items:[HistoryItem],references:[HistoryItem])?
    private static var observed:StorageMaintenance.Stamp?
    private static var rejected:(stamp:StorageMaintenance.Stamp,until:ContinuousClock.Instant)?
    // There is one serial snapshot writer. Account for its atomic staging
    // file while the mutation lock is released for potentially slow I/O.
    private static var snapshotBytes:Int64=0
    private static func read(_ mode:ReadMode = .update) -> [HistoryItem]? {
        guard StorageMaintenance.directory(Space.root) else{return nil}
        guard let stamp=StorageMaintenance.Stamp(path) else{
            // Only a genuinely new library may be initialized as empty.
            guard cached==nil else{return nil}
            do {_=try FileManager.default.attributesOfItem(atPath:path.path);return nil}
            catch CocoaError.fileReadNoSuchFile {return []}
            catch CocoaError.fileNoSuchFile {return []}
            catch {return nil}
        }
        if let rejected,rejected.stamp==stamp,ContinuousClock.now<rejected.until {return nil}
        // All production writes atomically replace the file. Only a display
        // refresh may skip the byte comparison when the inode is unchanged.
        if mode == .display,let cached,stamp.fileNumber != nil,stamp==observed {return cached.items}
        guard stamp.bytes>=2,let bytes=try? Data(contentsOf:path,options:.mappedIfSafe),
              bytes.count==stamp.bytes,StorageMaintenance.Stamp(path)==stamp else{return nil}
        rejected=nil
        if let cached,cached.data==bytes {
            observed=stamp
            return mode == .snapshots ? cached.references:cached.items
        }
        guard let decoded=try? JSONDecoder().decode([HistoryItem].self,from:bytes) else{
            rejected=(stamp,.now.advanced(by:.seconds(2)))
            return nil
        }
        let items=retained(decoded,favorites:[])
        let references=items.count==decoded.count ? items:decoded
        observed=stamp
        cached=(bytes,items,references)
        return mode == .snapshots ? references:items
    }
    static func load()->[HistoryItem] {
        mutationLock.lock();defer{mutationLock.unlock()}
        // Only display can fall back to the last verified data. All mutations
        // and orphan collection require a fresh successful read.
        return read(.display) ?? cached?.items ?? []
    }

    /// Newest first. A work appears once regardless of age or favorite status.
    static func retained(_ items:[HistoryItem],favorites:Set<String>)->[HistoryItem] {
        var seen=Set<String>(), unique=[HistoryItem]()
        seen.reserveCapacity(items.count)
        unique.reserveCapacity(items.count)
        for var item in items {
            let key=HistoryFavorites.key(item)
            guard seen.insert(key).inserted else{continue}
            item.workKey=key
            unique.append(item)
        }
        return unique
    }

    // Persist the index first. A locked, corrupt or full store must not turn
    // into an empty history, a hidden row or a scheduled snapshot deletion.
    private static func commit(_ items:[HistoryItem],removing:Bool=false)->Bool {
        // The free-space reserve must never prevent an explicit deletion.
        // Even a deletion needs a successful atomic replacement before any
        // snapshot or favorite can be removed.
        guard removing || DownloadBudget.permitsWrite(snapshotBytes,at:Space.root) else{return false}
        do {
            let bytes=try JSONEncoder().encode(items)
            guard removing || (bytes.count<=max(indexGrowthLimit,cached?.data.count ?? 0) &&
                Int64(bytes.count)<=Int64.max-snapshotBytes &&
                DownloadBudget.permitsWrite(Int64(bytes.count)+snapshotBytes,at:Space.root)),
                StorageMaintenance.directory(Space.root),StorageMaintenance.Stamp(path)==observed else{return false}
            try bytes.write(to:path,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            observed=StorageMaintenance.Stamp(path)
            cached=(bytes,items,items)
            return true
        }catch{return false}
    }
    /// Keep every referenced snapshot, including old and unstarred records.
    /// A missing, unreadable, replaced or corrupt index is never an empty list.
    static func maintainSnapshots() {
        guard !Task.isCancelled, StorageMaintenance.directory(Space.root),
              let stamp=StorageMaintenance.Stamp(path),
              let items=mutationLock.withLock({read(.snapshots)}), stamp==StorageMaintenance.Stamp(path)
        else{return}
        var names=Set<String>()
        names.reserveCapacity(items.count)
        for item in items {
            if Task.isCancelled {return}
            names.insert(item.hashKey+".json")
        }
        StorageMaintenance.trimSnapshots(in:details,keeping:names,lock:mutationLock) {
            StorageMaintenance.directory(Space.root) && StorageMaintenance.Stamp(path)==stamp
        }
    }

    private static func removeSnapshot(_ item:HistoryItem) {
        let file=item.snapshotURL
        mutationLock.withLock {
            guard let items=read(.snapshots), !items.contains(where:{$0.id==item.id}),
                  let stamp=StorageMaintenance.Stamp(file) else{return}
            StorageMaintenance.remove(file,ifUnchanged:stamp)
        }
    }

    // Only the latest pending version owns a gallery. A queue of repeated
    // refreshes must not retain or rewrite all of its superseded versions.
    private func saveSnapshot(_ post:Post,replacing prior:HistoryItem?=nil) {
        let key=HistoryFavorites.key(self),version=UUID()
        Self.writing[key]=(version,post)
        Self.snapshotQueue.async {
            guard let latest=Self.mutationLock.withLock({ ()->Post? in
                guard let pending=Self.writing[key],pending.version==version else{return nil}
                return pending.post
            }) else{return}
            defer {
                Self.mutationLock.lock()
                Self.snapshotBytes=0
                if Self.writing[key]?.version==version {Self.writing.removeValue(forKey:key)}
                Self.mutationLock.unlock()
            }
            let file=snapshotURL
            do {
                guard StorageMaintenance.directory(Space.root),
                      DownloadBudget.permitsWrite(0,at:Space.root) else{return}
                let data=try JSONEncoder().encode(latest)
                guard data.count<=StorageMaintenance.snapshotLimit,Self.mutationLock.withLock({
                    guard Self.writing[key]?.version==version,Self.rejected==nil,let index=Self.observed,
                          StorageMaintenance.Stamp(Self.path)==index,
                          DownloadBudget.permitsWrite(Int64(data.count),at:Space.root) else{return false}
                    Self.snapshotBytes=Int64(data.count)
                    return true
                }) else{return}
                try StorageMaintenance.ensureDirectory(Self.details)
                try data.write(to:file,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            }catch{return}
            if let prior,prior.url != url,prior.snapshotURL != file {
                Self.removeSnapshot(prior)
            }
        }
    }

    @discardableResult
    static func setFavorite(_ item:HistoryItem,favorite:Bool)->Bool {
        mutationLock.lock();defer{mutationLock.unlock()}
        guard let previous=read() else{return false}
        let key=HistoryFavorites.key(item)
        var favorites=HistoryFavorites.load()
        if favorite {
            favorites.insert(key)
            if !previous.contains(where:{$0.workKey==key}) {
                var bookmark=item
                bookmark.workKey=key
                bookmark.favoriteOnly=true
                if bookmark.thumb?.isFileURL==true {bookmark.thumb=nil}
                guard commit(previous+[bookmark]) else{return false}
            }
        }else{favorites.remove(key)}
        HistoryFavorites.save(favorites)
        if favorite {
            Space.defaults.removeObject(forKey:item.hiddenKey)
            Space.defaults.removeObject(forKey:"history.hidden."+item.hashKey)
        }
        return true
    }
    func updateSnapshot(_ post:Post) {
        Self.mutationLock.lock();defer{Self.mutationLock.unlock()}
        let key=HistoryFavorites.key(self)
        guard var items=Self.read(),let i=items.firstIndex(where:{$0.workKey==key}),
              items[i].url==url else{return}
        let keys=post.historyKeys, summary=post.summary, cover=post.cover ?? items[i].thumb
        if items[i].mediaKeys != keys || items[i].summary != summary || items[i].thumb != cover {
            items[i].mediaKeys=keys
            items[i].summary=summary
            items[i].thumb=cover
            guard Self.commit(items) else{return}
        }
        items[i].saveSnapshot(post)
    }
    /// One atomic index update for a group of parsed links. The individual
    /// snapshots use the existing serial writer. A preview opened during the
    /// batch may already have a newer dynamic gallery or a user deletion.
    @discardableResult
    static func recordBatch(_ entries:[(post:Post,input:URL)],since start:Date)->Bool {
        guard !entries.isEmpty else{return true}
        mutationLock.lock();defer{mutationLock.unlock()}
        guard let current=read() else{return false}
        let previous=Dictionary(uniqueKeysWithValues:current.map{(HistoryFavorites.key($0),$0)})
        var keys=Set<String>()
        var next=[(HistoryItem,Post,HistoryItem?)]()
        for entry in entries {
            var item=HistoryItem(entry.post)
            let key=HistoryFavorites.key(item)
            let old=previous[key]
            guard (old?.date ?? .distantPast)<start,
                  (item.hiddenBefore ?? .distantPast)<start,keys.insert(key).inserted else{continue}
            item.workKey=key
            let input=entry.input
            if input != item.url,input.scheme=="https",input.path.count>1 || input.query != nil {
                item.inputDigest=digest(input)
            }else{item.inputDigest=old?.inputDigest}
            next.append((item,entry.post,old))
        }
        guard !next.isEmpty else{return true}
        let rows=next.map{$0.0}+current.filter{!keys.contains(HistoryFavorites.key($0))}
        guard commit(rows) else{return false}
        for (item,post,prior) in next {
            item.saveSnapshot(post,replacing:prior)
            if item.hiddenBefore != nil {
                Space.defaults.removeObject(forKey:item.hiddenKey)
                Space.defaults.removeObject(forKey:"history.hidden."+item.hashKey)
            }
        }
        return true
    }

    static func record(_ post:Post,input:URL?=nil){
        mutationLock.lock();defer{mutationLock.unlock()}
        guard var items=read() else{return}
        var item=HistoryItem(post)
        let key=HistoryFavorites.key(item)
        item.workKey=key
        var prior:HistoryItem?
        if let i=items.firstIndex(where:{$0.workKey==key}) {prior=items.remove(at:i)}
        if let input,input != post.source,input.scheme=="https",
           input.path.count>1 || input.query != nil {
            item.inputDigest=digest(input)
        }else{item.inputDigest=prior?.inputDigest}
        items.insert(item,at:0)
        guard commit(items) else{return}
        item.saveSnapshot(post,replacing:prior)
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
        let removed=previous.first{$0.workKey==key} ?? item
        let items=previous.filter{$0.workKey != key}
        if items.count != previous.count && !commit(items,removing:true) {return false}
        HistoryFavorites.save(favorites)
        Space.defaults.set(Date(),forKey:item.hiddenKey)
        writing.removeValue(forKey:key)
        snapshotQueue.async {removeSnapshot(removed)}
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
