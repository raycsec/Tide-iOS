import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// ActivityKit receives only a small square preview, never the source URL, the
/// original file or its metadata. Works without a shared signing entitlement.
enum ActivityArtwork {
    static func encode(_ image: UIImage) -> Data? {
        let width = image.size.width, height = image.size.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let variants: [(CGFloat, UTType, Double)] = [
            (96, .heic, 0.60), (96, .jpeg, 0.62), (76, .jpeg, 0.47),
            (58, .jpeg, 0.41), (44, .jpeg, 0.33), (32, .jpeg, 0.24)
        ]
        for (side, type, quality) in variants {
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
                    image.draw(in: rect)
                }
                let data = NSMutableData()
                guard let pixels = tiny.cgImage,
                      let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
                else { return nil }
                let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                CGImageDestinationAddImage(target, pixels, options)
                guard CGImageDestinationFinalize(target),
                      data.length <= TransferAttributes.ContentState.thumbnailLimit else { return nil }
                return data as Data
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
    // Scrolling through a long list should not start a separate concurrent
    // encoder per row. Hold at most six pending covers and one active image.
    @MainActor private static var queue = [(id:UUID, image:UIImage)]()
    @MainActor private static var encoding: UUID?
    @MainActor private static var epoch = UUID()
    @MainActor static func rememberCover(_ image:UIImage,itemID:UUID) {
        guard enabled, Space.defaults.object(forKey:"activity") as? Bool != false,
              covers.object(forKey:itemID as NSUUID) == nil, encoding != itemID,
              !queue.contains(where:{$0.id == itemID}) else {return}
        if queue.count == 6 {queue.removeFirst()}
        queue.append((itemID,image))
        encodeNext()
    }
    @MainActor private static func encodeNext() {
        guard encoding == nil, !queue.isEmpty else {return}
        let ticket = epoch, job = queue.removeFirst()
        encoding = job.id
        Task(priority:.utility) {
            let bytes = await Task.detached(priority:.utility) {encode(job.image)}.value
            guard ticket == epoch else {return}
            encoding = nil
            if enabled, let bytes {
                covers.setObject(bytes as NSData,forKey:job.id as NSUUID,cost:bytes.count)
            }
            encodeNext()
        }
    }

    static var enabled: Bool { Space.defaults.object(forKey:"activity.cover") as? Bool != false }

    @MainActor static func remember(_ image: UIImage, item: Resource) {
        guard enabled, Space.defaults.object(forKey:"activity") as? Bool != false,
              let cg = image.cgImage, max(cg.width,cg.height) <= 800 else {return}
        visible.setObject(image, forKey:item.id as NSUUID, cost:cg.bytesPerRow * cg.height)
    }
    @MainActor static func purge() {
        epoch = UUID()
        queue.removeAll()
        encoding = nil
        visible.removeAllObjects()
        covers.removeAllObjects()
    }
    @MainActor static func cached(_ id: UUID) -> Data? {
        guard enabled else {return nil}
        return covers.object(forKey:id as NSUUID) as Data?
    }

    // On relaunch use only the first resource from the history snapshot.
    // Never materialize a whole gallery to restore one 32 pt thumbnail.
    static func original(_ row:Transfer, parsed:Resource?) async -> Data? {
        var item = parsed
        if item == nil, row.source != nil,
           let snapshot = await HistoryCoverStore.shared.read(HistoryItem(row)), snapshot.site == row.site {
            item = snapshot.item
        }
        guard enabled, !Task.isCancelled else {return nil}
        guard let item else {return await read(row.asset,site:row.site,local:row)}
        if let image = await read(item,site:row.site) {return image}
        return await archived(item,site:row.site,source:row.source)
    }

    static func archived(_ item:Resource,site:Site,source:URL?) async -> Data? {
        // Match the same media and format as the normal Photos-backed preview.
        // At 280 px this path will never trigger a download from iCloud.
        guard enabled, !Task.isCancelled,
              let frame = await PreviewSource(item,site:site,source:source).localFrame(pixels:280),
              enabled, !Task.isCancelled else {return nil}
        return encode(frame.image)
    }

    // The app can join an existing 640 px request for a distinct poster even
    // if a gallery row has not scrolled into view. Never start another copy of
    // the original resource just for the activity. Cancelling a subscriber
    // leaves any preview still in use by the gallery running.
    static func poster(_ item:Resource, site:Site) async -> Data? {
        guard enabled, !Task.isCancelled, let url = item.preview,
              WebLink.isPublic(url), url != item.photoSource,
              !item.urls.contains(url), !item.motion.contains(url), !item.audio.contains(url),
              let image = await ImagePipeline.shared.load(url, site:site, pixels:640),
              !Task.isCancelled, enabled else {return nil}
        return encode(image)
    }

    /// Read the preview of one specific resource. No second download of an
    /// in-flight original, and no network or PhotoKit work in the widget.
    static func read(_ item: Resource, site:Site, local: Transfer? = nil) async -> Data? {
        guard enabled, !Task.isCancelled else{return nil}
        if let art = await cached(item.id) {return art}
        if let shown = await MainActor.run(body:{visible.object(forKey:item.id as NSUUID)}) {
            return encode(shown)
        }
        let pipeline = ImagePipeline.shared
        var seen = Set<URL>()
        var sources = [item.preview,item.photoSource].compactMap{$0}
        if item.kind != .video {sources.append(contentsOf:item.urls)}
        for url in sources where seen.insert(url).inserted {
            guard !Task.isCancelled else {return nil}
            for pixels in [640,280,2880] {
                if let cached = await pipeline.cached(url,pixels:pixels) {return encode(cached)}
            }
            if url.isFileURL, let image = await pipeline.load(url,site:site,pixels:280) {
                return encode(image)
            }
        }
        guard let row = local, !Task.isCancelled else {return nil}
        let files = item.kind == .video ? [row.file("thumbnail.png")] : [row.primary,row.resultURL]
        for url in files where FileManager.default.isReadableFile(atPath:url.path) {
            if let image = await pipeline.load(url, site:row.site, pixels:280) {return encode(image)}
        }
        if item.kind == .video, row.phase == .finished {
            for url in [row.resultURL,row.primary] {
                if let image = await PreviewPoster.frame(url, pixels:280) {return encode(image)}
            }
        }
        return nil
    }
}
