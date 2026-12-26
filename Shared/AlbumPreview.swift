import SwiftUI
import Photos
import AVFoundation

/// Local-only for scrolling. Allow iCloud only after the user opens an item
/// and there is no readable copy in Downloads.
enum AlbumPreview {
    private typealias Handler<Value> = (Value?, [AnyHashable: Any]?) -> Void

    // PhotoKit can call back synchronously, twice, or with only a degraded
    // result for an offline asset. Never resume a continuation twice or leave
    // a scrolling cell waiting for the last callback.
    private static func request<Value>(
        timeout: Duration,
        interim: (@MainActor (Value) -> Void)? = nil,
        allowPlaceholder: Bool = false,
        start: (@escaping Handler<Value>) -> PHImageRequestID
    ) async -> Value? {
        guard !Task.isCancelled, PreviewIndex.hasAccess else { return nil }
        let (updates, pipe) = AsyncStream<(Value, Bool)>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let id = start { value, info in
            let cancelled = info?[PHImageCancelledKey] as? Bool == true
            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
            if !cancelled, let value { pipe.yield((value, degraded)) }
            if cancelled || !degraded || info?[PHImageErrorKey] != nil || info?[PHImageResultIsInCloudKey] as? Bool == true && value == nil { pipe.finish() }
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            pipe.finish()
        }
        defer {
            timer.cancel()
            pipe.finish()
            PHImageManager.default().cancelImageRequest(id)
        }
        var placeholder: Value?
        for await (value, degraded) in updates {
            guard !Task.isCancelled, PreviewIndex.hasAccess else { return nil }
            if !degraded { return value }
            if allowPlaceholder { placeholder = value }
            if let interim { await interim(value) }
        }
        return Task.isCancelled || !PreviewIndex.hasAccess ? nil : placeholder
    }

    // Share the same small bitmap between a cover and its full-screen viewer.
    // This cache is consulted only after a fresh permission and PHAsset lookup.
    private static let thumbs: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        #if MAIN_APP
        cache.totalCostLimit = 12 * 1024 * 1024
        #else
        cache.totalCostLimit = 4 * 1024 * 1024
        #endif
        cache.countLimit = 64
        return cache
    }()

    private static let lock = NSLock()
    private static var generation = UUID()
    static func purge() {
        lock.withLock {
            generation = UUID()
            thumbs.removeAllObjects()
        }
    }

    static func image(_ asset: PHAsset, pixels: Int, cloud: Bool = false,
                      interim: (@MainActor (UIImage) -> Void)? = nil) async -> UIImage? {
        guard !Task.isCancelled, PreviewIndex.hasAccess else { return nil }
        let ticket = lock.withLock { generation }
        let version = asset.modificationDate?.timeIntervalSinceReferenceDate ?? 0
        let key = (asset.localIdentifier + "#" + String(version)) as NSString
        if let cached = thumbs.object(forKey: key) {
            let original = max(asset.pixelWidth, asset.pixelHeight)
            let needed = original > 0 ? min(pixels, original) : pixels
            if pixels <= 640, let cg = cached.cgImage, max(cg.width, cg.height) >= needed { return cached }
            if let interim { await interim(cached) }
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = cloud
        options.isSynchronous = false
        let side = min(PreviewLimits.displaySide, max(1,pixels))
        let size = CGSize(width: side, height: side)
        let result: UIImage? = await request(timeout: cloud ? .seconds(10) : .milliseconds(pixels > 640 ? 1200 : 500),
                             interim: interim, allowPlaceholder: pixels <= 640) { ready in
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                                  options: options, resultHandler: ready)
        }
        if !Task.isCancelled, pixels <= 640, let result, let cg = result.cgImage,
           cg.width <= 1280, cg.height <= 1280 {
            lock.withLock {
                let cost = cg.bytesPerRow * cg.height
                if generation == ticket, cost <= thumbs.totalCostLimit {
                    // A late list callback must not replace a sharper gallery cover.
                    if let better = thumbs.object(forKey: key)?.cgImage,
                       max(better.width, better.height) > max(cg.width, cg.height) { return }
                    thumbs.setObject(result, forKey: key, cost: cost)
                }
            }
        }
        return result
    }

    static func live(_ asset: PHAsset, pixels: CGFloat, cloud: Bool = false) async -> PHLivePhoto? {
        guard asset.mediaSubtypes.contains(.photoLive) else { return nil }
        let options = PHLivePhotoRequestOptions()
        options.isNetworkAccessAllowed = cloud
        options.deliveryMode = .highQualityFormat
        let size = CGSize(width: pixels, height: pixels)
        return await request(timeout: cloud ? .seconds(12) : .seconds(2)) { ready in
            PHImageManager.default().requestLivePhoto(for: asset, targetSize: size, contentMode: .aspectFit,
                                                     options: options, resultHandler: ready)
        }
    }

    static func video(_ asset: PHAsset, cloud: Bool = false) async -> AVPlayerItem? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = cloud
        options.deliveryMode = .automatic
        return await request(timeout: cloud ? .seconds(15) : .seconds(2)) { ready in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options, resultHandler: ready)
        }
    }
}

