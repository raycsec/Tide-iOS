import Foundation
import UIKit

/// The notification owner selects and revalidates the actual transfer. This
/// worker only produces pixels. It never persists an attachment or starts a
/// remote, Photos or history lookup, including in the share extension.
enum NotificationArtwork {
    static let byteLimit = 120 * 1024
    private struct Key: Hashable, Sendable {
        let transfer: UUID
        let generation: UUID
        let asset: UUID
        let finished: Bool
    }
    private static let workers = PreviewWorkQueue<Key, Data>(limit: 1, backlog: 4)
    private static var allowed: Bool {
        !Task.isCancelled && Space.defaults.object(forKey: "activity.cover") as? Bool != false
    }

    static func jpeg(for item: Transfer) async -> Data? {
        guard allowed, item.phase == .finished || item.phase == .failed else { return nil }
        let key = Key(transfer: item.id, generation: item.generation, asset: item.asset.id,
                      finished: item.phase == .finished)
        let data = await workers.value(for: key) {
            guard allowed else { return nil }
            if key.finished {
                let files = item.resultURL == item.primary ? [item.primary] : [item.resultURL, item.primary]
                guard files.allSatisfy({ $0.isFileURL &&
                    $0.deletingLastPathComponent().standardizedFileURL.path == item.folder.standardizedFileURL.path
                }) else { return nil }
                if let (file, stamp) = StorageMaintenance.thumbnailSource(files) {
                    // Do not fall back to a previous preview after a file was
                    // replaced, deleted or became unreadable during decoding.
                    guard let image = await localImage(file, stamp: stamp, item: item), allowed,
                          let encoded = encode(image), StorageMaintenance.Stamp(file) == stamp else { return nil }
                    return encoded
                }
            }
            // PhotoKit may already own the only full-size copy. A failure
            // before the first byte can likewise only reuse known pixels.
            return await cachedImage(item)
        }
        return allowed ? data : nil
    }

    private static func localImage(_ file: URL, stamp: StorageMaintenance.Stamp,
                                   item: Transfer) async -> UIImage? {
        let pipeline = ImagePipeline.shared
        if item.asset.kind != .video {
            // The same 640 px slot is used by the gallery. ImageIO reads a
            // single downsampled frame, including for large or animated input.
            return await pipeline.load(file, site: item.site, pixels: 640)
        }
        for candidate in StorageMaintenance.thumbnailCandidates(for: file, stamp: stamp) {
            guard allowed, candidate.isFileURL else { return nil }
            if let hit = await pipeline.load(candidate, site: item.site, pixels: 280) { return hit }
        }
        guard allowed else { return nil }
        // Share the queue's 300 px frame with RecordCoverStore. No extra
        // persistent thumbnail is written by this path.
        return await PreviewPoster.frame(file, pixels: 300)
    }

    private static func cachedImage(_ item: Transfer) async -> Data? {
        guard allowed else { return nil }
        let asset = item.asset
        var urls = [URL]()
        if asset.kind != .video {
            if let photo = asset.photoSource { urls.append(photo) }
            urls.append(contentsOf: asset.urls.prefix(10))
        }
        if let preview = asset.preview { urls.append(preview) }
        // A cache lookup must never keep an in-flight download alive while
        // the system is waiting for its final background completion callback.
        if let image = await ImagePipeline.shared.existingPreview(urls, site: item.site, join: false) {
            return encode(image)
        }
        #if MAIN_APP
        if allowed, let bytes = await ActivityArtwork.cached(asset.id), let image = UIImage(data: bytes) {
            return encode(image)
        }
        #endif
        return nil
    }

    // Render the oriented pixels to an opaque new bitmap. In particular, no
    // EXIF, GPS, filename, URL or other source metadata enters the attachment.
    private static func encode(_ image: UIImage) -> Data? {
        guard allowed, let pixels = image.cgImage, (1...4096).contains(pixels.width),
              (1...4096).contains(pixels.height) else { return nil }
        let width = image.size.width, height = image.size.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return autoreleasepool {
            let side = CGFloat(min(420, max(pixels.width, pixels.height)))
            let scale = side / max(width, height)
            let size = CGSize(width: max(1, (width * scale).rounded()),
                              height: max(1, (height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            let tiny = UIGraphicsImageRenderer(size: size, format: format).image { context in
                let rect = CGRect(origin: .zero, size: size)
                UIColor(white: 0.13, alpha: 1).setFill()
                context.fill(rect)
                context.cgContext.interpolationQuality = .high
                image.draw(in: rect)
            }
            for quality: CGFloat in [0.79, 0.52, 0.36] {
                guard allowed else { return nil }
                if let data = tiny.jpegData(compressionQuality: quality), !data.isEmpty, data.count <= byteLimit {
                    return data
                }
            }
            return nil
        }
    }
}
