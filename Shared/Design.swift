import SwiftUI
import UIKit
import ImageIO

struct TideToggle:View {
    let title:LocalizedStringKey
    @Binding var isOn:Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    init(_ title:LocalizedStringKey,isOn:Binding<Bool>){
        self.title=title
        self._isOn=isOn
    }
    var body:some View {
        Toggle(isOn:$isOn) {
            HStack(spacing:8) {
                Text(title)
                if differentiate || contrast == .increased {
                    Spacer(minLength:0)
                    Text(isOn ? tr("已开启"):tr("已关闭"))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .toggleStyle(.switch)
        .tint(contrast == .increased ? Color.strongSwitchTrack:Color.switchTrack)
    }
}
struct TideBackground:View {
    var body:some View { Color.canvas.ignoresSafeArea() }
}
extension View {
    func panel()->some View {
        padding(18).background(Color.surface,in:.rect(cornerRadius:24))
    }
}
struct SiteBadge:View {
    let site:Site
    var glyph:String {
        switch site {
        case .red:return "book.closed"
        case .bili:return "play.tv"
        case .douyin:return "music.note"
        case .weibo:return "antenna.radiowaves.left.and.right"
        case .youtube:return "play.rectangle"
        case .web:return "globe"
        }
    }
    var body:some View {
        Image(systemName:glyph).font(.title3.weight(.medium)).foregroundStyle(Color.tide)
            .frame(width:36,height:36).accessibilityHidden(true)
    }
}

actor ImagePipeline {
    static let shared = ImagePipeline()
    private let cache = NSCache<NSString, UIImage>()
    private enum Result {
        case ready(UIImage), unavailable, retry
        // The lease stays alive only while this transfer's readers need it.
        case input(@Sendable (Int) async -> UIImage?)
    }
    private struct Reader {
        let pixels: Int
        let reply: CheckedContinuation<Result, Never>
    }
    private struct Flight {
        let ticket: UUID
        let cacheVersion: UUID
        let source: String
        let url: URL
        let site: Site
        var task: Task<Void, Never>?
        var subscribers: [UUID: Reader]
        var pixels: Int { subscribers.values.reduce(0) { max($0, $1.pixels) } }
    }
    private var flights = [String: Flight]()
    private var waiting = [String]()
    private var running = [UUID: Int]()
    private var generation = UUID()
    private var cacheVersion = UUID()
    private let network: URLSession

    init(network: URLSession? = nil) {
        #if MAIN_APP
        cache.totalCostLimit = 64 * 1024 * 1024
        #else
        cache.totalCostLimit = 16 * 1024 * 1024
        #endif
        cache.countLimit = 192
        self.network = network ?? PreviewLimits.session(seconds: 24)
    }

    // Memory pressure must not cancel the image a visible row is waiting for.
    func trimMemory() {
        cacheVersion = UUID()
        cache.removeAllObjects()
    }

    func purge() {
        generation = UUID()
        trimMemory()
        let pending = flights
        flights.removeAll()
        waiting.removeAll()
        for job in pending.values {
            job.task?.cancel()
            for reader in job.subscribers.values { reader.reply.resume(returning: .unavailable) }
        }
    }

    private func sourceKey(_ url: URL) -> String {
        guard url.isFileURL, let stamp = StorageMaintenance.Stamp(url) else { return url.absoluteString }
        // A retry can replace a file at exactly the same path.
        return stamp.cacheKey(url)
    }

    private func cached(_ source: String, pixels: Int) -> UIImage? {
        if let hit = cache.object(forKey: (source + "#\(pixels)") as NSString) { return hit }
        // Never promote a row cover to a gallery or a full-size rendition.
        return pixels == 280 ? cache.object(forKey: (source + "#640") as NSString) : nil
    }

    func cached(_ url: URL, pixels: Int) -> UIImage? {
        cached(sourceKey(url), pixels: pixels)
    }

    // Native video frames spend the existing image budget. Never substitute
    // a 300 px download cover for the gallery's 640 px rendition.
    func poster(_ source: String, pixels: Int) -> (image: UIImage?, version: UUID) {
        guard pixels <= 640 else { return (nil, cacheVersion) }
        let key = "poster:" + source
        let hit = cached(key, pixels: pixels) ?? (pixels == 280 ? cached(key, pixels: 300) : nil)
        return (hit, cacheVersion)
    }

    func rememberPoster(_ image: UIImage, source: String, pixels: Int, version: UUID) {
        guard !Task.isCancelled, version == cacheVersion, pixels <= 640 else { return }
        remember(image, key: "poster:" + source + "#\(pixels)")
    }

    private func remember(_ image: UIImage, key: String) {
        guard let cg = image.cgImage else { return }
        let cost = cg.bytesPerRow * cg.height
        if cost <= cache.totalCostLimit { cache.setObject(image, forKey: key as NSString, cost: cost) }
    }

    /// Prefer an already visible mirror to waiting for the first CDN. If a
    /// gallery thumbnail is still loading, join it without starting a request
    /// or keeping a large full-screen viewer download alive.
    func existingPreview(_ urls: [URL], site: Site, join: Bool = true) async -> UIImage? {
        var pending: (URL, Int)?
        for url in urls {
            guard !Task.isCancelled else { return nil }
            let source = sourceKey(url)
            for pixels in [640, 280, 2880] {
                let key = source + "#\(pixels)"
                if let image = cache.object(forKey: key as NSString) { return image }
                if join, pending == nil, pixels == 640, let job = flights[key] { pending = (url, job.pixels) }
            }
        }
        guard let (url, pixels) = pending,
              case let .ready(image) = await read(url, site: site, pixels: pixels, startIfMissing: false),
              !Task.isCancelled else { return nil }
        return image
    }

    func load(_ url: URL, site: Site, pixels: Int) async -> UIImage? {
        if case let .ready(image) = await read(url, site: site, pixels: pixels), !Task.isCancelled { return image }
        return nil
    }

    // Row and grid thumbnails have the same input byte ceiling. Use one
    // request for both while keeping full-size and avatar budgets separate.
    // Stop the transfer only when the last consumer leaves the screen.
    private func read(_ url: URL, site: Site, pixels: Int, startIfMissing: Bool = true) async -> Result {
        guard !Task.isCancelled else { return .unavailable }
        let source = sourceKey(url)
        if let image = cached(source, pixels: pixels) { return .ready(image) }
        let key = source + "#\(pixels == 280 ? 640 : pixels)"
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                guard !Task.isCancelled else { waiter.resume(returning: .unavailable); return }
                let reader = Reader(pixels: pixels, reply: waiter)
                if flights[key] != nil {
                    flights[key]?.subscribers[id] = reader
                    return
                }
                guard startIfMissing, pixels > 0, flights.count < 128
                else { waiter.resume(returning: .unavailable); return }
                flights[key] = Flight(ticket: UUID(), cacheVersion: cacheVersion, source: source, url: url, site: site,
                                      subscribers: [id: reader])
                if pixels > 640 { waiting.insert(key, at: 0) } else { waiting.append(key) }
                schedule()
            }
        } onCancel: {
            Task { await self.leave(key: key, id: id) }
        }
    }

    // Host-level connection limits do not protect a multi-site gallery.
    // Bound the entire download + decode lifecycle, including cancellations
    // that have not yet finished releasing their input file.
    private func schedule() {
        #if MAIN_APP
        let limit = 4
        #else
        let limit = 2
        #endif
        while running.count < limit, !waiting.isEmpty {
            let hasLarge = running.values.contains { $0 > 640 }
            guard let index = waiting.firstIndex(where: { !hasLarge || (flights[$0]?.pixels ?? 0) <= 640 })
            else { return }
            let key = waiting.remove(at: index)
            guard let job = flights[key], job.task == nil else { continue }
            let ticket = job.ticket, pixels = job.pixels, url = job.url, site = job.site, connection = network
            running[ticket] = pixels
            flights[key]?.task = Task.detached(priority: pixels > 640 || url.isFileURL ? .userInitiated : .utility) {
                await self.process(key: key, ticket: ticket, url: url, site: site, pixels: pixels, connection: connection)
                await self.released(ticket)
            }
        }
    }

    // Keep the slot until the renderer and its input lease have left scope.
    // Resuming the readers alone does not release the scratch directory.
    private nonisolated func process(key: String, ticket: UUID, url: URL, site: Site, pixels: Int,
                                     connection: URLSession) async {
        let result = await Self.decode(url, site: site, pixels: pixels, connection: connection)
        if case let .input(render) = result {
            let side = await self.requested(key: key, ticket: ticket)
            let image = side > 0 ? await render(side) : nil
            if await self.complete(key: key, ticket: ticket, result: image.map(Result.ready) ?? .unavailable,
                                   rendered: side, canUpgrade: true) { return }
            // A grid reader arrived during the 280px ImageIO call.
            // Resample the same local input once, without another GET.
            let larger = await render(640)
            _ = await self.complete(key: key, ticket: ticket, result: larger.map(Result.ready) ?? .unavailable,
                                    rendered: 640)
        } else {
            _ = await self.complete(key: key, ticket: ticket, result: result, rendered: pixels)
        }
    }

    private func released(_ ticket: UUID) {
        running[ticket] = nil
        schedule()
    }

    private func leave(key: String, id: UUID) {
        guard let subscriber = flights[key]?.subscribers.removeValue(forKey: id) else { return }
        if flights[key]?.subscribers.isEmpty == true {
            if let task = flights.removeValue(forKey: key)?.task { task.cancel() }
            else { waiting.removeAll { $0 == key } }
        }
        subscriber.reply.resume(returning: .unavailable)
    }

    private func requested(key: String, ticket: UUID) -> Int {
        guard let job = flights[key], job.ticket == ticket else { return 0 }
        return job.pixels
    }

    // Check the final demand and retire the flight in a single actor turn.
    private func complete(key: String, ticket: UUID, result: Result, rendered: Int, canUpgrade: Bool = false) -> Bool {
        if canUpgrade, case .ready = result, rendered == 280, let job = flights[key],
           job.ticket == ticket, job.pixels == 640 { return false }
        guard flights[key]?.ticket == ticket, let job = flights.removeValue(forKey: key) else { return true }
        let latest = job.url.isFileURL && sourceKey(job.url) != job.source ? Result.unavailable : result
        if cacheVersion == job.cacheVersion, case let .ready(image) = latest {
            remember(image, key: job.source + "#\(rendered)")
        }
        for reader in job.subscribers.values { reader.reply.resume(returning: latest) }
        return true
    }

    private static func decode(_ url: URL, site: Site, pixels: Int, connection: URLSession) async -> Result {
        do {
            try Task.checkCancellation()
            let file: URL
            let area: PreviewScratch?
            var length: Int?
            if url.isFileURL {
                area = nil
                file = url
            } else {
                let scratch = try PreviewScratch(picture: true)
                area = scratch
                file = scratch.folder.appendingPathComponent("preview")
                var request = Resolver.request(url, site: site)
                request.timeoutInterval = 8
                length = try await PreviewLimits.fetch(request, session: connection, to: file,
                    limit: PreviewLimits.picture(pixels), quota: scratch.quota)
            }
            try Task.checkCancellation()
            return .input { [area, length] side in
                defer { withExtendedLifetime(area) {} }
                guard !Task.isCancelled else { return nil }
                let input = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(file as CFURL, input),
                      let version = PhotoInspector.details(source, for: url, bytes: length),
                      PreviewLimits.validCanvas(width: version.w, height: version.h) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: min(side, PreviewLimits.displaySide)
                ]
                guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                      !Task.isCancelled else { return nil }
                if !url.isFileURL { await PhotoInspector.shared.remember(version) }
                return Task.isCancelled ? nil : UIImage(cgImage: thumb)
            }
        } catch PreviewLimits.Issue.temporaryServer { return .retry }
        catch is URLError {
            return Task.isCancelled || url.isFileURL ? .unavailable : .retry
        } catch {
            return .unavailable
        }
    }

