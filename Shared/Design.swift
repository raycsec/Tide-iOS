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
    }
    private struct Flight {
        let ticket: UUID
        let url: URL
        let site: Site
        let pixels: Int
        var task: Task<Void, Never>?
        var subscribers: [UUID: CheckedContinuation<Result, Never>]
    }
    private var flights = [String: Flight]()
    private var waiting = [String]()
    private var running = [UUID: Int]()
    private var generation = UUID()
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

    func purge() {
        generation = UUID()
        cache.removeAllObjects()
        let pending = flights
        flights.removeAll()
        waiting.removeAll()
        for job in pending.values {
            job.task?.cancel()
            for waiter in job.subscribers.values { waiter.resume(returning: .unavailable) }
        }
    }

    private func cacheKey(_ url: URL, pixels: Int) -> String {
        url.absoluteString + "#" + String(pixels)
    }

    func cached(_ url: URL, pixels: Int) -> UIImage? {
        cache.object(forKey: cacheKey(url, pixels: pixels) as NSString)
    }

    /// Prefer an already visible mirror to waiting for the first CDN. If a
    /// gallery thumbnail is still loading, join it without starting a request
    /// or keeping a large full-screen viewer download alive.
    func existingPreview(_ urls: [URL], site: Site, join: Bool = true) async -> UIImage? {
        var pending: (URL, Int)?
        for url in urls {
            guard !Task.isCancelled else { return nil }
            for pixels in [640, 280, 2880] {
                let key = cacheKey(url, pixels: pixels)
                if let image = cache.object(forKey: key as NSString) { return image }
                if join, pending == nil, pixels <= 640, flights[key] != nil { pending = (url, pixels) }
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

    // One underlying request per size. A disappearing cell leaves immediately.
    // Stop the transfer only when the last consumer leaves the screen.
    private func read(_ url: URL, site: Site, pixels: Int, startIfMissing: Bool = true) async -> Result {
        guard !Task.isCancelled else { return .unavailable }
        if let image = cached(url, pixels: pixels) { return .ready(image) }
        let key = cacheKey(url, pixels: pixels)
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                guard !Task.isCancelled else { waiter.resume(returning: .unavailable); return }
                if flights[key] != nil {
                    flights[key]?.subscribers[id] = waiter
                    return
                }
                guard startIfMissing, pixels > 0, flights.count < 128
                else { waiter.resume(returning: .unavailable); return }
                flights[key] = Flight(ticket: UUID(), url: url, site: site, pixels: pixels,
                                      subscribers: [id: waiter])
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
                let result = await Self.decode(url, site: site, pixels: pixels, connection: connection)
                await self.complete(key: key, ticket: ticket, result: result)
            }
        }
    }

    private func leave(key: String, id: UUID) {
        guard let subscriber = flights[key]?.subscribers.removeValue(forKey: id) else { return }
        if flights[key]?.subscribers.isEmpty == true {
            if let task = flights.removeValue(forKey: key)?.task { task.cancel() }
            else { waiting.removeAll { $0 == key } }
        }
        subscriber.resume(returning: .unavailable)
    }

    private func complete(key: String, ticket: UUID, result: Result) {
        running[ticket] = nil
        defer { schedule() }
        guard flights[key]?.ticket == ticket, let job = flights.removeValue(forKey: key) else { return }
        if case let .ready(image) = result, let cg = image.cgImage {
            let cost = cg.bytesPerRow * cg.height
            if cost <= cache.totalCostLimit { cache.setObject(image, forKey: key as NSString, cost: cost) }
        }
        for waiter in job.subscribers.values { waiter.resume(returning: result) }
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
            defer { withExtendedLifetime(area) {} }
            try Task.checkCancellation()
            let input = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(file as CFURL, input),
                  let version = PhotoInspector.details(source, for: url, bytes: length),
                  PreviewLimits.validCanvas(width: version.w, height: version.h) else { return .unavailable }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: min(pixels, PreviewLimits.displaySide)
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  !Task.isCancelled else { return .unavailable }
            if !url.isFileURL { await PhotoInspector.shared.remember(version) }
            return Task.isCancelled ? .unavailable : .ready(UIImage(cgImage: thumb))
        } catch PreviewLimits.Issue.temporaryServer { return .retry }
        catch is URLError {
            return Task.isCancelled || url.isFileURL ? .unavailable : .retry
        } catch {
            return .unavailable
        }
    }

    func fetch(_ urls: [URL], site: Site, full: Bool) async -> UIImage? {
        let purge = generation
        var budget = PreviewLimits.PictureAttempts()
        var seen = Set<URL>()
        var candidates = urls.filter { seen.insert($0).inserted }
        let limit = RetryPolicy.count(Space.defaults.object(forKey: "retries") as? Int ?? 2)
        let pixels = full ? 2880 : 640
        for round in 0...limit {
            var retry = [URL]()
            for url in candidates {
                guard !Task.isCancelled, generation == purge else { return nil }
                if let image = cached(url, pixels: pixels) { return image }
                guard budget.allow(url) else { continue }
                switch await read(url, site: site, pixels: pixels) {
                case .ready(let image): return Task.isCancelled ? nil : image
                case .retry: retry.append(url)
                case .unavailable: break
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
            let img=await ImagePipeline.shared.fetch([url,fallback].compactMap{$0},site:site,full:false)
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