extension PreviewSource {
    enum Origin { case photos, downloads, cloud, source }
    struct Frame {
        let image: UIImage
        let origin: Origin
    }

    func localFrame(pixels: Int, interim: (@MainActor (UIImage) -> Void)? = nil) async -> Frame? {
        let match = await match()
        guard !Task.isCancelled else { return nil }
        if let asset = match.asset,
           let image = await AlbumPreview.image(asset, pixels: pixels, interim: interim) {
            return Frame(image: image, origin: .photos)
        }
        guard !Task.isCancelled else { return nil }
        let download = await match.download()
        if let local = download, item.kind != .video {
            for url in local.still == local.main ? [local.main] : [local.main, local.still] {
                guard !Task.isCancelled else { return nil }
                if !FileManager.default.isReadableFile(atPath: url.path) { continue }
                if pixels > 640, let interim {
                    for size in [640, 280] {
                        if let cached = await ImagePipeline.shared.cached(url, pixels: size) {
                            await interim(cached)
                            break
                        }
                    }
                }
                if let image = await ImagePipeline.shared.load(url, site: site, pixels: pixels) {
                    return Frame(image: image, origin: .downloads)
                }
            }
        }
        if let local = download, item.kind == .video,
           let image = await PreviewPoster.frame(local.main, pixels: pixels) {
            return Frame(image: image, origin: .downloads)
        }
        if pixels > 640, let asset = match.asset,
           let image = await AlbumPreview.image(asset, pixels: pixels, cloud: true, interim: interim) {
            return Frame(image: image, origin: .cloud)
        }
        return nil
    }

    func picture(full: Bool, thumbnailPixels: Int = 640, interim: @escaping @MainActor (UIImage) -> Void) async -> Frame? {
        let pixels = full ? 2880 : (thumbnailPixels == 280 ? 280 : 640)
        if let local = await localFrame(pixels: pixels, interim: interim) { return local }
        guard !Task.isCancelled else { return nil }
        let pipeline = ImagePipeline.shared
        if !full {
            let urls = [item.preview].compactMap { $0 } + remoteImages
            guard let image = await pipeline.fetch(urls, site: site, full: false, thumbnailPixels: pixels) else { return nil }
            return Frame(image: image, origin: .source)
        }
        // A cached thumbnail must never hold up a ready full-size image.
        var warm = false
        for side in [640, 280] {
            for url in [item.preview, remoteImages.first].compactMap({ $0 }) {
                if let cached = await pipeline.cached(url, pixels: side) {
                    await interim(cached)
                    warm = true
                    break
                }
            }
            if warm { break }
        }
        guard !Task.isCancelled else { return nil }
        let small = Task { [warm] in
            if !warm, let url = item.preview, !remoteImages.contains(url),
               let image = await pipeline.load(url, site: site, pixels: 640), !Task.isCancelled {
                await interim(image)
            }
        }
        defer { small.cancel() }
        guard let large = await pipeline.fetch(remoteImages, site: site, full: true) else { return nil }
        return Frame(image: large, origin: .source)
    }
}

enum PreviewPoster {
    private struct Key: Hashable, Sendable {
        let source: String
        let pixels: Int
    }

    #if MAIN_APP
    private static let frames = PreviewWorkQueue<Key, UIImage>(limit: 2)
    #else
    private static let frames = PreviewWorkQueue<Key, UIImage>(limit: 1, backlog: 24)
    #endif