    func fetch(_ urls: [URL], site: Site, full: Bool, thumbnailPixels: Int = 640) async -> UIImage? {
        let purge = generation
        var budget = PreviewLimits.PictureAttempts()
        var seen = Set<URL>()
        var candidates = urls.filter { seen.insert($0).inserted }
        let limit = RetryPolicy.count(Space.defaults.object(forKey: "retries") as? Int ?? 2)
        let pixels = full ? 2880 : (thumbnailPixels == 280 ? 280 : 640)
        if !full, candidates.count > 1 {
            for url in candidates {
                guard !Task.isCancelled else { return nil }
                if let image = cached(url, pixels: pixels) { return image }
            }
        }
        for round in 0...limit {
            var retry = [URL]()
            for url in candidates {
                guard !Task.isCancelled, generation == purge else { return nil }
                if let image = cached(url, pixels: pixels) { return image }
                guard budget.allow(url) else { continue }
                switch await read(url, site: site, pixels: pixels) {
                case .ready(let image): return Task.isCancelled ? nil : image
                case .retry: retry.append(url)
                case .unavailable, .input: break
                }
            }
            // Prefer a working mirror over sleeping on a failed or expired URL.
            guard budget.remaining > 0, !retry.isEmpty, round < limit else { return nil }
            candidates = retry
            do { try await Task.sleep(for: .milliseconds(300 * (round + 1))) } catch { return nil }
        }
        return nil
    }

