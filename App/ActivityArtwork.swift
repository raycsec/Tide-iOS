import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// ActivityKit receives only a small square preview, never the source URL, the
/// original file or its metadata. Works without a shared signing entitlement.
enum ActivityArtwork {
    private static func encode(_ image: UIImage) -> Data? {
        let width = image.size.width, height = image.size.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let variants: [(CGFloat, [(UTType, Double)])] = [
            (96, [(.heic, 0.60), (.jpeg, 0.62)]), (76, [(.jpeg, 0.47)]),
            (58, [(.jpeg, 0.41)]), (44, [(.jpeg, 0.33)]), (32, [(.jpeg, 0.24)])
        ]
        // Flatten exactly once at the largest display size. A detailed photo
        // may require several attempts to fit the ActivityKit payload. Never
        // draw the source bitmap again for each smaller JPEG.
        var flattened: UIImage?
        for (side, formats) in variants {
            guard !Task.isCancelled else { return nil }
            let output: Data? = autoreleasepool {
                let size = CGSize(width: side, height: side)
                let scale = side / min(width, height)
                let rect = CGRect(x:(side - width * scale)/2, y:(side - height * scale)/2,
                                  width:width * scale, height:height * scale)
                let tiny = UIGraphicsImageRenderer(size: size, format: format).image { context in
                    UIColor(white: 0.13, alpha: 1).setFill()
                    context.fill(CGRect(origin: .zero, size:size))
                    context.cgContext.interpolationQuality = .high
                    if let flattened { flattened.draw(in: CGRect(origin: .zero, size: size)) }
                    else { image.draw(in: rect) }
                }
                if flattened == nil { flattened = tiny }
                guard let pixels = tiny.cgImage else { return nil }
                for (type, quality) in formats {
                    guard !Task.isCancelled else { return nil }
                    let data = NSMutableData()
                    guard let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
                    else { continue }
                    let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                    CGImageDestinationAddImage(target, pixels, options)
                    if CGImageDestinationFinalize(target), data.length > 0,
                       data.length <= TransferAttributes.ContentState.thumbnailLimit {
                        return data as Data
                    }
                }
                return nil
            }
            if let output { return output }
        }
        return nil
    }

