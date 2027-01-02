import Foundation
// Standalone test boundary: only immutable view-model inputs the archive
// projects. No real store, user defaults, cookies, network or Apple device.
enum Site: String, Codable { case web = "网页"; var label: String { rawValue } }
enum Kind: String, Codable { case image, video, live }
struct Post { let source: URL, site: Site, title: String }
struct HistoryItem: Codable {
    var legacyHidden: Date? { nil }
    init(_ row: Transfer) { self.init(Post(source: row.source!, site: row.site, title: row.title)); date = row.created }
    let url: URL, site: Site, title: String
    var date = Date(timeIntervalSince1970: 1_700_000_000), summary = ""
    var mediaKeys: Set<String>?, favoriteOnly: Bool?, thumb: URL?
    init(_ post: Post) { url = post.source; site = post.site; title = post.title }
}
enum HistoryFavorites {
    static func isRoute(_ fragment: String) -> Bool { fragment.hasPrefix("/") || fragment.hasPrefix("!") }
    static func key(_ value: HistoryItem) -> String { value.url.absoluteString }
}
enum WebLink { static func isPublic(_ url: URL) -> Bool { url.host == "example.org" } }
struct Transfer {
    enum Phase: String, Codable { case waiting = "等待", finished = "已完成" }
    struct Asset { let kind = Kind.image, w = 200, h = 100 }
    let id: UUID
    let source = URL(string: "https://example.org/item?id=1&token=private-fixture")
    let created = Date(timeIntervalSince1970: 1_700_000_000), title = "synthetic download"
    let site = Site.web, asset = Asset(), phase = Phase.finished, saved = false
    let receivedBytes: Int64? = 42
}
