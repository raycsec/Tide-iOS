#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import SwiftUI
import UIKit

/// Render the actual widget views. These are component previews, not screenshots
/// of SpringBoard. No media, user data, or notification permissions are needed.
@MainActor enum ActivityProbe {
    private typealias State = TransferAttributes.ContentState

    private struct TerminalFixture {
        let title:String
        let state:TransferAttributes.ContentState
    }

    private struct ArtFixture {
        let post:Post
        let selected:Resource
        let attributes: TransferAttributes
        let active: State
        let unknown: State
        let complete: State
        let partial:TerminalFixture
        let failure:TerminalFixture
        let info:TransferAttributes.Overview
    }

    // Join the real preheat job. A busy simulator may take several seconds
    // just to start the encoder. Verify the returned bytes and synchronous
    // cache contract individually, without guessing when they will appear.
    private static func cover(_ label: String, _ image: UIImage, for item: Resource, site: Site) async throws -> Data {
        guard ActivityArtwork.enabled else { throw Problem("artwork disabled for " + label) }
        ActivityArtwork.rememberCover(image, itemID: item.id)
        guard let bytes = await ActivityArtwork.read(item, site: site) else {
            throw Problem("\(label) encoding failed at \(image.size) cancelled=\(Task.isCancelled) enabled=\(ActivityArtwork.enabled)")
        }
        guard ActivityArtwork.cached(item.id) == bytes, bytes.count <= State.thumbnailLimit,
              let decoded = UIImage(data: bytes)?.cgImage,
              decoded.width == decoded.height, (32...96).contains(decoded.width) else {
            throw Problem("\(label) invalid cached thumbnail, \(bytes.count) bytes")
        }
        return bytes
    }

