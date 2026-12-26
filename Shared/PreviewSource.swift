import Foundation
import Photos

/// Display choices never replace the source used for exporting, copying or downloading.
struct PreviewSource: Hashable {
    struct File: Hashable {
        let id: UUID
        let main: URL
        let still: URL
        let paired: URL?
        init(_ row: Transfer) {
            id = row.id
            main = row.resultURL
            still = row.primary
            paired = row.asset.kind == .live ? row.file("paired.mov") : nil
        }
    }
    let item: Resource
    let site: Site
    let source: URL?
    let file: File?

    init(_ item: Resource, site: Site, source: URL?) {
        self.item = item
        self.site = site
        self.source = source
        file = nil
    }
    init(_ row: Transfer) {
        item = row.asset
        site = row.site
        source = row.source
        file = File(row)
    }
    var isLive: Bool { item.kind == .live || !item.motion.isEmpty }
    var remoteImages: [URL] {
        if item.kind == .video { return [item.preview].compactMap { $0 } }
        return item.urls
    }

    struct Match {
        let direct: File?
        let identity: AlbumDuplicates.Identity?
        let asset: PHAsset?

        // A successful PhotoKit read never waits for an index of the download
        // queue. Resolve a fallback only when a caller actually needs one.
        func download() async -> File? {
            if let direct { return direct }
            guard let identity, !Task.isCancelled else { return nil }
            let downloads = await Transfers.shared.previewFiles()
            return Task.isCancelled ? nil : downloads.first(identity)
        }
    }
    func match() async -> Match {
        await PreviewIndex.shared.match(self)
    }
    func hasLocalMedia() async -> Bool {
        let result = await match()
        if result.asset != nil { return true }
        return await result.download() != nil
    }
}

/// Build the download map only on demand. Progress callbacks never rebuild it.
struct PreviewDownloads {
    typealias Identity = AlbumDuplicates.Identity
    private var files = [String: [(Identity, PreviewSource.File)]]()
    init(rows: [Transfer]) {
        for row in rows where row.phase == .finished {
            guard !Task.isCancelled else { break }
            guard let identity = AlbumDuplicates.identity(row.asset, site: row.site, source: row.source) else { continue }
            files[identity.key, default: []].append((identity, PreviewSource.File(row)))
        }
    }
    func first(_ identity: Identity) -> PreviewSource.File? {
        guard let choices = files[identity.key] else { return nil }
        var best: PreviewSource.File?
        for (version, file) in choices where identity.matches(version) {
            guard FileManager.default.isReadableFile(atPath: file.main.path) else { continue }
            if version.imageVersion == identity.imageVersion { return file }
            if best == nil { best = file }
        }
        return best
    }
}

extension Transfers {
    func previewFiles() async -> PreviewDownloads {
        await prepare()
        if let previewSnapshot { return await previewSnapshot.value }
        let snapshot = rows
        let lookup = Task.detached(priority: .userInitiated) { PreviewDownloads(rows: snapshot) }
        previewSnapshot = lookup
        return await lookup.value
    }
}

