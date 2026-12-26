import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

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

    static func legacy() -> Set<String> {
        Set(Space.defaults.stringArray(forKey: storage) ?? [])
    }
    static func load() -> Set<String> { HistoryItem.favoriteKeys() }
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
    var inputDigest:String?=nil
    // Derived once per decoded row.
    var workKey:String?
    var savedSnapshot:String?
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
    var hashKey:String {Self.hexDigest(id)}
    private static let hex = Array("0123456789abcdef".utf8)
    static func hexDigest(_ value: String) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    var snapshotName:String {savedSnapshot ?? hashKey}
    private static var details:URL {Space.root.appendingPathComponent("Details",isDirectory:true)}
    var snapshotURL:URL {Self.details.appendingPathComponent(snapshotName+".json")}
    private var hiddenKey:String {"history.hidden.work."+HistoryFavorites.key(self)}
    var hiddenBefore: Date? { (try? Self.hiddenDates(for: [self])[HistoryFavorites.key(self)]) ?? legacyHidden }
    private var legacyHidden:Date? {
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
              let data=StorageMaintenance.read(snapshotURL,limit:StorageMaintenance.snapshotLimit),
              let raw=HistoryArchive.load(data) else{return nil}
        return try? JSONDecoder().decode(Post.self,from:raw)
    }
    func snapshot() async -> Post? {
        await Task.detached(priority:.userInitiated) {readSnapshot()}.value
    }
    static func digest(_ url:URL)->String {
        Data(SHA256.hash(data:Data(url.absoluteString.utf8))).base64EncodedString()
    }
    static func preview(for input:URL) async -> Post? {
        guard !Task.isCancelled,input.scheme=="https",input.path.count>1 || input.query != nil else{return nil}
        let job=Task.detached(priority:.userInitiated){ ()->Post? in
            let site=Site.detect(input)
            let id=Self.identity(site:site,url:input,title:"")
            let match=try? Self.withDatabase { try $0.lookup(input:input,site:site,id:id) }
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
    static var path: URL { Space.root.appendingPathComponent("history.sqlite") }
    static var legacyPath: URL { Space.root.appendingPathComponent("history.json") }
    static let historyUpdated = Notification.Name("TideBatchHistoryUpdated")
    private static let indexQueue = DispatchQueue(label: "app.raysec.tide.index", qos: .userInitiated)
    private static let snapshotQueue = DispatchQueue(label: "app.raysec.tide.history", qos: .utility)
    private static let mutationLock = NSLock()
    private static var database: HistoryDatabase?

    /// The lock covers only the store and queue ownership. Decoding galleries,
    /// rendering covers and waiting for UI never happen inside it.
    private static func withDatabase<T>(_ body: (HistoryDatabase) throws -> T) throws -> T {
        try mutationLock.withLock {
            if database == nil { database = try HistoryDatabase() }
            guard let database else { throw HistorySQLite.Failure.invalid }
            try database.verifyFile()
            return try body(database)
        }
    }

    private static func report(_ error: Error, fallback: HistoryNotice) {
        if error is CancellationError { return }
        switch error {
        case HistorySQLite.Failure.space: HistoryNotice.space.report()
        case HistorySQLite.Failure.full: HistoryNotice.full.report()
        case HistorySQLite.Failure.invalid, is DecodingError: HistoryNotice.unreadable.report()
        default: fallback.report()
        }
    }

    static func favoriteKeys() -> Set<String> {
        do { return try withDatabase { try $0.favorites() } }
        catch {
            report(error, fallback: .unreadable)
            return HistoryFavorites.legacy()
        }
    }

    static func page(before: HistoryItem?, limit: Int, favoritesOnly: Bool,
                     search: String, excluding: Set<String>) throws -> [HistoryItem] {
        do {
            return try withDatabase {
                try $0.page(before: before, limit: limit, favoritesOnly: favoritesOnly,
                            search: search, excluding: excluding)
            }
        } catch {
            report(error, fallback: .unreadable)
            throw error
        }
    }

    static func records(for keys: Set<String>) throws -> [HistoryItem] {
        guard !keys.isEmpty else { return [] }
        return try withDatabase { try $0.records(keys) }
    }

    static func hiddenDates(for items: [HistoryItem]) throws -> [String: Date] {
        guard !items.isEmpty else { return [:] }
        let keys = Set(items.map(HistoryFavorites.key))
        var dates = try withDatabase { try $0.hiddenDates(keys) }
        for item in items {
            let key = HistoryFavorites.key(item)
            if dates[key] == nil { dates[key] = item.legacyHidden }
        }
        return dates
    }

    /// Full reads are only used by the isolated simulator checks. App screens
    /// use cursor paging, and clipboard previews use the three lookup indexes.
    static func load() -> [HistoryItem] {
        (try? page(before: nil, limit: .max, favoritesOnly: false, search: "", excluding: [])) ?? []
    }

    static func retained(_ items: [HistoryItem], favorites: Set<String>) -> [HistoryItem] {
        var seen = Set<String>()
        return items.compactMap { row in
            var item = row
            let key = HistoryFavorites.key(row)
            guard seen.insert(key).inserted else { return nil }
            item.workKey = key
            return item
        }
    }

    /// First gather names using the covering indexes. A WAL commit need not
    /// change the main file's time or size. Recheck every candidate under a
    /// writer transaction before unlinking, including cross-process writers.
    static func maintainSnapshots() {
        do {
            try Task.checkCancellation()
            try withDatabase { try $0.maintain() }
            try StorageMaintenance.inspectSnapshots(in: details) { candidates in
                let names = candidates.compactMap { $0.pending ? nil : $0.name }
                let used = try withDatabase { try $0.references(names) }
                for candidate in candidates where !used.contains(candidate.name) {
                    try Task.checkCancellation()
                    if candidate.pending {
                        StorageMaintenance.remove(candidate.file, ifUnchanged: candidate.stamp)
                    } else {
                        try unlink(candidate.file, name: candidate.name, stamp: candidate.stamp)
                    }
                }
            }
        } catch {
            // A maintenance pass is optional. Unavailable, busy or corrupt
            // storage grants no permission to discard any snapshot.
        }
    }

    private static func unlink(_ file: URL, name: String, stamp: StorageMaintenance.Stamp) throws {
        try withDatabase { db in
            try db.sql.transaction {
                guard try !db.referenced(name) else { return }
                StorageMaintenance.remove(file, ifUnchanged: stamp)
            }
        }
    }

    /// Called after a successful commit while the connection is still owned.
    /// Superseded submissions never retain their old Post inside closures.
    private func schedule(_ post: Post, version: UUID) {
        let key = HistoryFavorites.key(self)
        Self.writing[key] = (version, post)
        Self.snapshotQueue.async {
            guard let latest = Self.mutationLock.withLock({ () -> Post? in
                guard let pending = Self.writing[key], pending.version == version else { return nil }
                return pending.post
            }) else { return }
            defer {
                Self.mutationLock.withLock {
                    if Self.writing[key]?.version == version { Self.writing.removeValue(forKey: key) }
                }
            }
            do {
                guard StorageMaintenance.directory(Space.root), DownloadBudget.permitsWrite(0, at: Space.root)
                else { throw HistorySQLite.Failure.space }
                let raw = try JSONEncoder().encode(latest)
                guard raw.count <= StorageMaintenance.snapshotLimit else { HistoryNotice.snapshot.report(); return }
                let data = HistoryArchive.store(raw)
                guard DownloadBudget.permitsWrite(Int64(data.count), at: Space.root)
                else { throw HistorySQLite.Failure.space }
                try StorageMaintenance.ensureDirectory(Self.details)
                // Stage the potentially large payload without holding any SQL
                // lock. A final version check and rename publish it together.
                let temp = Self.details.appendingPathComponent(UUID().uuidString + ".pending")
                defer { try? FileManager.default.removeItem(at: temp) }
                #if os(iOS)
                try data.write(to: temp, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try data.write(to: temp, options: .withoutOverwriting)
                #endif
                try Self.withDatabase { db in
                    guard Self.writing[key]?.version == version else { return }
                    try db.sql.transaction {
                        guard try db.isCurrent(key, version: version),
                              StorageMaintenance.directory(Self.details) else { return }
                        try Self.publish(temp, to: snapshotURL)
                    }
                }
            } catch { Self.report(error, fallback: .snapshot) }
        }
    }

    private static func publish(_ temp: URL, to file: URL) throws {
        #if canImport(Darwin)
        guard Darwin.rename(temp.path, file.path) == 0 else { throw POSIXError(.EIO) }
        #else
        try Data(contentsOf: temp, options: .mappedIfSafe).write(to: file, options: .atomic)
        #endif
    }

    private func clearLegacyHidden() {
        if legacyHidden != nil {
            Space.defaults.removeObject(forKey: hiddenKey)
            Space.defaults.removeObject(forKey: "history.hidden." + hashKey)
        }
    }

    @discardableResult
    static func setFavorite(_ item: HistoryItem, favorite: Bool) -> Bool {
        do {
            let key = HistoryFavorites.key(item)
            try withDatabase { db in
                try db.write(removing: !favorite) {
                    if favorite, try db.item(key) == nil {
                        var bookmark = item
                        bookmark.workKey = key
                        bookmark.favoriteOnly = true
                        if bookmark.thumb?.isFileURL == true { bookmark.thumb = nil }
                        var budget: Int64 = 0
                        try db.upsert(bookmark, version: UUID(), budget: &budget)
                    }
                    try db.favorite(key, enabled: favorite)
                }
                if favorite { item.clearLegacyHidden() }
            }
            return true
        } catch { report(error, fallback: .favorite); return false }
    }

    func updateSnapshot(_ post: Post) {
        do {
            let key = HistoryFavorites.key(self), version = UUID()
            try Self.withDatabase { db in
                let item = try db.write { () -> HistoryItem? in
                    guard var item = try db.item(key), item.url == url else { return nil }
                    item.mediaKeys = post.historyKeys
                    item.summary = post.summary
                    item.thumb = post.cover ?? item.thumb
                    var budget: Int64 = 0
                    try db.upsert(item, version: version, budget: &budget)
                    return item
                }
                item?.schedule(post, version: version)
            }
        } catch { Self.report(error, fallback: .record) }
    }

    func updateSnapshotAsync(_ post: Post) async {
        await withCheckedContinuation { continuation in
            Self.indexQueue.async {
                updateSnapshot(post)
                continuation.resume()
            }
        }
    }

    /// Do not revive items the user deleted during a long batch preview.
    /// The same transaction handles ordinary single-record inserts.
    private static func persist(_ entries: [(post: Post, input: URL?)], since start: Date?) -> Bool {
        guard !entries.isEmpty else { return true }
        do {
            try withDatabase { db in
                var next: [(HistoryItem, Post, UUID)] = []
                try db.write {
                    var keys = Set<String>(), budget: Int64 = 0
                    for entry in entries {
                        var item = HistoryItem(entry.post)
                        let key = HistoryFavorites.key(item)
                        guard keys.insert(key).inserted else { continue }
                        let prior = try db.item(key)
                        if let start {
                            guard (prior?.date ?? .distantPast) < start else { continue }
                            let hidden = try db.sql.int("SELECT EXISTS(SELECT 1 FROM hidden WHERE key=? AND until>=?)",
                                                        [.text(key), .real(start.timeIntervalSinceReferenceDate)])
                            guard hidden == 0, (item.legacyHidden ?? .distantPast) < start else { continue }
                        }
                        item.workKey = key
                        // Signed URL changes must not orphan the only copy of
                        // a caption if the next asynchronous publication fails.
                        item.savedSnapshot = prior?.snapshotName
                        if prior == nil, try db.referenced(item.snapshotName) {
                            item.savedSnapshot = hexDigest("work:" + key)
                        }
                        if let input = entry.input, input != item.url, input.scheme == "https",
                           input.path.count > 1 || input.query != nil {
                            item.inputDigest = digest(input)
                        } else { item.inputDigest = prior?.inputDigest }
                        let version = UUID()
                        try db.upsert(item, version: version, budget: &budget)
                        next.append((item, entry.post, version))
                    }
                }
                for (item, post, version) in next {
                    item.clearLegacyHidden()
                    item.schedule(post, version: version)
                }
            }
            return true
        } catch { report(error, fallback: .record); return false }
    }

    @discardableResult
    static func recordBatch(_ entries: [(post: Post, input: URL)], since start: Date) -> Bool {
        persist(entries.map { ($0.post, Optional($0.input)) }, since: start)
    }

    static func record(_ post: Post, input: URL? = nil) {
        _ = persist([(post, input)], since: nil)
    }

    static func enqueue(_ post: Post, input: URL? = nil) {
        let requested = Date()
        indexQueue.async {
            if persist([(post, input)], since: requested) {
                DispatchQueue.main.async { NotificationCenter.default.post(name: historyUpdated, object: nil) }
            }
        }
    }

    static func recordAsync(_ post: Post, input: URL?) async {
        await withCheckedContinuation { continuation in
            indexQueue.async {
                record(post, input: input)
                continuation.resume()
            }
        }
    }

    @discardableResult
    static func remove(_ item: HistoryItem) -> Bool {
        do {
            let key = HistoryFavorites.key(item)
            try withDatabase { db in
                let name = try db.write(removing: true) {
                    let snapshot = try db.sql.first("SELECT snapshot FROM works WHERE key=?", [.text(key)])
                    try db.remove(key)
                    return snapshot
                }
                writing.removeValue(forKey: key)
                if let name, StorageMaintenance.digest(name) {
                    let file = details.appendingPathComponent(name + ".json")
                    if let stamp = StorageMaintenance.Stamp(file) {
                        snapshotQueue.async { try? unlink(file, name: name, stamp: stamp) }
                    }
                }
            }
            return true
        } catch { report(error, fallback: .record); return false }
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
    static func joined(records:[HistoryItem],transfers:[Transfer],hiddenDates:[String:Date]?=nil)->[HistoryEntry] {
        var entries=[String:HistoryEntry]()
        for record in records {
            let key=HistoryFavorites.key(record)
            if entries[key]==nil {entries[key]=HistoryEntry(record:record,files:[])}
        }
        for item in Transfer.deduplicated(transfers.filter{$0.phase == .finished}) {
            let record=HistoryItem(item)
            let key=HistoryFavorites.key(record)
            if entries[key]==nil {
                let hidden=hiddenDates == nil ? record.hiddenBefore:hiddenDates?[key]
                if let hidden,hidden>=item.created {continue}
                entries[key]=HistoryEntry(record:record,files:[])
            }
            entries[key]?.files.append(item)
        }
        return entries.values.sorted{$0.date>$1.date}
    }
}
