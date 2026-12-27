import Foundation

/// WebKit normally reports a registrable domain rather than the full host.
/// Compare complete labels only. Never persist links, paths or query strings.
struct DownloadCacheSites: Sendable {
    static let limit = 512
    private(set) var keys = Set<String>()

    init(_ stored: [String] = []) {
        keys = Set(stored.prefix(Self.limit).filter(StorageMaintenance.digest))
    }

    static func domains(_ url: URL) -> [String] {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host?.lowercased(), !host.isEmpty, host.utf8.count <= 254 else { return [] }
        if host.hasSuffix(".") { host.removeLast() }
        guard host.contains("."), !host.contains(".."), !host.hasPrefix(".") else { return [] }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return [host] }
        let labels = host.split(separator:".")
        var result = [host]
        // Keep the complete name and a bounded number of parent domains.
        for count in 2..<min(8,max(2,labels.count)) {
            result.append(labels.suffix(count).joined(separator:"."))
        }
        return result
    }

    @discardableResult mutating func include(_ sites: Set<String>) -> Bool {
        let count = keys.count
        for key in sites {
            guard keys.count < Self.limit else { break }
            if StorageMaintenance.digest(key) { keys.insert(key) }
        }
        return count != keys.count
    }

    #if os(iOS)
    static let shareKey = "web.cleanup.share.v1"
    @MainActor static func record(_ item: Transfer) {
        let asset = item.asset
        let referrer = item.site.ref.flatMap { URL(string:$0) }
        let urls: [URL?] = [item.source,referrer,asset.urls.first,asset.preview,asset.photoSource,
                            asset.audio.first,asset.motion.first,asset.stream?.master,asset.stream?.audio]
        let names = Set(urls.compactMap { $0 }.flatMap { domains($0) })
        guard !names.isEmpty else { return }
        let keys = Set(names.map { HistoryItem.hexDigest($0) })
        #if MAIN_APP
        WebCacheReclaimer.enqueue(keys)
        #else
        // The extension's own reader is nonpersistent. Hand off only domain
        // fingerprints to the main app if the App Group is available.
        guard Space.shared != nil else { return }
        var pending = Self(Space.defaults.stringArray(forKey:shareKey) ?? [])
        if pending.include(keys) { Space.defaults.set(Array(pending.keys),forKey:shareKey) }
        #endif
    }
    #endif
}