/// The only Photos candidates are Tide's own saved identifiers. The directory is
/// indexed by digest once per change. Opening a gallery reads only matching JSON.
actor PreviewIndex {
    static let shared = PreviewIndex()
    private var stamp: Date?
    private var paths = [String: [URL]]()
    private var references = [String: [PhotoIndex.Reference]]()
    private var legacy = [PhotoIndex.Reference]()
    private var pending = [(ids: [String], reply: CheckedContinuation<PHAsset?, Never>)]()

    func purge() {
        stamp = nil
        paths.removeAll()
        references.removeAll()
        legacy.removeAll()
    }
    private func decode(_ url: URL) -> PhotoIndex.Reference? {
        PhotoIndex.readReference(url)
    }
    private func refresh() {
        let root = PhotoIndex.root
        guard StorageMaintenance.directory(Space.root), StorageMaintenance.directory(root)
        else { purge(); return }
        let time = (try? FileManager.default.attributesOfItem(atPath: root.path)[.modificationDate]) as? Date
        if time == stamp { return }
        purge()
        guard let time, let urls = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return }
        for url in urls where url.pathExtension == "json" {
            let name = url.lastPathComponent
            if let separator = name.firstIndex(of: "_") {
                paths[String(name[..<separator]), default: []].append(url)
            } else if let ref = decode(url) {
                legacy.append(PhotoIndex.forPreview(ref))
            }
        }
        stamp = time
    }

    private func candidates(_ identity: AlbumDuplicates.Identity?, transfer: UUID?) -> [String] {
        refresh()
        var refs = legacy
        if let key = identity?.key {
            if let cached = references[key] { refs += cached }
            else if let files = paths[key] {
                let saved = files.compactMap { decode($0) }
                if references.count >= 512, let old = references.keys.first { references[old] = nil }
                if saved.count <= 64 { references[key] = saved }
                refs += saved
            }
        }
        var direct = [String](), exact = [String](), compatible = [String]()
        for ref in refs {
            if transfer == ref.transfer { direct.append(ref.asset) }
            else if let identity, let saved = ref.identity, identity.matches(saved) {
                if identity.imageVersion == saved.imageVersion { exact.append(ref.asset) }
                else { compatible.append(ref.asset) }
            }
        }
        return direct + exact + compatible
    }

    // Metadata prefetch is only a hint. Avoid warming all remote mirrors of
    // known saved photos. A visible card will check actual access separately.
    func uncachedImages(_ post: Post) async -> [Resource] {
        guard post.site != .web, !Task.isCancelled else { return [] }
        let photos = post.images.prefix(PhotoInspector.warmLimit).filter { $0.photoSource == nil && $0.urls.count > 1 }
        guard !photos.isEmpty else { return [] }
        refresh()
        var downloads: PreviewDownloads?
        var result = [Resource]()
        for photo in photos {
            guard !Task.isCancelled else { return [] }
            if let key = AlbumDuplicates.identity(photo, site: post.site, source: post.source) {
                if paths[key.key] != nil { continue }
                // An album-only post needs neither a queue snapshot nor
                // speculative requests to alternate image hosts.
                if downloads == nil { downloads = await Transfers.shared.previewFiles() }
                guard !Task.isCancelled else { return [] }
                if downloads?.first(key) != nil { continue }
            }
            result.append(photo)
        }
        return result
    }

    func match(_ request: PreviewSource) async -> PreviewSource.Match {
        let identity = AlbumDuplicates.identity(request.item, site: request.site, source: request.source)
        let file = request.file
        let fallback = PreviewSource.Match(direct: file, identity: identity, asset: nil)
        guard !Task.isCancelled, Self.hasAccess, identity != nil || file != nil else { return fallback }
        let ids = candidates(identity, transfer: file?.id)
        guard !ids.isEmpty else { return fallback }
        let asset = await fetch(ids)
        guard !Task.isCancelled, Self.hasAccess, let asset,
              asset.mediaType == (request.item.kind == .video ? .video : .image) else { return fallback }
        return PreviewSource.Match(direct: file, identity: identity, asset: asset)
    }

    nonisolated static var hasAccess: Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return true
        default: return false
        }
    }

    // A row, a still and its motion layer can arrive together. Coalesce those
    // reads and check current Photos visibility even when the reference is cached.
    private func fetch(_ ids: [String]) async -> PHAsset? {
        await withCheckedContinuation { reply in
            pending.append((ids, reply))
            if pending.count == 1 {
                Task {
                    await Task.yield()
                    drain()
                }
            }
        }
    }
    private func drain() {
        let jobs = pending
        pending.removeAll(keepingCapacity: true)
        var visible = [String: PHAsset]()
        if Self.hasAccess {
            let ids = Array(Set(jobs.flatMap(\.ids)))
            for start in stride(from: 0, to: ids.count, by: 150) {
                let chunk = Array(ids[start..<min(start + 150, ids.count)])
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                for index in 0..<assets.count {
                    let asset = assets.object(at: index)
                    visible[asset.localIdentifier] = asset
                }
            }
        }
        for job in jobs { job.reply.resume(returning: job.ids.lazy.compactMap { visible[$0] }.first) }
    }
}
