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
    // One CDN endpoint may serve multiple files. Keep content selectors,
    // ignoring the choice of mirror, rotating credentials and tracking data.
    private static let mediaSelectors: Set<String> = [
        "id", "key", "file", "file_id", "fileid", "item_id", "video_id", "videoid", "vid",
        "media_id", "image_id", "pic_id", "photo_id", "asset_id", "resource_id", "object_id",
        "cid", "part", "index", "page", "path", "src", "url", "v"
    ]
    static func mediaSelector(_ url: URL) -> String {
        guard url.query != nil, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return "" }
        let keys = items.filter { mediaSelectors.contains($0.name.lowercased()) && $0.value?.isEmpty == false }
        guard !keys.isEmpty else { return "" }
        var parts = URLComponents()
        parts.queryItems = keys.sorted { $0.name < $1.name }
        return "?" + (parts.percentEncodedQuery ?? "")
    }
    // ShareLinks keeps hash-router locations. A normal anchor still
    // points into the same document and must not create a second entry.
    static func isRoute(_ fragment: String?) -> Bool {
        fragment?.hasPrefix("/") == true || fragment?.hasPrefix("!") == true
    }
    static func routed(_ url: URL) -> Bool {
        guard url.fragment != nil else { return false }
        return isRoute(URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment)
    }
    static func key(_ record: HistoryItem) -> String {
        record.workKey ?? derivedKey(record, includingRoute: true)
    }
    static func derivedKey(_ record: HistoryItem, includingRoute: Bool) -> String {
        // Reuse platform IDs (including Bilibili's part number). Only store a
        // digest, never titles, signed links or account data in preferences.
        let url = record.url
        guard !url.isFileURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return record.hashKey }
        if !includingRoute || record.site != .web || !isRoute(parts.fragment) { parts.fragment = nil }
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
    func historyKey(site:Site, includingSelectors:Bool = true)->String {
        if kind == .video {
            guard let group=videoGroup else{return "video"}
            return "clip:"+Data(SHA256.hash(data:Data(group.utf8)).prefix(16)).base64EncodedString()
        }
        let uri=photoSource ?? urls.first
        let path:String
        if !key.isEmpty {path=key}
        else if site == .web {path=uri?.absoluteString ?? id.uuidString}
        else if let uri {
            path=uri.path.trimmingCharacters(in:CharacterSet(charactersIn:"/")) +
                (includingSelectors ? HistoryFavorites.mediaSelector(uri) : "")
        } else {path=id.uuidString}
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
        let record=HistoryItem(self)
        // Match the same normalized work as the batch picker. A host root
        // may have only a title, and a signed page can rotate its credentials.
        let post = site == .web && !record.url.isFileURL ? HistoryFavorites.key(record) : record.id
        let sound=item.audio.first?.lastPathComponent ?? ""
        let base=item.urls.first
        var media=item.key.isEmpty ? (base?.path ?? ""):item.key
        if item.kind == .video && [.bili,.youtube,.douyin].contains(site) {
            media=[String(item.w),String(item.h),item.fpsLabel,item.codec ?? "",item.tag,String(item.rate),sound].joined(separator:"-")
        } else if site == .web && item.key.isEmpty {
            media=base?.absoluteString ?? ""
            if let stream=item.stream {media+="|"+stream.rendition}
        } else if item.key.isEmpty, (item.kind == .video || item.codec == nil), let base {
            media += HistoryFavorites.mediaSelector(base)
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
    var snapshotName:String {
        if let savedSnapshot { return savedSnapshot }
        if site == .web, HistoryFavorites.routed(url) {
            return Self.hexDigest("work:" + HistoryFavorites.key(self))
        }
        return hashKey
    }
    private static var details:URL {Space.root.appendingPathComponent("Details",isDirectory:true)}
    var snapshotURL:URL {Self.details.appendingPathComponent(snapshotName+".json")}
    private var hiddenKey:String {"history.hidden.work."+HistoryFavorites.key(self)}
    var hiddenBefore: Date? { (try? Self.hiddenDates(for: [self])[HistoryFavorites.key(self)]) ?? legacyHidden }
    var legacyHidden:Date? {
        (Space.defaults.object(forKey:hiddenKey) as? Date)
            ?? (Space.defaults.object(forKey:"history.hidden."+hashKey) as? Date)
    }
    // A newly published index may be visible before its snapshot reaches
    // disk. Give readers the most recent value during that interval.
    private static var writing = [String: DetailJob]()
    func pendingSnapshot()->Post? {
        let key=HistoryFavorites.key(self)
        Self.mutationLock.lock();defer{Self.mutationLock.unlock()}
        guard let job = Self.writing[key],
              (try? Self.database?.isCurrent(key, version: job.version)) == true else { return nil }
        return job.post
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
    // Older web snapshots could share a name at a host root or across
    // hash routes. Never present another work's title, image or caption.
    func matchesSnapshot(source: URL, site storedSite: Site) -> Bool {
        guard site == storedSite else { return false }
        guard site == .web, !url.isFileURL, url != source else { return true }
        var candidate = self
        candidate.url = source
        return HistoryFavorites.key(candidate) == HistoryFavorites.key(self)
    }
    func readSnapshot()->Post? {
        if let queued=pendingSnapshot() {return queued}
        guard StorageMaintenance.directory(Space.root),
              let data=StorageMaintenance.read(snapshotURL,limit:StorageMaintenance.snapshotLimit),
              let raw=HistoryArchive.load(data) else{return nil}
        guard let post = try? JSONDecoder().decode(Post.self,from:raw) else { return nil }
        return matchesSnapshot(source: post.source, site: post.site) ? post : nil
    }
    func snapshot() async -> Post? {
        await Task.detached(priority:.userInitiated) {readSnapshot()}.value
    }
    static func digest(_ url:URL)->String {
        Data(SHA256.hash(data:Data(url.absoluteString.utf8))).base64EncodedString()
    }
    static func preview(for input:URL) async -> Post? {
        guard !Task.isCancelled,input.scheme=="https",
              input.path.count>1 || input.query != nil || HistoryFavorites.routed(input) else{return nil}
        let job=Task.detached(priority:.userInitiated){ ()->Post? in
            let site=Site.detect(input)
            let id=Self.identity(site:site,url:input,title:"")
            let match=try? Self.withDatabase(whenEmpty: { nil }) { try $0.lookup(input:input,site:site,id:id) }
            guard !Task.isCancelled,let match,let post=match.readSnapshot(),!post.needsRedMediaRefresh,!post.images.isEmpty || !post.videos.isEmpty,
                  HistoryFavorites.key(HistoryItem(post))==HistoryFavorites.key(match) else{return nil}
            return post
        }
        return await withTaskCancellationHandler {
            let post=await job.value
            return Task.isCancelled ? nil:post
        } onCancel:{job.cancel()}
    }
    private init(lookup post: Post) {
        url = post.source
        title = post.title
        site = post.site
        summary = ""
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
    #if MAIN_APP
    static func waitForIndex() async {
        await withCheckedContinuation { continuation in
            indexQueue.async { continuation.resume() }
        }
    }
    #endif
    private static let snapshotQueue = DispatchQueue(label: "app.raysec.tide.history", qos: .utility)
    private static let mutationLock = NSLock()
    private static var database: HistoryDatabase?

    // data_version only compares reads on the same connection and excludes
    // that connection's own writes. total_changes covers those as well.
    private struct PageVersion: Equatable {
        let external: Int64
        let local: Int64
        init(_ db: HistoryDatabase) throws {
            external = try db.sql.int("PRAGMA data_version")
            local = try db.sql.int("SELECT total_changes()")
        }
    }

    private struct FirstPage {
        weak var owner: HistoryDatabase?
        let version: PageVersion
        let rows: [HistoryItem]
    }

    // The main actor only reserves or revokes a ticket. Never acquire
    // mutationLock, open SQLite or wait for a migrating worker on that actor.
    private static let pageLock = NSLock()
    private static var pageTicket: UUID?
    private static var firstPage: FirstPage?
    private static let firstWindow = 51 // 50 visible rows and one lookahead.

    static func warmFirstPage(_ ticket: UUID) -> Task<Void, Never>? {
        guard pageLock.withLock({
            guard pageTicket == nil else { return false }
            pageTicket = ticket
            return true
        }) else { return nil }
        return Task.detached(priority: .utility) {
            defer {
                pageLock.withLock {
                    if pageTicket == ticket && firstPage == nil { pageTicket = nil }
                }
            }
            // A tap joins the regular serialized database access, including
            // an ongoing first import. It never cancels the import to restart it.
            guard !Task.isCancelled, pageLock.withLock({ pageTicket == ticket }) else { return }
            try? withDatabase(whenEmpty: { () }) { db in
                guard !Task.isCancelled, pageLock.withLock({ pageTicket == ticket }) else { return }
                let version = try PageVersion(db)
                let rows: [HistoryItem] = try db.sql.transaction(write: false) {
                    // An old, valid history can have exceptionally large rows.
                    // Size just this window in the same snapshot before decoding.
                    let bytes = try db.sql.int("""
                        SELECT coalesce(sum(n),0) FROM (
                            SELECT length(payload) AS n FROM works
                            ORDER BY updated DESC,key DESC LIMIT \(firstWindow))
                        """)
                    guard bytes > 0, bytes <= 1024 * 1024 else { return [] }
                    return try db.page(before: nil, limit: firstWindow, favoritesOnly: false,
                                       search: "", excluding: [], strict: true)
                }
                // Check after ending the read transaction. A writer in the
                // other process could have committed during the snapshot.
                guard !rows.isEmpty, !Task.isCancelled, try PageVersion(db) == version else { return }
                pageLock.withLock {
                    if pageTicket == ticket { firstPage = FirstPage(owner: db, version: version, rows: rows) }
                }
            }
        }
    }

    static func discardFirstPage(_ ticket: UUID) {
        pageLock.withLock {
            guard pageTicket == ticket else { return }
            pageTicket = nil
            firstPage = nil
        }
    }

    private static func takeFirstPage(_ db: HistoryDatabase, excluding: Set<String>) throws -> [HistoryItem]? {
        let seed = pageLock.withLock {
            defer { pageTicket = nil; firstPage = nil }
            return firstPage
        }
        guard let seed, seed.owner === db, (try? PageVersion(db)) == seed.version else { return nil }
        var rows = seed.rows.filter { !excluding.contains(HistoryFavorites.key($0)) }
        if rows.count < firstWindow, seed.rows.count == firstWindow {
            // Resume at the last row *read*, even when the local download
            // projection excludes that row from the plain history stream.
            rows += try db.page(before: seed.rows.last, limit: firstWindow - rows.count,
                                favoritesOnly: false, search: "", excluding: excluding)
        }
        try Task.checkCancellation()
        guard (try? PageVersion(db)) == seed.version else { return nil }
        try db.verifyFile()
        return rows
    }

    /// The lock covers only the store and queue ownership. Decoding galleries,
    /// rendering covers and waiting for UI never happen inside it.
    private static func withDatabase<T>(whenEmpty empty: (() -> T)? = nil,
                                        _ body: (HistoryDatabase) throws -> T) throws -> T {
        try mutationLock.withLock {
            if let database {
                try database.verifyFile()
                return try body(database)
            }
            if let empty, try !HistoryDatabase.hasInput() { return empty() }
            let opened = try HistoryDatabase()
            database = opened
            return try body(opened)
        }
    }

    /// A legacy message may predate the container path fix. Check once per
    /// visible load, off the UI thread. Never create a library for this check.
    /// The empty transaction exercises file, space and writer admission without
    /// changing a record, replaying an old operation or growing the journal.
    static func checkLegacyNotice() {
        guard HistoryNotice.current == .legacyRecord else { return }
        indexQueue.async {
            guard HistoryNotice.current == .legacyRecord else { return }
            do {
                let writable = try withDatabase(whenEmpty: { false }) { db in
                    try db.write { true }
                }
                if writable { HistoryNotice.dismiss(.legacyRecord) }
            } catch {
                // A real failure stays visible. Never turn a probe into a new alert.
            }
        }
    }

    private static func report(_ error: Error, fallback: HistoryNotice) {
        if error is CancellationError { return }
        switch error {
        case HistorySQLite.Failure.space: HistoryNotice.space.report()
        case HistorySQLite.Failure.full: HistoryNotice.full.report()
        case HistorySQLite.Failure.invalid, is DecodingError: HistoryNotice.unreadable.report()
        case let failure as HistorySQLite.Failure:
            #if os(iOS)
            if case .sqlite(let code) = failure {
                DiagnosticLog.record(.operationError, code: Int(code),
                    fields: ["operation": "history." + fallback.rawValue])
            }
            #endif
            if fallback == .record && failure.isBusy { HistoryNotice.busy.report() }
            else { fallback.report() }
        default: fallback.report()
        }
    }

    static func favoriteKeysForReading() throws -> Set<String> {
        try withDatabase(whenEmpty: HistoryFavorites.legacy) { try $0.favorites() }
    }

    static func favoriteKeys() -> Set<String> {
        do { return try favoriteKeysForReading() }
        catch {
            report(error, fallback: .unreadable)
            return HistoryFavorites.legacy()
        }
    }

    static func page(before: HistoryItem?, limit: Int, favoritesOnly: Bool,
                     search: String, excluding: Set<String>) throws -> [HistoryItem] {
        // A speculative read must not overwrite an unrelated write warning.
        // HistoryFeed presents and retries a failed user-requested page.
        try withDatabase(whenEmpty: { [] }) { db in
            if before == nil, limit == firstWindow, !favoritesOnly, search.isEmpty,
               let rows = try takeFirstPage(db, excluding: excluding) { return rows }
            return try db.page(before: before, limit: limit, favoritesOnly: favoritesOnly,
                               search: search, excluding: excluding)
        }
    }

    static func records(for keys: Set<String>) throws -> [HistoryItem] {
        guard !keys.isEmpty else { return [] }
        return try withDatabase(whenEmpty: { [] }) { try $0.records(keys) }
    }

    static func hiddenDates(for items: [HistoryItem]) throws -> [String: Date] {
        guard !items.isEmpty else { return [:] }
        let keys = Set(items.map(HistoryFavorites.key))
        var dates = try withDatabase(whenEmpty: { [:] }) { try $0.hiddenDates(keys) }
        for item in items {
            let key = HistoryFavorites.key(item)
            if dates[key] == nil { dates[key] = item.legacyHidden }
        }
        return dates
    }

    /// Full reads are only used by the isolated simulator checks. App screens
    /// use cursor paging, and clipboard previews use the three lookup indexes.
    static func load() -> [HistoryItem] {
        do { return try page(before: nil, limit: .max, favoritesOnly: false, search: "", excluding: []) }
        catch {
            report(error, fallback: .unreadable)
            return []
        }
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

    private static let maintenanceLock = NSLock()

    /// First gather names using the covering indexes. A WAL commit need not
    /// change the main file's time or size. Recheck every candidate under a
    /// writer transaction before unlinking, including cross-process writers.
    static func maintainSnapshots() {
        guard maintenanceLock.try() else { return }
        defer { maintenanceLock.unlock() }
        do {
            try Task.checkCancellation()
            // Use a short-lived, independently verified connection so the
            // backup scan cannot hold the UI's connection or mutation lock.
            guard mutationLock.try() else { return }
            let owner = database
            mutationLock.unlock()
            let store = try HistoryDatabase(maintenanceOnly: true)
            if let owner, !store.sameStore(as: owner) { return }
            try store.maintain()
            try StorageMaintenance.inspectSnapshots(in: details) { candidates in
                try store.verifyFile()
                let names = candidates.compactMap { $0.pending ? nil : $0.name }
                let used = try store.references(names)
                for candidate in candidates where !used.contains(candidate.name) {
                    try Task.checkCancellation()
                    if candidate.pending {
                        StorageMaintenance.remove(candidate.file, ifUnchanged: candidate.stamp)
                    } else {
                        try unlink(candidate.file, name: candidate.name, stamp: candidate.stamp, using: store)
                    }
                }
            }
        } catch {
            // A maintenance pass is optional. Unavailable, busy or corrupt
            // storage grants no permission to discard any snapshot.
        }
    }

    private static func unlink(_ file: URL, name: String, stamp: StorageMaintenance.Stamp,
                               using store: HistoryDatabase? = nil) throws {
        func remove(_ db: HistoryDatabase) throws {
            try db.sql.transaction {
                try db.verifyFile()
                guard try !db.referenced(name) else { return }
                if StorageMaintenance.remove(file, ifUnchanged: stamp) { try db.forgetDetail(name) }
            }
        }
        if let store { try remove(store) }
        else { try withDatabase(remove) }
    }

    /// Estimate retained Swift objects without allocating another encoded copy.
    /// Limit queued work as well as bytes. A large gallery or an overloaded
    /// queue falls back to the current background writer, never a dropped post.
    #if MAIN_APP
    private static let pendingLimit = 16 * 1024 * 1024
    #else
    private static let pendingLimit = 8 * 1024 * 1024
    #endif
    // Web scans retain a continuation and seen-URL sets that are not part
    // of Codable. A saved detail never needs to pin those temporary objects.
    private static func archiveContent(_ post: Post) -> Post {
        guard var info = post.webScan else { return post }
        info.pending = []
        info.deferred = []
        info.rejected = []
        info.fetched = []
        var copy = post
        copy.webScan = info
        return copy
    }

    private static func cost(_ post: Post, foreground: Bool = false) -> Int {
        let text = post.title.utf8.count + post.text.utf8.count + post.author.utf8.count
        let media = post.images.count + post.videos.count
        let related = post.webScan?.related ?? []
        // Never traverse an entire large album on the main thread. Give it
        // one exclusive slot until the serial index worker picks it up.
        if foreground && (media > 128 || related.count > 128) { return pendingLimit + 1 }
        var size = text + 1024 + media * max(512, MemoryLayout<Resource>.stride)
        var links = 0
        func add(_ url: URL?) {
            guard let url else { return }
            size += 128 + url.absoluteString.utf8.count
            links += 1
        }
        func addAll(_ urls: [URL]) {
            if foreground && links + urls.count > 512 { size = pendingLimit + 1; return }
            for url in urls {
                if size > pendingLimit { return }
                add(url)
            }
        }
        add(post.source)
        add(post.avatar)
        add(post.webScan?.linkedGallery)
        addAll(related)
        size += post.warning?.utf8.count ?? 0
        for list in [post.images, post.videos] {
            for media in list {
                if size > pendingLimit { return size }
                addAll(media.urls)
                addAll(media.audio)
                addAll(media.motion)
                add(media.preview)
                add(media.photoSource)
                add(media.redLimited?.preview)
                add(media.redLimited?.watermarked)
                add(media.stream?.master)
                add(media.stream?.audio)
                size += (media.stream?.videoID?.utf8.count ?? 0) + (media.stream?.audioID?.utf8.count ?? 0)
                size += media.key.utf8.count + media.tag.utf8.count
                size += (media.codec?.utf8.count ?? 0) + (media.videoGroup?.utf8.count ?? 0)
                if foreground && media.sounds.count > 64 { return pendingLimit + 1 }
                for track in media.sounds {
                    if size > pendingLimit { return size }
                    size += track.title.utf8.count + 64
                    addAll(track.urls)
                }
            }
        }
        return size
    }

    private struct DetailJob {
        let item: HistoryItem
        let post: Post
        let version: UUID
        let cost: Int
    }
    private static let publishLock = NSLock()
    private static var pendingCost = 0
    private static var workers = Set<String>()

    // The caller has the store lock. Coalesce by logical work so a long
    // refresh burst cannot keep hundreds of superseded galleries alive.
    private func schedule(_ post: Post, version: UUID) -> DetailJob? {
        let key = HistoryFavorites.key(self)
        let job = DetailJob(item: self, post: Self.archiveContent(post), version: version, cost: Self.cost(post))
        Self.releasePending(key)
        guard Self.writing.count < 128, job.cost <= Self.pendingLimit - Self.pendingCost else {
            return job
        }
        Self.writing[key] = job
        Self.pendingCost += job.cost
        if Self.workers.insert(key).inserted {
            Self.snapshotQueue.async { Self.flush(key) }
        }
        return nil
    }

    private static func releasePending(_ key: String) {
        if let old = writing.removeValue(forKey: key) { pendingCost -= old.cost }
    }

    private static func flush(_ key: String) {
        // A refresh arriving during an encode replaces the queued value. The
        // same worker consumes that value before relinquishing ownership.
        while let job = mutationLock.withLock({ () -> DetailJob? in
            if let job = writing[key] { return job }
            workers.remove(key)
            return nil
        }) {
            save(job)
            mutationLock.withLock {
                if writing[key]?.version == job.version { releasePending(key) }
            }
        }
    }

    private static func save(_ job: DetailJob) {
        let key = HistoryFavorites.key(job.item), version = job.version
        // Do not hold a SQLite lock while waiting for the compression worker.
        publishLock.lock()
        defer { publishLock.unlock() }
        do {
            guard try withDatabase({ try $0.isCurrent(key, version: version) }) else { return }
            guard StorageMaintenance.directory(Space.root), DownloadBudget.permitsWrite(0, at: Space.root)
            else { throw HistorySQLite.Failure.space }
            let latest = job.post
            let raw = try JSONEncoder().encode(latest)
            guard raw.count <= StorageMaintenance.snapshotLimit else { HistoryNotice.snapshot.report(); return }
            let data = HistoryArchive.store(raw)
            let limit = StorageMaintenance.cacheAllowance(free: DownloadBudget.freeBytes(at: Space.root),
                                                           reserve: DownloadBudget.reserve, divisor: 16)
            guard Int64(max(32768, data.count)) <= limit else {
                if latest.hasCaption { HistoryNotice.snapshot.report() }
                return
            }
            // Encoding can race a delete or an updated version in either
            // process. Recheck before any large temporary file is written.
            guard try withDatabase({ try $0.isCurrent(key, version: version) }) else { return }
            guard DownloadBudget.permitsWrite(Int64(data.count), at: Space.root)
            else { throw HistorySQLite.Failure.space }
            try StorageMaintenance.ensureDirectory(details)
            let temp = details.appendingPathComponent(UUID().uuidString + ".pending")
            defer { try? FileManager.default.removeItem(at: temp) }
            #if os(iOS)
            try data.write(to: temp, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: temp, options: .withoutOverwriting)
            #endif
            let saved = try withDatabase { db in
                try db.write(retryWriter: true) {
                    guard try db.isCurrent(key, version: version),
                          StorageMaintenance.directory(details) else { return true }
                    let file = job.item.snapshotURL
                    return try db.publishDetail(file, key: key, bytes: data.count,
                                                hasCaption: latest.hasCaption, limit: limit) {
                        try publish(temp, to: file)
                    }
                }
            }
            if !saved && latest.hasCaption { HistoryNotice.snapshot.report() }
        } catch { report(error, fallback: .snapshot) }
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
            let overflow = try Self.withDatabase { db in
                let item = try db.write { () -> HistoryItem? in
                    guard var item = try db.item(key), item.url == url else { return nil }
                    item.mediaKeys = post.historyKeys
                    item.summary = post.summary
                    item.thumb = post.cover ?? item.thumb
                    var budget: Int64 = 0
                    try db.upsert(item, version: version, budget: &budget)
                    return item
                }
                return item?.schedule(post, version: version)
            }
            if let overflow { Self.save(overflow) }
        } catch { Self.report(error, fallback: .snapshot) }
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
    private enum Outcome { case saved, skipped, failed }
    private static func persist(_ entries: [(post: Post, input: URL?)], since start: Date?,
                                requestedAt: Date? = nil) -> Outcome {
        guard !entries.isEmpty else { return .skipped }
        do {
            var overflow = [DetailJob]()
            let changed = try withDatabase { db in
                var next: [(HistoryItem, Post, UUID)] = []
                try db.write(retryWriter: true) {
                    var keys = Set<String>(), budget: Int64 = 0
                    for entry in entries {
                        var item = HistoryItem(entry.post)
                        if let requestedAt { item.date = requestedAt }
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
                           input.path.count > 1 || input.query != nil || HistoryFavorites.routed(input) {
                            item.inputDigest = digest(input)
                        } else { item.inputDigest = prior?.inputDigest }
                        let version = UUID()
                        try db.upsert(item, version: version, budget: &budget)
                        next.append((item, entry.post, version))
                    }
                }
                if !next.isEmpty { HistoryNotice.didSaveRecord() }
                for (item, post, version) in next {
                    item.clearLegacyHidden()
                    if let job = item.schedule(post, version: version) { overflow.append(job) }
                }
                return !next.isEmpty
            }
            for job in overflow { save(job) }
            return changed ? .saved : .skipped
        } catch { report(error, fallback: .record); return .failed }
    }

    @discardableResult
    static func recordBatch(_ entries: [(post: Post, input: URL)], since start: Date) -> Bool {
        persist(entries.map { ($0.post, Optional($0.input)) }, since: start) != .failed
    }

    static func record(_ post: Post, input: URL? = nil) {
        _ = persist([(post, input)], since: nil)
    }

    private struct Submission {
        let post: Post
        let input: URL?
        let requested: Date
        let cost: Int
    }

    // The main thread never waits on the migration lock. A second preview
    // of the same work replaces the pending submission before it hits disk.
    private static let submissionLock = NSLock()
    private static var submissions = [String: Submission]()
    private static var submittedCost = 0

    static func enqueue(_ post: Post, input: URL? = nil) {
        let key = HistoryFavorites.key(HistoryItem(lookup: post))
        let cost = cost(post, foreground: true) + (input?.absoluteString.utf8.count ?? 0)
        submissionLock.withLock {
            let older = submissions[key]
            // Allow one large post to progress by itself. Every other queued
            // preview shares a finite budget and reports pressure to the user.
            let otherCost = submittedCost - (older?.cost ?? 0)
            guard otherCost == 0 || (cost <= pendingLimit - otherCost &&
                    (older != nil || submissions.count < 128)) else {
                HistoryNotice.full.report()
                return
            }
            submissions[key] = Submission(post: archiveContent(post), input: input ?? older?.input, requested: Date(), cost: cost)
            submittedCost = otherCost + cost
            guard older == nil else { return }
            indexQueue.async {
                guard let request = submissionLock.withLock({ () -> Submission? in
                    guard let request = submissions.removeValue(forKey: key) else { return nil }
                    submittedCost -= request.cost
                    return request
                }) else { return }
                let state = persist([(request.post, request.input)], since: request.requested,
                                    requestedAt: request.requested)
                if state == .saved {
                    DispatchQueue.main.async { NotificationCenter.default.post(name: historyUpdated, object: nil) }
                }
            }
        }
    }

    static func recordAsync(_ post: Post, input: URL?) async {
        let requested = Date()
        await withCheckedContinuation { continuation in
            indexQueue.async {
                _ = persist([(post, input)], since: requested, requestedAt: requested)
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
                HistoryNotice.dismiss(.removal)
                releasePending(key)
                if let name, StorageMaintenance.digest(name) {
                    let file = details.appendingPathComponent(name + ".json")
                    if let stamp = StorageMaintenance.Stamp(file) {
                        snapshotQueue.async { try? unlink(file, name: name, stamp: stamp) }
                    }
                }
            }
            return true
        } catch { report(error, fallback: .removal); return false }
    }
}

struct HistoryEntry:Identifiable {
    let record:HistoryItem
    var files:[Transfer]
    var id:String {HistoryFavorites.key(record)}
    var date:Date {max(record.date,files.first?.created ?? .distantPast)}
    func coverage(keys:Set<String>?=nil)->DownloadCoverage {
        if let expected=keys ?? record.mediaKeys,!expected.isEmpty {
            var matches=Set<String>()
            for row in files where row.phase == .finished {
                let key=row.asset.historyKey(site:row.site)
                if expected.contains(key) {matches.insert(key)}
                else if row.site != .web, row.asset.kind != .video, row.asset.key.isEmpty,
                        (row.asset.photoSource ?? row.asset.urls.first)?.query != nil {
                    // Older records only stored a path. Never count one item twice.
                    let legacy=row.asset.historyKey(site:row.site,includingSelectors:false)
                    if expected.contains(legacy) {matches.insert(legacy)}
                }
            }
            return DownloadCoverage(completed:matches.count,total:expected.count)
        }
        let delivered=Set(files.filter{$0.phase == .finished}.map{$0.asset.historyKey(site:$0.site)})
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