    static func frame(_ url: URL, pixels: Int) async -> UIImage? {
        guard !Task.isCancelled, url.isFileURL,
              let stamp = StorageMaintenance.Stamp(url), stamp.bytes > 0,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let side = min(PreviewLimits.displaySide, max(1, pixels))
        let source = stamp.cacheKey(url)
        let key = Key(source: source, pixels: side)
        let lookup = await ImagePipeline.shared.poster(source, pixels: side)
        if let hit = lookup.image {
            return !Task.isCancelled && StorageMaintenance.Stamp(url) == stamp ? hit : nil
        }
        let frame = await frames.value(for: key, urgent: side <= 192 || side > 640) {
            guard !Task.isCancelled, StorageMaintenance.Stamp(url) == stamp else { return nil }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: side, height: side)
            return await withTaskCancellationHandler {
                for seconds in [1.0, 0.0] {
                    guard !Task.isCancelled else { return nil }
                    if let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) {
                        guard !Task.isCancelled, StorageMaintenance.Stamp(url) == stamp else { return nil }
                        let result = UIImage(cgImage: image.image)
                        await ImagePipeline.shared.rememberPoster(result, source: source, pixels: side, version: lookup.version)
                        return result
                    }
                }
                return nil
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        }
        guard !Task.isCancelled, StorageMaintenance.Stamp(url) == stamp else { return nil }
        return frame
    }
}

/// Standalone progress is visible only while there are no pixels to show.
struct PreviewWait: View {
    @State private var visible = false
    var body: some View {
        Group {
            if visible { ProgressView().controlSize(.small) }
            else { Color.clear.frame(width: 1, height: 1) }
        }
        .allowsHitTesting(false)
        .task {
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            visible = true
        }
    }
}

struct PreviewPicture<Content: View>: View {
    let source: PreviewSource
    var full = false
    var showsProgress = true
    var trace: UUID? = nil
    var thumbnailPixels = 640
    @ViewBuilder let content: (UIImage) -> Content
    @State private var bitmap: UIImage?
    @State private var displayed: UUID?
    @State private var renderedURL: URL?
    @State private var failed = false
    @State private var revision = 0
    @State private var generation = UUID()
    private struct Request: Equatable {
        let source: PreviewSource
        let full: Bool
        let thumbnailPixels: Int
        let revision: Int
    }

    var body: some View {
        ZStack {
            if let bitmap, displayed == source.item.id {
                content(bitmap)
            } else if failed {
                if full {
                    Button("重新加载", systemImage: "arrow.clockwise") { revision += 1 }
                        .buttonStyle(PhotoControlStyle(inset:18))
                } else { SiteBadge(site: source.site) }
            } else if showsProgress { PreviewWait() }
        }
        .task(id: Request(source: source, full: full, thumbnailPixels: thumbnailPixels, revision: revision)) {
            let started = RequestTrace.now
            let ticket = UUID()
            generation = ticket
            failed = false
            if displayed != source.item.id { bitmap = nil; renderedURL = nil }
            let requestedURL = source.remoteImages.first
            let frame = await source.picture(full: full, thumbnailPixels: thumbnailPixels) { preview in
                guard !Task.isCancelled, ticket == generation, bitmap == nil || renderedURL != requestedURL else { return }
                displayed = source.item.id
                renderedURL = requestedURL
                bitmap = preview
            }
            guard !Task.isCancelled, ticket == generation else { return }
            generation = UUID()
            if full {
                let origin=frame.map {String(describing:$0.origin)} ?? (bitmap == nil ? "unavailable":"thumbnail")
                DiagnosticLog.record(origin=="unavailable" ? .decodingError:.lookup,elapsedMS:RequestTrace.elapsed(started),
                    trace:trace,fields:RequestTrace.media(source.item).merging(["stage":"photo.full","outcome":origin]){$1})
            }
            if let frame {
                #if MAIN_APP && canImport(UIKit)
                if !full {ActivityArtwork.remember(frame.image,item:source.item)}
                #endif
                displayed = source.item.id
                renderedURL = requestedURL
                bitmap = frame.image
            } else {
                // Never pass the previous selection off as the new format
                // after the specific rendition the user chose has failed.
                if renderedURL != requestedURL { bitmap = nil }
                failed = bitmap == nil
            }
        }
        .onDisappear { generation = UUID() }
    }
}

struct MediaThumbnail: View {
    let source: PreviewSource
    var showsProgress = true
    var postCover = false
    var thumbnailPixels = 640
    var body: some View {
        Color.well.overlay {
            PreviewPicture(source: source, showsProgress: showsProgress, thumbnailPixels: thumbnailPixels) { image in
                Image(uiImage: image).resizable().scaledToFill()
                    #if MAIN_APP
                    .onChange(of:ObjectIdentifier(image),initial:true) {_,_ in
                        if postCover {ActivityArtwork.rememberCover(image,itemID:source.item.id)}
                    }
                    #endif
            }
        }.clipped().allowsHitTesting(false)
    }
}