    #if DEBUG && targetEnvironment(simulator)
    func subscriberCount() -> Int { flights.values.reduce(0) { $0 + $1.subscribers.count } }
    #endif
}
struct Thumb:View {
    let url:URL?
    let site:Site
    var fallback:URL?=nil
    @State private var image:UIImage?
    @State private var failed=false
    var body:some View {
        Color.well.overlay {
            if let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else if failed || url==nil {SiteBadge(site:site)}
            else {PreviewWait()}
        }.clipped().task(id:url) {
            image=nil;failed=false
            let img=await ImagePipeline.shared.fetch([url,fallback].compactMap{$0},site:site,full:false,thumbnailPixels:280)
            guard !Task.isCancelled else{return}
            image=img;failed=img==nil
        }
    }
}
struct AuthorAvatar:View {
    let post:Post
    @State private var image:UIImage?
    var body:some View {
        ZStack {
            Circle().fill(Color.secondary.opacity(0.12))
            if let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else {Image(systemName:"person.fill").foregroundStyle(.secondary)}
        }
        .frame(width:40,height:40).clipShape(.circle).accessibilityHidden(true)
        .task(id:post.id){
            image=nil
            var icons=[URL]()
            if let u=post.avatar {icons.append(u)}
            if let siteURL=post.site.ref?.address ?? post.source.absoluteString.address,
               let icon=URL(string:"/favicon.ico",relativeTo:siteURL)?.absoluteURL {icons.append(icon)}
            for u in icons {
                guard !Task.isCancelled else{return}
                if let result=await ImagePipeline.shared.load(u,site:post.site,pixels:120){
                    if !Task.isCancelled {image=result}
                    break
                }
            }
        }
    }
}