    // Keep only thumbnails the UI has already displayed, including PhotoKit
    // and Live Photo previews. Resource IDs survive quality selection.
    @MainActor private static let visible: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        cache.countLimit = 24
        return cache
    }()
    // Preserve the card the user saw even if scrolling a tall gallery evicts
    // the first 640 px preview. Only tiny encoded covers live in this cache.
    @MainActor private static let covers: NSCache<NSUUID,NSData> = {
        let cache = NSCache<NSUUID,NSData>()
        cache.countLimit = 256
        cache.totalCostLimit = 512 * 1024
        return cache
    }()
    // Only one speculative encode is allowed. An actual download can take
    // its own thumbnail off the warm-up queue or reuse the in-flight result.
    // Keep only identifiers in this queue. The cache's 12 MB cap also
    // bounds images retained during rapid scrolling through large albums.
    @MainActor private static var queue = [UUID]()
    @MainActor private static var warming: Task<Void, Never>?
    @MainActor private static var selected: UUID?
    @MainActor private static var selection: Task<Void, Never>?
    @MainActor private static var encoding = [UUID: Task<Data?, Never>]()
    @MainActor private static var epoch = UUID()
    @MainActor private static weak var waiting: Subscription?

    /// Only the currently focused transfer consumes late gallery pixels.
    /// Its owner drops the reference on focus change, cancellation or reset.
    @MainActor final class Subscription {
        fileprivate let item: UUID
        fileprivate let receive: @MainActor (Data) -> Void
        init(_ item: UUID, receive: @escaping @MainActor (Data) -> Void) {
            self.item = item
            self.receive = receive
            ActivityArtwork.waiting = self
        }
    }

    @MainActor private static func retainPreview(_ image: UIImage, id: UUID) -> Bool {
        guard enabled, let cg = image.cgImage, max(cg.width, cg.height) <= 1280,
              covers.object(forKey: id as NSUUID) == nil, encoding[id] == nil else { return false }
        visible.setObject(image, forKey: id as NSUUID, cost: cg.bytesPerRow * cg.height)
        return true
    }

    @MainActor static func rememberCover(_ image: UIImage, itemID: UUID) {
        guard retainPreview(image, id: itemID) else { return }
        enqueue(itemID)
    }

    @MainActor private static func enqueue(_ itemID: UUID) {
        guard !queue.contains(itemID) else { return }
        if queue.count >= 6 {
            guard let slot = queue.firstIndex(where: { $0 != selected && $0 != waiting?.item }) else { return }
            queue.remove(at: slot)
        }
        if itemID == waiting?.item || itemID == selected { queue.insert(itemID, at: 0) }
        else { queue.append(itemID) }
        guard warming == nil else { return }
        warming = Task(priority: .utility) {
            while !Task.isCancelled, !queue.isEmpty {
                let id = queue.removeFirst()
                _ = await thumbnail(for: id)
            }
            if !Task.isCancelled { warming = nil }
        }
    }

    /// Start on selection, before duplicate checking, permission prompts or
    /// submission. Never delay resume(), fetch a URL, enumerate a gallery or
    /// run an image decoder on the main actor to build the initial state.
    @MainActor static func prime(_ item: Resource, site: Site) {
        guard enabled else { return }
        if selected != item.id {
            selection?.cancel()
            selection = nil
            selected = item.id
        }
        guard cached(item.id) == nil, encoding[item.id] == nil else { return }
        if visible.object(forKey: item.id as NSUUID) != nil {
            queue.removeAll { $0 == item.id }
            enqueue(item.id)
            return
        }
        guard selection == nil else { return }
        let ticket = epoch
        selection = Task(priority: .utility) {
            let input = [item.preview, item.photoSource].compactMap { $0 }
                + (item.kind == .video ? [] : Array(item.urls.prefix(10)))
            let image = await ImagePipeline.shared.existingPreview(input, site: site, join: false)
            guard !Task.isCancelled, epoch == ticket, selected == item.id else { return }
            selection = nil
            if let image { rememberCover(image, itemID: item.id) }
        }
    }

    static var enabled: Bool {
        Space.defaults.object(forKey: "activity") as? Bool != false &&
            Space.defaults.object(forKey: "activity.cover") as? Bool != false
    }

    @MainActor static func remember(_ image: UIImage, item: Resource) {
        guard retainPreview(image, id: item.id) else { return }
        if item.id == selected || item.id == waiting?.item { enqueue(item.id) }
    }
    @MainActor static func purge() {
        epoch = UUID()
        selection?.cancel()
        selection = nil
        selected = nil
        waiting = nil
        warming?.cancel()
        warming = nil
        queue.removeAll()
        encoding.values.forEach { $0.cancel() }
        encoding.removeAll()
        visible.removeAllObjects()
        covers.removeAllObjects()
    }
    @MainActor static func cached(_ id: UUID) -> Data? {
        guard enabled else {return nil}
        return covers.object(forKey:id as NSUUID) as Data?
    }

    @MainActor private static func thumbnail(for id: UUID, image: UIImage? = nil, generation: UUID? = nil) async -> Data? {
        guard enabled, !Task.isCancelled, generation == nil || generation == epoch else { return nil }
        if let bytes = cached(id) { return bytes }
        let ticket = epoch
        let task: Task<Data?, Never>
        if let active = encoding[id] {
            task = active
        } else {
            guard let input = image ?? visible.object(forKey: id as NSUUID) else { return nil }
            queue.removeAll { $0 == id }
            task = Task.detached(priority: .utility) { encode(input) }
            encoding[id] = task
        }
        let bytes = await task.value
        // Any waiter can resume first. Publish exactly once before the first
        // reader returns and leave a subsequent retry or purge untouched.
        guard ticket == epoch else { return nil }
        if encoding[id] == task {
            encoding[id] = nil
            if enabled, let bytes {
                covers.setObject(bytes as NSData, forKey: id as NSUUID, cost: bytes.count)
                visible.removeObject(forKey: id as NSUUID)
                if selected == id { selected = nil; selection?.cancel(); selection = nil }
                if let observer = waiting, observer.item == id {
                    // Never retain a superseded presentation via a late encoder.
                    Task { @MainActor [weak observer] in
                        guard let observer, waiting === observer, epoch == ticket, enabled else { return }
                        observer.receive(bytes)
                    }
                }
            }
        }
        return enabled && !Task.isCancelled ? bytes : nil
    }

    // On relaunch use only the first resource from the history snapshot.
    // Never materialize a whole gallery to restore one 32 pt thumbnail.
    static func original(_ row:Transfer, parsed:Resource?) async -> Data? {
        await prepareCover(row, parsed: parsed).image
    }

    // The image may not exist yet when the batch starts. Keep the resolved
    // identity to find its finished file without a second history lookup.
    struct Cover: Sendable {
        let item: Resource?
        let image: Data?
    }
    static func prepareCover(_ row: Transfer, parsed: Resource?) async -> Cover {
        guard enabled, !Task.isCancelled else { return Cover(item:nil, image:nil) }
        let ticket = await epoch
        var item = parsed
        if item == nil, let source = row.source,
           let snapshot = await HistoryCoverStore.shared.read(HistoryItem(row)),
           snapshot.site == row.site, snapshot.source == source {
            item = snapshot.item
        }
        guard enabled, !Task.isCancelled, await epoch == ticket else {return Cover(item:nil, image:nil)}
        // Pinning the result cover is speculative. Only the active file
        // should keep a network preview alive after its gallery disappears.
        let local = row.active ? nil : row
        guard let item else { return Cover(item:nil, image:await read(row.asset, site:row.site, local:local)) }
        if let image = await read(item, site: row.site, local: item.id == row.asset.id ? local : nil) {
            return Cover(item:item, image:image)
        }
        return Cover(item:item, image:await archived(item,site:row.site,source:row.source))
    }

    static func archived(_ item:Resource,site:Site,source:URL?) async -> Data? {
        // Match the same media and format as the normal Photos-backed preview.
        // At 280 px this path will never trigger a download from iCloud.
        guard enabled, !Task.isCancelled,
              let frame = await PreviewSource(item,site:site,source:source).localFrame(pixels:280),
              enabled, !Task.isCancelled else {return nil}
        return encode(frame.image)
    }

    // URL fragments never reach the server. Preserve the query, including
    // signatures and real size conversions, when comparing CDN requests.
    private static func requestKey(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {return nil}
        parts.fragment = nil
        parts.host = parts.host?.lowercased()
        if parts.port == 443 {parts.port = nil}
        return parts.url
    }

    // The app can join an existing 640 px request for a distinct poster even
    // if a gallery row has not scrolled into view. Never start another copy of
    // the original resource just for the activity. Cancelling a subscriber
    // leaves any preview still in use by the gallery running.
    static func poster(_ item:Resource, site:Site) async -> Data? {
        let ticket = await epoch
        #if os(iOS)
        // Cache reads already ran. A background callback may never start
        // an additional network request solely for the activity artwork.
        guard await MainActor.run(body: { UIApplication.shared.applicationState == .active }) else { return nil }
        #endif
        guard enabled, !Task.isCancelled, let url = item.preview,
              WebLink.isPublic(url), let key = requestKey(url),
              item.photoSource.flatMap(requestKey) != key,
              !item.urls.contains(where: { requestKey($0) == key }),
              !item.motion.contains(where: { requestKey($0) == key }),
              !item.audio.contains(where: { requestKey($0) == key }),
              let image = await ImagePipeline.shared.load(url, site:site, pixels:640),
              !Task.isCancelled, enabled else {return nil}
        return await thumbnail(for: item.id, image: image, generation: ticket)
    }

    /// A completed video track is usable while audio is still downloading or
    /// muxing. A fast-start MP4 may also have a decodable first keyframe in
    /// its first durable range. Never inspect a URLSession temporary file.
    private static func movieFrame(_ row: Transfer) async -> UIImage? {
        if row.phase == .finished || row.isSecond || row.phase == .processing && row.plan == nil {
            if let frame = await PreviewPoster.frame(row.primary, pixels: 192) { return frame }
            if row.phase == .finished, row.resultURL != row.primary {
                return await PreviewPoster.frame(row.resultURL, pixels: 192)
            }
        } else if row.phase == .running, let part = row.plan?.pieces.first, part.start == 0, part.done {
            let file = row.file("part-0")
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(size) == part.count else { return nil }
            return await PreviewPoster.frame(file, pixels: 192)
        }
        return nil
    }

    /// Read the preview of one specific resource. No second download of an
    /// in-flight original, and no network or PhotoKit work in the widget.
    static func read(_ item: Resource, site: Site, local: Transfer? = nil) async -> Data? {
        guard enabled, !Task.isCancelled else { return nil }
        if let local, local.asset.id != item.id || local.site != site { return nil }
        let row = local
        let ticket = await epoch
        if let bytes = await thumbnail(for: item.id, generation: ticket) { return bytes }
        var sources = [item.preview, item.photoSource].compactMap { $0 }
        if item.kind != .video { sources.append(contentsOf: item.urls) }
        var seen = Set<URL>()
        sources = sources.filter { seen.insert($0).inserted }

        // The final state has a short delivery deadline. Never wait on an
        // in-flight gallery request if the transfer already has local media.
        var files = sources.filter(\.isFileURL)
        if let row {
            let paths: [URL]
            if item.kind == .video {
                if let (movie, stamp) = StorageMaintenance.thumbnailSource([row.resultURL, row.primary]) {
                    paths = StorageMaintenance.thumbnailCandidates(for: movie, stamp: stamp)
                } else { paths = [] }
            } else { paths = [row.primary, row.resultURL] }
            files += paths.filter { seen.insert($0).inserted && FileManager.default.isReadableFile(atPath: $0.path) }
        }
        let join = files.isEmpty && row?.active == true && row?.phase != .processing
            && row?.isSecond != true && row?.plan?.pieces.first?.done != true
        let pipeline = ImagePipeline.shared
        if let image = await pipeline.existingPreview(sources, site: site, join: join) {
            return await thumbnail(for: item.id, image: image, generation: ticket)
        }
        for file in files {
            guard !Task.isCancelled, enabled else { return nil }
            if let image = await pipeline.load(file, site: site, pixels: 280) {
                return await thumbnail(for: item.id, image: image, generation: ticket)
            }
        }
        guard let row, item.kind == .video, !Task.isCancelled, enabled,
              let frame = await movieFrame(row) else { return nil }
        return await thumbnail(for: item.id, image: frame, generation: ticket)
    }
}
