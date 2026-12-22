import Foundation

/// Decode only the first displayable resource. A work can contain thousands
/// of images and video renditions, but each history row shows a single cover.
struct HistoryCover: Decodable {
    let source: URL
    let site: Site
    let item: Resource?

    private enum CodingKeys: CodingKey { case source, site, images, videos }
    init(source: URL, site: Site, item: Resource?) {
        self.source = source
        self.site = site
        self.item = item
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        source = try values.decode(URL.self, forKey: .source)
        site = try values.decode(Site.self, forKey: .site)
        for key in [CodingKeys.images, .videos] where values.contains(key) {
            var list = try values.nestedUnkeyedContainer(forKey: key)
            if !list.isAtEnd {
                item = try list.decode(Resource.self)
                return
            }
        }
        item = nil
    }
}

/// Keep only the cover metadata, never album pixels, permission decisions
/// or whole posts. Photos access is rechecked by PreviewSource on each visit.
actor HistoryCoverStore {
    static let shared = HistoryCoverStore()
    private let recent = NSCache<NSURL, Entry>()
    private struct Stamp: Equatable {
        let modified: Date
        let bytes: UInt64
        let fileNumber: UInt64?
        init?(_ url: URL) {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let date = values[.modificationDate] as? Date,
                  let size = values[.size] as? NSNumber else { return nil }
            modified = date
            bytes = size.uint64Value
            fileNumber = (values[.systemFileNumber] as? NSNumber)?.uint64Value
        }
    }
    private final class Entry {
        let stamp: Stamp
        let value: HistoryCover
        init(_ stamp: Stamp, _ value: HistoryCover) { self.stamp = stamp; self.value = value }
    }
    init() {
        recent.countLimit = 128
        recent.totalCostLimit = 2 * 1024 * 1024
    }

    func purge() { recent.removeAllObjects() }

    func read(_ file: URL) -> HistoryCover? {
        read(file, retryReplacement: true)
    }

    private func read(_ file: URL, retryReplacement: Bool) -> HistoryCover? {
        guard !Task.isCancelled, let stamp = Stamp(file) else { return nil }
        if let entry = recent.object(forKey: file as NSURL), entry.stamp == stamp { return entry.value }
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              !Task.isCancelled,
              let cover = try? JSONDecoder().decode(HistoryCover.self, from: data),
              !Task.isCancelled else { return nil }
        // History snapshots are atomically replaced on refresh or re-parse.
        guard stamp == Stamp(file) else {
            return retryReplacement ? read(file, retryReplacement: false) : nil
        }
        if let item = cover.item {
            let cost = (try? JSONEncoder().encode(item).count) ?? data.count
            recent.setObject(Entry(stamp, cover), forKey: file as NSURL, cost: cost + 512)
        }
        return cover
    }
}
