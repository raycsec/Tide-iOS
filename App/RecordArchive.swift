import Foundation
import CryptoKit

// This is a data interchange format, never a SQLite database or a task
// manifest. Explicit fields keep newly added Transfer properties private.
enum RecordArchive {
    enum Failure: Error { case invalid, tooLarge, empty, occupied, space }
    struct Totals: Equatable, Sendable {
        var history = 0
        var favorites = 0
        var downloads = 0
        var cookies = 0
        var count: Int { history + downloads }
        mutating func add(_ entry: Entry) {
            switch entry {
            case .history(let row):
                history += 1
                if row.favorite { favorites += 1 }
            case .download: downloads += 1
            }
        }
    }

    // Preserve work selectors and routed URLs, drop temporary signatures,
    // tracking parameters, credentials and device-local URLs.
    static func link(_ original: URL?) -> URL? {
        guard let original, var parts = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        parts.scheme = "https"
        parts.user = nil
        parts.password = nil
        if let query = parts.queryItems {
            let safe = query.filter { pair in
                let name = pair.name.lowercased()
                if ["sig","sign","expires","expire","authkey","deadline","wssecret","wstime","policy","key-pair-id",
                    "xsec_source","x-expires","sid","ticket","code_verifier","password","passwd","apikey","api_key"].contains(name) {
                    return false
                }
                return !["token","secret","signature","auth","session","cookie","credential"].contains(where: { name.contains($0) })
                    && !["utm_", "x-amz-", "x-goog-"].contains(where: { name.hasPrefix($0) })
            }
            parts.queryItems = safe.isEmpty ? nil : safe
        }
        if let fragment = parts.fragment {
            parts.fragment = HistoryFavorites.isRoute(fragment) ? String(fragment.prefix { $0 != "?" }) : nil
        }
        guard let url = parts.url, WebLink.isPublic(url) else { return nil }
        return url
    }
    private static func valid(_ url: URL?, title: String, date: Date) -> Bool {
        guard date.timeIntervalSince1970.isFinite, (0...253402300799).contains(date.timeIntervalSince1970),
              title.utf8.count <= 131072 else { return false }
        guard let url else { return true }
        return url.baseURL == nil && link(url) == url
    }

    struct Work: Codable {
        let source: URL?
        let title: String
        let site: Site
        let summary: String
        let date: Date
        let mediaKeys: Set<String>?
        let favorite: Bool
        let favoriteOnly: Bool?

        init(_ item: HistoryItem, favorite: Bool) {
            source = link(item.url)
            title = item.title
            site = item.site
            summary = item.summary
            date = item.date
            mediaKeys = item.mediaKeys
            self.favorite = favorite
            favoriteOnly = item.favoriteOnly
        }

        func validate() throws {
            guard valid(source, title: title, date: date), summary.utf8.count <= 131072,
                  (mediaKeys?.count ?? 0) <= 16384,
                  mediaKeys?.allSatisfy({ $0.utf8.count <= 192 }) != false else { throw Failure.invalid }
        }
        var record: HistoryItem {
            // A local-only bookmark must never resolve to a file supplied by
            // a backup. A fixed placeholder keeps the title-based identity.
            let post = Post(source: source ?? URL(fileURLWithPath: "/"), site: site, title: title)
            var item = HistoryItem(post)
            item.summary = summary
            item.mediaKeys = mediaKeys
            item.favoriteOnly = favoriteOnly
            item.date = date
            item.thumb = nil
            return item
        }
    }

    struct Download: Codable, Identifiable {
        let id: UUID
        let date: Date
        let title: String
        let site: Site
        let source: URL?
        let kind: Kind
        let status: Transfer.Phase
        let saved: Bool
        let width: Int
        let height: Int
        let bytes: Int64?
        init(_ item: Transfer) {
            id = item.id
            date = item.created
            title = item.title
            site = item.site
            source = link(item.source)
            kind = item.asset.kind
            status = item.phase
            saved = item.saved
            width = (0...1_000_000).contains(item.asset.w) ? item.asset.w : 0
            height = (0...1_000_000).contains(item.asset.h) ? item.asset.h : 0
            bytes = item.receivedBytes.flatMap { (1...DownloadBudget.maximumTransferBytes).contains($0) ? $0 : nil }
        }
        func validate() throws {
            guard valid(source, title: title, date: date),
                  (0...1_000_000).contains(width), (0...1_000_000).contains(height),
                  (0...DownloadBudget.maximumTransferBytes).contains(bytes ?? 0) else { throw Failure.invalid }
        }
    }
    enum Entry: Codable {
        case history(Work)
        case download(Download)
        func validate() throws {
            switch self {
            case .history(let row): try row.validate()
            case .download(let row): try row.validate()
            }
        }
    }

    // Length-prefixed frames let a large library be verified and committed
    // one record at a time without constructing a second in-memory library.
    static let limit = 64 * 1024 * 1024
    static let maxRecords = 100_000
    private static let header = RecordArchiveWire.v1
    private static let digestSize = 32
    struct Writer {
        private var data = header
        private let encoder = JSONEncoder()
        private(set) var totals = Totals()
        mutating func append(_ entry: Entry) throws {
            try Task.checkCancellation()
            try entry.validate()
            let row = try encoder.encode(entry)
            guard totals.count < maxRecords, row.count <= DownloadBudget.maximumRecordBytes,
                  data.count <= limit - digestSize - 4 - row.count else { throw Failure.tooLarge }
            var length = UInt32(row.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(row)
            totals.add(entry)
        }
        mutating func finish(allowEmpty: Bool = false) throws -> Data {
            guard allowEmpty || totals.count > 0 else { throw Failure.empty }
            let digest = SHA256.hash(data: data)
            data.append(contentsOf: digest)
            return data
        }
    }

    struct Verified: Sendable {
        private let data: Data
        private let frames: Range<Data.Index>
        let cookies: RecordCookieBackup.Blob?
        let cookieContext: Data?
        let totals: Totals
        var size: Int { data.count }
        init(_ bytes: Data) throws {
            let layout = try RecordArchiveWire.inspect(bytes)
            var count = Totals()
            var works = Set<String>(), downloads = Set<UUID>()
            try Self.read(bytes, frames: layout.frames) { entry in
                guard count.count < maxRecords else { throw Failure.tooLarge }
                try entry.validate()
                switch entry {
                case .history(let work):
                    guard works.insert(HistoryFavorites.key(work.record)).inserted else { throw Failure.invalid }
                case .download(let row):
                    guard downloads.insert(row.id).inserted else { throw Failure.invalid }
                }
                count.add(entry)
            }
            guard count.count > 0 || layout.blob != nil else { throw Failure.empty }
            count.cookies = layout.blob?.count ?? 0
            data = bytes
            frames = layout.frames
            cookies = layout.blob
            cookieContext = layout.context
            totals = count
        }
        func visit(_ body: (Entry) throws -> Void) throws { try Self.read(data, frames: frames, body) }
        private static func read(_ data: Data, frames: Range<Data.Index>, _ body: (Entry) throws -> Void) throws {
            let end = frames.upperBound
            var offset = frames.lowerBound
            let decoder = JSONDecoder()
            while offset < end {
                try Task.checkCancellation()
                guard end - offset >= 4 else { throw Failure.invalid }
                let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
                offset += 4
                guard length > 0, length <= DownloadBudget.maximumRecordBytes, length <= end - offset else {
                    throw Failure.invalid
                }
                let entry = try decoder.decode(Entry.self, from: data[offset..<(offset + length)])
                try body(entry)
                offset += length
            }
        }
    }
}