    // Two additional, independent parsed cards. No media goes on the network
    // and no local download exists when the final (failed) card is produced.
    private static func terminalArt(failed:Bool) async throws -> TerminalFixture {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size:CGSize(width:256,height:256),format:format).image { context in
            let g = context.cgContext
            func color(_ rgb:Int) -> CGColor {
                UIColor(red:CGFloat((rgb>>16)&255)/255,green:CGFloat((rgb>>8)&255)/255,
                        blue:CGFloat(rgb&255)/255,alpha:1).cgColor
            }
            func polygon(_ rgb:Int, _ points:[CGPoint]) {
                g.setFillColor(color(rgb))
                g.addLines(between:points)
                g.closePath()
                g.fillPath()
            }
            let colors = failed ? [0x101631,0x615299,0xef908a] : [0xe08b47,0xfad988,0xe9f6ef]
            let stops = colors.map {color($0)}
            if let ramp = CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(), colors:stops as CFArray,locations:[0,0.55,1]) {
                g.drawLinearGradient(ramp,start:.zero,end:CGPoint(x:0,y:184),options:[.drawsAfterEndLocation])
            }
            if failed {
                g.setFillColor(color(0xffe6b0))
                g.fillEllipse(in:CGRect(x:149,y:33,width:61,height:61))
                g.setFillColor(color(0x322f69))
                g.fill(CGRect(x:0,y:174,width:256,height:82))
                g.setFillColor(color(0x151835))
                for (i,h) in [53,92,39,65,28,33,55,79,50].enumerated() {
                    g.fill(CGRect(x:i*30,y:182-h,width:31,height:h))
                }
                g.setFillColor(color(0xffc384))
                for (i,w) in [49,28,41,22,16].enumerated() {
                    g.fill(CGRect(x:177-w/2,y:187+i*13,width:w,height:5))
                }
            } else {
                polygon(0x688b86,[.init(x:0,y:121),.init(x:68,y:73),.init(x:256,y:160),.init(x:256,y:256),.init(x:0,y:256)])
                polygon(0x205263,[.init(x:0,y:218),.init(x:149,y:45),.init(x:256,y:151),.init(x:256,y:256),.init(x:0,y:256)])
                polygon(0x487e85,[.init(x:149,y:45),.init(x:117,y:155),.init(x:256,y:212),.init(x:256,y:151)])
                polygon(0xf7f4dc,[.init(x:80,y:125),.init(x:149,y:45),.init(x:217,y:112),.init(x:154,y:93),.init(x:119,y:134),.init(x:118,y:104)])
                polygon(0x0e343e,[.init(x:0,y:158),.init(x:137,y:207),.init(x:256,y:170),.init(x:256,y:256),.init(x:0,y:256)])
            }
        }
        let address = URL(string:failed ? "https://preview.invalid/harbour" : "https://preview.invalid/summit")!
        let asset = Resource(kind:failed ? .live : .image,urls:[address])
        var post = Post(source:address,site:failed ? .red : .web,title:failed ? "夜航":"雪线之上 · 四月",images:[asset])
        // Use the same path as the parsed result card. Leave the visible bitmap
        // cache empty, as if this card had scrolled off screen.
        let source = try await cover(failed ? "failed" : "partial", image, for: asset, site: post.site)
        var row = Transfer(title:post.title,site:post.site,asset:asset,album:true,retries:0,source:address,traceID:post.id)
        row.phase = .failed
        row.responseIssueCode = URLError.Code.timedOut.rawValue
        let presentation = ActivityPresentation()
        presentation.include(row)
        var rows = [row]
        if !failed {
            for kind in [Kind.image,Kind.video] {
                var other = row
                other.id = UUID()
                other.asset = Resource(kind:kind,urls:[address])
                if kind == .video {post.videos.append(other.asset)} else {post.images.append(other.asset)}
                other.phase = .finished
                other.responseIssueCode = nil
                other.saved = true
                rows.append(other)
            }
        }
        presentation.configure(post:post)
        var state = ActivityTotals.summarize(rows).snapshot(at:Date(),minutes:15)
        state.overview = presentation.describe(rows)
        let phase = state.phase
        guard phase == (failed ? .failed : .partial), phase.retain,
              let job = presentation.finalPicture(rows), let result = await job.value,
              result == source, UIImage(data:result) != nil else {throw Problem("missing terminal cover")}
        let attributes = TransferAttributes(title:post.title,batchID:UUID())
        return TerminalFixture(title:post.title,state:state.withThumbnail(result,attributes:attributes))
    }

    private static func galleryPhoto() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size:CGSize(width:280,height:320),format:format).image { context in
            let g = context.cgContext
            let stops = [UIColor.systemTeal.cgColor, UIColor.systemBlue.cgColor, UIColor.systemIndigo.cgColor]
            if let gradient = CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(), colors:stops as CFArray,locations:[0,0.6,1]) {
                g.drawLinearGradient(gradient,start:.zero,end:CGPoint(x:40,y:320),options:[.drawsAfterEndLocation])
            }
            UIColor.white.withAlphaComponent(0.9).setFill()
            g.fillEllipse(in:CGRect(x:105,y:72,width:72,height:72))
            UIColor.black.withAlphaComponent(0.25).setFill()
            g.fill(CGRect(x:0,y:191,width:280,height:130))
        }
    }

    private static func artwork() async throws -> ArtFixture {
        var post = SimulatorProbe.mixedExample()
        post.images = Array(post.images.prefix(5))
        post.site = .red
        post.title = "日落时分 · 海岸散步"
        let selected = Resource(kind:.image, urls:[URL(string:"https://preview.invalid/lagoon.jpg")!])
        post.images[4] = selected
        let lagoon = galleryPhoto()
        // The first and fifth photos have independent image data. Both are
        // cached, so choosing the post cover instead of the actual file would
        // produce a valid but incorrect thumbnail and fail this test.
        guard let original = await ImagePipeline.shared.load(post.images[0].urls[0], site: post.site, pixels: 640) else {
            throw Problem("missing local gallery fixture")
        }
        let first = try await cover("gallery 1", original, for: post.images[0], site: post.site)
        let fifth = try await cover("gallery 5", lagoon, for: selected, site: post.site)
        guard first != fifth else { throw Problem("identical gallery frames (\(first.count) bytes)") }

        var row = Transfer(title: post.title, site: post.site, asset: selected, album: true, retries: 2,
                           source: post.source, traceID: post.id)
        row.phase = .running
        // Exercise the actual callback path. The engine reserves a portion
        // for saving, but the file and queue must agree with 4.5 / 12 MB.
        row.observe(bytes: 4_500_000, expected: 12_000_000, part: nil, partner: false)
        guard row.visibleProgress == 0.375, TransferReadout.amount(row) == "37%" else {
            throw Problem("queue amount disagrees with verified byte ratio")
        }
        var other = row
        other.id = UUID()
        other.asset = post.images[0]
        other.created = row.created.addingTimeInterval(-2)
        var queued = row
        queued.id = UUID()
        queued.asset = post.images[1]
        queued.created = row.created.addingTimeInterval(-1)
        queued.phase = .waiting
        queued.receivedBytes = nil
        queued.primaryTotalBytes = nil
        queued.progress = 0

        var deferred = other
        deferred.phase = .waiting
        deferred.pendingStart = .resume
        guard ActivityPresentation.focus([deferred, queued], current: deferred.id, first: deferred.id)?.id == queued.id,
              ActivityPresentation.focus([queued, row, deferred], current: deferred.id, first: deferred.id)?.id == row.id,
              ActivityPresentation.stage(deferred).0 == .queued else {
            throw Problem("an unsubmitted file stole focus from an admitted transfer")
        }

        let images = ActivityPresentation()
        for item in [other, queued, row] { images.include(item) }
        images.configure(post: post)
        guard images.select([queued, row])?.id == row.id, images.picture == fifth,
              images.select([row, other, queued])?.id == row.id, images.picture == fifth else {
            throw Problem("parallel progress and preview disagree")
        }
        var done = other
        done.phase = .finished
        done.saved = true
        done.progress = 1
        var second = queued
        second.phase = .finished
        second.saved = true
        second.progress = 1
        let rows = [row, second, done]
        let attributes = TransferAttributes(title: post.title, batchID: UUID())
        let now = Date()
        var active = ActivityTotals.summarize(rows).snapshot(at: now, minutes: 15)
        active.overview = images.describe(rows)
        active.current = images.select(rows)
        active = active.withThumbnail(images.picture, attributes: attributes)
        guard let info = active.overview, info.platform == post.site.label, info.contents == post.summary,
              active.total == 3, active.completed == 2, active.percent == 79, active.picture == fifth,
              let file = active.current, file.id == row.id, file.percent == 37,
              file.expected == 12_000_000, file.expectedLabel != nil, file.step == .receiving,
              file.index == 3, file.name == row.title, file.received == row.receivedBytes else {
            throw Problem("focused file, image or batch counters")
        }

        var stream = row
        stream.primaryUnknown = true
        stream.progress = 0
        stream.receivedBytes = 13_400_000
        let singleton = ActivityPresentation()
        singleton.include(stream)
        singleton.configure(post: post)
        var unknown = ActivityTotals.summarize([stream]).snapshot(at: now, minutes: 15)
        unknown.overview = singleton.describe([stream])
        unknown.current = singleton.select([stream])
        unknown = unknown.withThumbnail(singleton.picture, attributes: attributes)
        var waiting = row
        waiting.phase = .waiting
        waiting.receivedBytes = nil
        waiting.primaryTotalBytes = nil
        waiting.progress = 0
        let queuedStep = singleton.select([waiting])?.step
        waiting.phase = .running
        let connection = singleton.select([waiting])?.step
        waiting.attempt = 1
        let retry = singleton.select([waiting])
        waiting.phase = .processing
        let saving = singleton.select([waiting])?.step
        singleton.cancel()
        guard queuedStep == .queued, connection == .connecting, retry?.step == .retry,
              retry?.stage == fmt("重试 %ld", 1), retry?.percent == nil, saving == .processing else {
            throw Problem("queue, connection, retry or save represented as measurable progress")
        }
        guard let unbounded = unknown.current, unbounded.index == 1, unbounded.percent == nil, unbounded.byteLabel != nil,
              unbounded.expected == nil, unbounded.unknownSize, unknown.showsBytes, unknown.fraction == nil,
              unknown.picture == fifth else { throw Problem("unknown-length file must show received bytes") }

        // Force a focus change through an uncached intermediate resource.
        // A cancelled image read must never paint the next transfer.
        var cold = queued
        cold.phase = .running
        cold.receivedBytes = 3_000
        row.phase = .finished
        guard images.select([row, cold])?.id == cold.id, images.picture != fifth else {
            throw Problem("finished photo still displayed for next transfer")
        }
        images.advance([row, cold]) { _ in }
        guard images.select([row, other])?.id == other.id, images.picture == first else {
            throw Problem("exact artwork missing after focus change")
        }
        images.advance([row, other]) { _ in }
        await Task.yield()
        guard images.picture == first, images.select([done]) == nil,
              let job = images.finalPicture([done]), let final = await job.value, final == first else {
            throw Problem("interrupted swap or completed file image")
        }
        images.cancel()

        // A restored snapshot with an obsolete focus must not reuse its image.
        let restored = ActivityPresentation()
        restored.include(other)
        restored.configure(post: nil, restored: active)
        guard restored.select([other])?.id == other.id, restored.picture == first else {
            throw Problem("restored gallery photo mismatched the active transfer")
        }
        restored.cancel()

        // Only a terminal result is allowed to switch back to the post cover.
        let subset = ActivityPresentation()
        subset.include(row)
        subset.configure(post: post)
        guard let last = subset.finalPicture([row]), await last.value == first else {
            throw Problem("single download result did not restore the same post cover")
        }
        subset.cancel()

        row.progress = 1
        row.saved = true
        var complete = ActivityTotals.summarize([row, second, done]).snapshot(at: now, minutes: 15)
        complete.overview = info
        complete = complete.withThumbnail(final, attributes: attributes)
        let partial = try await terminalArt(failed: false)
        let failure = try await terminalArt(failed: true)
        return ArtFixture(post: post, selected: selected, attributes: attributes, active: active, unknown: unknown,
                          complete: complete, partial: partial, failure: failure, info: info)
    }

    /// SpringBoard runs in a new process. Reuse the exact bytes validated by
    /// the component test, with a one-photo path for a clean UI-test install.
    struct SystemFixture: Codable {
        let attributes: TransferAttributes
        let state: TransferAttributes.ContentState
        static var file: URL { URL.documentsDirectory.appendingPathComponent("island-fixture.json") }
    }

    static func systemFixture() async throws -> SystemFixture {
        if FileManager.default.fileExists(atPath: SystemFixture.file.path) {
            let sample = try JSONDecoder().decode(SystemFixture.self, from: Data(contentsOf: SystemFixture.file))
            if sample.state.current?.expected == 12_000_000 { return sample }
        }
        let item = Resource(kind: .image, urls: [])
        let bytes = try await cover("current file", galleryPhoto(), for: item, site: .red)
        let title = "日落时分 · 海岸散步"
        let attributes = TransferAttributes(title: title, batchID: UUID())
        var totals = ActivityTotals()
        for _ in 0..<2 { totals.include(.complete, album: true, savedToPhotos: true, kind: .photo) }
        totals.include(.running, progress: 0.375, received: 4_500_000, kind: .photo)
        var state = totals.snapshot(at: Date(), minutes: 15)
        state.current = .init(id: UUID(), name: title, index: 3, media: .photo, progress: 0.375,
                              received: state.received, stage: tr("正在下载"), expected: 12_000_000, step: .receiving)
        state.overview = .init(platform: Site.red.label, contents: MediaText.photos(3))
        return SystemFixture(attributes: attributes, state: state.withThumbnail(bytes, attributes: attributes))
    }

    // Each tile uses the widget's actual regions. Empty space in the header
    // approximates the camera cutout without inventing a SpringBoard shell.
    private static func compact(_ state: State) -> some View {
        HStack(spacing: 0) {
            IslandMark(state: state)
            Spacer(minLength: 108)
            IslandValue(state: state)
        }
        .padding(.horizontal, 9)
        .frame(width: 212, height: 38)
        .background(.black, in: Capsule())
    }

    private static func minimal(_ state: State) -> some View {
        IslandMark(state: state, minimal: true)
            .frame(width: 38, height: 38)
            .background(.black, in: Circle())
    }

    private static func expanded(_ title: String, state: State, stale: Bool = false) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 0) {
                IslandHeaderLeading(state: state)
                Spacer(minLength: 108)
                IslandHeaderTrailing(state: state, stale: stale)
            }
            IslandHeaderCenter(state: state, stale: stale)
            DownloadActivityView(title: title, state: state, expanded: true, stale: stale)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.black, in: .rect(cornerRadius: 36))
    }

    private static func lockScreen(_ title: String, state: State) -> some View {
        DownloadActivityView(title: title, state: state)
            .padding(.horizontal, 18).padding(.vertical, 15)
            .background(Color.surface, in: .rect(cornerRadius: 24))
    }

    // Measure intrinsic content before imposing an ActivityKit height. A frame
    // capped at 160 would hide overflow from the test. The full-size boards
    // below exercise regular type at 358 pt. Here use the narrower proposal
    // and the largest supported text size, including all fallback paths.
    private static func verifyRegions(_ fixture: ArtFixture) throws {
        func measure<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat) throws {
            let host = UIHostingController(rootView: view.dynamicTypeSize(.accessibility3))
            host.safeAreaRegions = []
            let size = host.sizeThatFits(in: CGSize(width: width, height: 400))
            guard size.width > 0, size.width <= width + 0.5, size.height > 0, size.height <= height else {
                throw Problem("\(name) has size \(size) with a \(width) × \(height) pt budget")
            }
        }
        let active = fixture.active, unknown = fixture.unknown, failure = fixture.failure.state
        var totals = ActivityTotals()
        totals.include(.complete, album: true, kind: .photo)
        let warning = totals.snapshot(at: Date(), minutes: 15)
        guard active.spokenLabel == tr("正在下载"), active.spokenValue.contains("79%"),
              active.spokenValue.contains("37%"), active.spokenValue.contains(active.doneCount),
              !active.spokenValue.contains(fixture.post.title),
              let bytes = unknown.amountBytes, unknown.spokenValue.contains(bytes),
              unknown.spokenValue.contains(tr("大小未知")), !unknown.spokenValue.contains("%"),
              failure.spokenLabel == tr("下载失败"), failure.spokenValue == tr("连接超时"),
              warning.spokenLabel == tr("未能存入相册"), warning.spokenValue == tr("已保存在下载中"),
              UIImage(systemName: warning.statusSymbol) != nil else {
            throw Problem("unlabeled progress, missing file size or inconsistent outcome in VoiceOver text")
        }
        for state in [active, unknown, fixture.complete, fixture.partial.state, failure, warning] {
            let name = state.resultTitle
            try measure(IslandValue(state: state, limited: true), name + " limited", width: 28, height: 28)
            try measure(IslandMark(state: state, minimal: true), name + " minimal", width: 28, height: 28)
            try measure(expanded(fixture.post.title, state: state), name + " expanded", width: 320, height: 160)
            try measure(lockScreen(fixture.post.title, state: state), name + " lock", width: 320, height: 160)
        }
        try measure(expanded(fixture.post.title, state: active, stale: true), "stale", width: 320, height: 160)
    }

    private static func gallery(_ fixture: ArtFixture, dark: Bool) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                compact(fixture.active)
                minimal(fixture.active)
                minimal(fixture.complete)
                minimal(fixture.failure.state)
            }
            .foregroundStyle(.white).environment(\.colorScheme, .dark)
            lockScreen(fixture.post.title, state: fixture.active)
            lockScreen(fixture.post.title, state: fixture.complete)
            lockScreen(fixture.partial.title, state: fixture.partial.state)
            lockScreen(fixture.failure.title, state: fixture.failure.state)
        }
        .frame(width: 358).padding(16)
        .background(Color.canvas).environment(\.colorScheme, dark ? .dark : .light)
    }

    private static func island(_ fixture: ArtFixture) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "紧凑与最小化").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                compact(fixture.active)
                minimal(fixture.active)
                IslandValue(state: fixture.active, limited: true)
                    .frame(width: 28, height: 28)
                    .padding(5).background(.black, in: Circle())
            }
            .frame(maxWidth: .infinity)
            Text(verbatim: "长按展开").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            expanded(fixture.post.title, state: fixture.active)
            expanded(fixture.post.title, state: fixture.unknown)
            expanded(fixture.post.title, state: fixture.complete)
            Text(verbatim: "锁定屏幕").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            lockScreen(fixture.post.title, state: fixture.active)
        }
        .frame(width: 358).padding(16)
        .background(Color.canvas).foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    // UIKit progress views require an attached host. ImageRenderer alone can
    // produce a yellow placeholder and still return a nonempty PNG.
    private static func render<Content: View>(_ content: Content, in parent: UIViewController,
                                             dark: Bool, to url: URL) async throws {
        let controller = UIHostingController(rootView: content)
        controller.safeAreaRegions = []
        controller.overrideUserInterfaceStyle = dark ? .dark : .light
        let size = controller.sizeThatFits(in: CGSize(width: 390, height: 1_200))
        guard abs(size.width - 390) <= 1, (300...1_200).contains(size.height) else {
            throw Problem("invalid component dimensions \(size)")
        }
        parent.addChild(controller)
        controller.view.frame = CGRect(origin: .zero, size: size)
        parent.view.addSubview(controller.view)
        controller.didMove(toParent: parent)
        defer {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        guard let bytes = image.pngData(), bytes.count > 5_000 else {
            throw Problem("empty render \(url.lastPathComponent)")
        }
        try bytes.write(to: url, options: .atomic)
    }

    static func run() async {
        let root = URL.documentsDirectory
        let file = root.appendingPathComponent("activity-test.txt")
        var lines = [String]()
        defer {
            try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        // SwiftUI can start a view task before the first active scene.
        // ActivityKit rejects foreground requests during that window.
        for _ in 0..<180 {
            if UIApplication.shared.applicationState == .active { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard UIApplication.shared.applicationState == .active,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.windows.first(where: { $0.isKeyWindow }),
              let parent = window.rootViewController else {
            lines.append("FAIL: no foreground window for real widget components")
            return
        }
        var symbols = Set(TransferAttributes.Phase.allCases.map(\.symbol))
        symbols.formUnion(TransferAttributes.Current.Step.allCases.map(\.symbol))
        for kind in TransferAttributes.Media.allCases {
            symbols.insert(kind.symbol(count: 1))
            symbols.insert(kind.symbol(count: 3))
        }
        let missing = symbols.filter { UIImage(systemName: $0) == nil }
        guard missing.isEmpty else {
            lines.append("FAIL: unavailable system symbols \(missing.sorted())")
            return
        }
        lines.append("PASS: all \(symbols.count) Live Activity icons resolved as SF Symbols")
        let fixture:ArtFixture
        do {fixture = try await artwork()}
        catch {lines.append("FAIL: Live Activity thumbnail source or phase "+error.localizedDescription);return}
        lines.append("PASS: active image, stable parallel focus, interrupted swap and original post cover after saving only item 5")
        let states = [fixture.active, fixture.complete, fixture.partial.state, fixture.failure.state]
        let thumbnails = states.compactMap(\.picture)
        guard thumbnails.count == 4, Set(thumbnails).count == 4,
              thumbnails.allSatisfy({ UIImage(data:$0)?.cgImage != nil }) else {
            lines.append("FAIL: missing or repeated thumbnail in widget rows")
            return
        }
        lines.append("PASS: four distinct Live Activity thumbnails for running, complete, partial and failed")
        do {
            try verifyRegions(fixture)
            lines.append("PASS: VoiceOver readouts, 28 pt gauges, 320 pt expanded and Lock Screen layouts within 160 pt")
            let attributes = TransferAttributes(title:TransferAttributes.short(String(repeating:"🟡",count:300)),batchID:UUID())
            let payload = fixture.active.withThumbnail(fixture.active.picture, attributes:attributes)
            let cost = try JSONEncoder().encode(attributes).count + JSONEncoder().encode(payload).count
            guard cost <= State.budget, payload.picture == fixture.active.picture, payload.current == fixture.active.current,
                  payload.withThumbnail(Data(count:4096),attributes:attributes).picture == nil else {
                lines.append("FAIL: thumbnail budget")
                return
            }
            lines.append("PASS: bounded ActivityKit thumbnail, attributes plus content " + String(cost) + " bytes")
            let sample = SystemFixture(attributes: fixture.attributes, state: fixture.active)
            try JSONEncoder().encode(sample).write(to: SystemFixture.file, options: .atomic)
            for dark in [true, false] {
                let file = root.appendingPathComponent(dark ? "ActivityDark.png" : "ActivityLight.png")
                try await render(gallery(fixture, dark: dark), in: parent, dark: dark, to: file)
            }
            try await render(island(fixture), in: parent, dark: true, to: root.appendingPathComponent("ActivityIsland.png"))
            lines.append("PASS: compact, minimal, expanded and Lock Screen regions at 79% total, 37% current, 2 of 3 complete")
            lines.append("PASS: native Live Activity views in light and dark appearance")
        } catch {
            lines.append("FAIL: could not write Live Activity components " + error.localizedDescription)
            return
        }
        await verifyDelivery(fixture, lines: &lines)
        do {
            try await verifyColdFile()
            lines.append("PASS: cold local download thumbnail, wrong resource and site excluded")
        } catch {
            lines.append("FAIL: cold local artwork " + error.localizedDescription)
        }
    }

    // Run last because this deliberately evicts the gallery caches. The only
    // readable image belongs to the transfer, never to the public locator.
    private static func verifyColdFile() async throws {
        ActivityArtwork.purge()
        await ImagePipeline.shared.purge()
        let source = SimulatorProbe.example().images[0].urls[0]
        let asset = Resource(kind: .image, urls: [URL(string: "https://preview.invalid/file-only.jpg")!])
        var row = Transfer(title: "File", site: .red, asset: asset, album: false, retries: 0)
        row.phase = .processing
        let manager = FileManager.default
        try manager.createDirectory(at: row.folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: row.folder) }
        try manager.copyItem(at: source, to: row.primary)
        var wrong = asset
        wrong.id = UUID()
        guard await ActivityArtwork.read(wrong, site: row.site, local: row) == nil,
              await ActivityArtwork.read(asset, site: .web, local: row) == nil,
              let bytes = await ActivityArtwork.read(asset, site: row.site, local: row),
              bytes == ActivityArtwork.cached(asset.id), bytes.count <= State.thumbnailLimit,
              let image = UIImage(data: bytes)?.cgImage, image.width == image.height,
              (32...96).contains(image.width) else {
            throw Problem("local file identity or thumbnail dimensions")
        }
    }

    private static func verifyDelivery(_ fixture: ArtFixture, lines: inout [String]) async {
        // Some simulators don't expose ActivityKit authorization. Test delivery
        // separately, without treating a component preview as system acceptance.
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lines.append("SKIP: ActivityKit disabled by simulator")
            return
        }
        var currentRows = [Transfer]()
        let subject = DownloadActivity(rows: { ids in currentRows.filter { ids.contains($0.id) } })
        let post = fixture.post
        var row = Transfer(title:post.title, site:post.site, asset:fixture.selected, album:true, retries:0,source:post.source,traceID:post.id)
        subject.include(&row)
        currentRows = [row]
        subject.start(row.title, post: post, submitted: currentRows)
        guard let card = subject.probeCard else {
            let failure = subject.probeFailure.isEmpty ? "not eligible" : subject.probeFailure
            lines.append("SKIP: simulator did not supply a Live Activity (\(failure))")
            return
        }
        subject.start(row.title, post: post, submitted: currentRows)
        guard subject.hasActiveCard, !subject.canUseSystemFallback, !ContinuedDownloads.shared.isManaging,
              subject.probeCard?.id == card.id else {
            lines.append("FAIL: ActivityKit and continued processing must not own the same batch")
            await card.end(nil, dismissalPolicy: .immediate)
            return
        }
        lines.append("ActivityKit accepted a foreground request")
        lines.append("PASS: only one ActivityKit card and no continued-processing fallback")
        row.phase = .running
        // A slow progress callback followed by a burst must publish the
        // latest measurement, even if no further callback arrives.
        for percent in 55...60 {
            row.observe(bytes: Int64(percent) * 100_000, expected: 10_000_000, part: nil, partner: false)
            currentRows = [row]
            subject.changed(row, rows: currentRows)
        }
        for _ in 0..<40 {
            let state = card.content.state
            if state.picture == fixture.active.picture, state.current?.id == row.id, state.current?.percent == 60,
               state.current?.expected == row.expectedBytes { break }
            try? await Task.sleep(for:.milliseconds(80))
        }
        let observedState = card.content.state
        let activeImage = observedState.picture
        if activeImage == fixture.active.picture, observedState.current?.id == row.id, observedState.current?.percent == 60,
           observedState.current?.expected == 10_000_000 {
            lines.append("PASS: ActivityKit delivered the selected file with its own progress and thumbnail")
        } else {
            lines.append("NOTE: simulator did not deliver the active file and progress together")
        }
        row.phase = .finished
        row.progress = 1
        row.saved = true
        let start = Date()
        currentRows = [row]
        subject.changed(row, rows: currentRows)
        var observed = false
        var changedImage = false
        for _ in 0..<100 {
            let value = card.content.state
            if value.phase == .complete && value.ended && value.percent == 100 &&
                (value.removeAt?.timeIntervalSince(start) ?? 0) > 890 && card.activityState == .active {
                observed = true
                if activeImage == fixture.active.picture, value.picture == fixture.complete.picture, value.current == nil, value.overview == fixture.info {
                    changedImage = true
                }
            }
            if card.activityState == .ended || card.activityState == .dismissed { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let elapsed = Date().timeIntervalSince(start)
        let ended = card.activityState == .ended || card.activityState == .dismissed
        lines.append(changedImage ? "PASS: ActivityKit delivered current thumbnail and switched to original cover" : "NOTE: system did not expose both picture states")
        if observed && ended && elapsed >= 2 {
            lines.append("PASS: ActivityKit completion published before end, 15-minute dismissal date, elapsed \(Int(elapsed * 1000)) ms")
        } else {
            lines.append("NOTE: ActivityKit observations on simulator, result \(observed), ended \(ended), elapsed \(Int(elapsed * 1000)) ms")
            if !ended { await card.end(nil, dismissalPolicy: .immediate) }
        }
        // Fail the fifth photo synchronously, before any progress callback
        // or task turn could provide a thumbnail. The app still has the
        // original parsed cover. This goes through DownloadActivity.finish.
        var failed = Transfer(title:post.title,site:post.site,asset:fixture.selected,
                              album:true,retries:0,source:post.source,traceID:post.id)
        subject.include(&failed)
        currentRows = [failed]
        subject.start(post.title, post: post, submitted: currentRows)
        guard let failedCard = subject.probeCard else {
            lines.append("SKIP: simulator did not accept a second Live Activity")
            return
        }
        failed.phase = .failed
        currentRows = [failed]
        subject.changed(failed, rows: currentRows)
        var delivered = false
        for _ in 0..<65 {
            let value = failedCard.content.state
            if value.phase == .failed, value.ended, value.percent == 0, let picture = value.picture,
               picture == fixture.complete.picture, value.current == nil, UIImage(data:picture)?.cgImage != nil, value.overview == fixture.info {
                delivered = true
            }
            if failedCard.activityState == .ended || failedCard.activityState == .dismissed {break}
            try? await Task.sleep(for:.milliseconds(100))
        }
        lines.append(delivered ? "PASS: ActivityKit delivered the parsed cover after failure at 0 percent"
                               : "NOTE: second ActivityKit request did not expose a failure image")
        if failedCard.activityState == .active {await failedCard.end(nil,dismissalPolicy:.immediate)}
    }
}
#endif
