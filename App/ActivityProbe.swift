#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import SwiftUI
import UIKit

/// Render the actual widget views. These are component previews, not screenshots
/// of SpringBoard. No media, user data, or notification permissions are needed.
@MainActor enum ActivityProbe {
    private struct ArtFixture {
        let post:Post
        let selected:Resource
        let running:Data
        let cover:Data
        let info:TransferAttributes.Overview
    }

    private static func artwork() async throws -> ArtFixture {
        var post = SimulatorProbe.mixedExample()
        post.images = Array(post.images.prefix(5))
        post.site = .red
        post.title = "日落时分 · 海岸散步"
        let selected = Resource(kind:.image, urls:[URL(string:"https://preview.invalid/lagoon.jpg")!])
        post.images[4] = selected
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let lagoon = UIGraphicsImageRenderer(size:CGSize(width:280,height:320),format:format).image { context in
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
        ActivityArtwork.remember(lagoon,item:selected)
        var row = Transfer(title:post.title,site:post.site,asset:selected,album:true,retries:2,source:post.source,traceID:post.id)
        row.phase = .running
        row.receivedBytes = 45000
        let images = ActivityPresentation()
        images.include(row)
        images.configure(post:post)
        var current:Data?
        images.advance([row]) {current=$0}
        for _ in 0..<150 {
            if current != nil {break}
            try await Task.sleep(for:.milliseconds(40))
        }
        var other = row
        other.id = UUID()
        other.asset = post.images[0]
        var newer = row
        newer.id = UUID()
        newer.asset = post.images[1]
        guard ActivityPresentation.focus([other,row],current:row.id,first:other.id)?.id == row.id else {
            throw Problem("parallel focus moved")
        }
        row.phase = .finished
        guard ActivityPresentation.focus([other,row],current:row.id,first:row.id)?.id == other.id else {
            throw Problem("completed row still focused")
        }
        images.advance([other]) {_ in current = nil}
        images.advance([newer]) {_ in current = nil}
        images.cancel()
        guard let final = images.finalPicture([row]),let cover = await final.value,
              let running = current, running != cover, UIImage(data:running) != nil, UIImage(data:cover) != nil,
              let info = images.describe([row]), info.platform == post.site.label,
              info.contents == post.summary else {throw Problem("preview and final art")}
        return ArtFixture(post:post,selected:selected,running:running,cover:cover,info:info)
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
        let now = Date()
        let phases: [[TransferAttributes.Phase]] = [
            [.complete, .complete, .running, .running, .running], Array(repeating:.complete,count:5),
            [.complete, .complete, .failed], [.failed]
        ]
        let kinds: [TransferAttributes.Media] = [.photo, .photo, .mixed, .live]
        let states = phases.enumerated().map { index, values in
            var summary = ActivityTotals()
            for phase in values {
                summary.include(phase, progress: 0.52, received: 4_800_000,
                                album: true, savedToPhotos: true, kind: kinds[index])
            }
            var state = summary.snapshot(at: now, minutes: 15)
            state.overview = index < 2 ? fixture.info : .init(platform:index==2 ? tr("多平台"):tr("小红书"),
                contents:index==2 ? MediaText.summary(photos:2,live:0,videos:1):MediaText.live(1))
            let bytes = index == 0 ? fixture.running : index == 1 ? fixture.cover : nil
            let attrs = TransferAttributes(title:fixture.post.title,batchID:UUID())
            return state.withThumbnail(bytes,attributes:attrs)
        }
        do {
            let attributes = TransferAttributes(title:TransferAttributes.short(String(repeating:"🟡",count:300)),batchID:UUID())
            let payload = states[1].withThumbnail(fixture.cover,attributes:attributes)
            let cost = try JSONEncoder().encode(attributes).count + JSONEncoder().encode(payload).count
            guard cost <= 3650, payload.picture == fixture.cover, states[0].picture != nil,
                  payload.withThumbnail(Data(count:4096),attributes:attributes).picture == nil else {
                lines.append("FAIL: thumbnail budget")
                return
            }
            lines.append("PASS: bounded ActivityKit thumbnail, attributes plus content " + String(cost) + " bytes")
            for dark in [true, false] {
                let screen = VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        ForEach([0, 1, 2], id: \.self) { index in
                            HStack(spacing: 12) {
                                IslandMark(state: states[index]).frame(width: 19, height: 19)
                                IslandValue(state: states[index]).font(.caption).frame(maxWidth: 42)
                            }
                            .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 36)
                            .frame(maxWidth: .infinity)
                            .background(.black, in: Capsule()).environment(\.colorScheme, .dark)
                        }
                    }
                    ForEach(Array(states.indices), id: \.self) { index in
                        DownloadActivityView(title: [fixture.post.title,fixture.post.title,"雪线之上 · 四月","夜航"][index], state: states[index])
                            .padding(.horizontal, 18).padding(.vertical, 15)
                            .background(Color.surface, in: .rect(cornerRadius: 24))
                    }
                }
                .frame(width: 358).padding(16)
                .background(Color.canvas)
                .environment(\.colorScheme, dark ? .dark : .light)
                // ImageRenderer substitutes a yellow placeholder for UIKit's
                // progress view. Render the real control in an attached host.
                let controller = UIHostingController(rootView: screen)
                controller.safeAreaRegions = []
                controller.overrideUserInterfaceStyle = dark ? .dark : .light
                let size = controller.sizeThatFits(in: CGSize(width: 390, height: 740))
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
                try await Task.sleep(for: .milliseconds(450))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
                }
                guard let bytes = image.pngData(), bytes.count > 5000 else {
                    lines.append("FAIL: empty Live Activity component render")
                    return
                }
                try bytes.write(to: root.appendingPathComponent(dark ? "ActivityDark.png" : "ActivityLight.png"), options: .atomic)
            }
            lines.append("PASS: native Live Activity views in light and dark appearance")
        } catch {
            lines.append("FAIL: could not write Live Activity components")
            return
        }
        // Some simulators don't expose ActivityKit authorization. Test delivery
        // separately, without treating a component preview as system acceptance.
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lines.append("SKIP: ActivityKit disabled by simulator")
            return
        }
        let subject = DownloadActivity()
        let post = fixture.post
        var row = Transfer(title:post.title, site:post.site, asset:fixture.selected, album:true, retries:0,source:post.source,traceID:post.id)
        subject.include(&row)
        subject.start(row.title,post:post,submitted:[row])
        guard let card = subject.probeCard else {
            let failure = subject.probeFailure.isEmpty ? "not eligible" : subject.probeFailure
            lines.append("SKIP: simulator did not supply a Live Activity (\(failure))")
            return
        }
        lines.append("ActivityKit accepted a foreground request")
        row.phase = .running
        row.progress = 0.60
        subject.changed(row, rows: [row])
        for _ in 0..<40 {
            if card.content.state.picture != nil { break }
            try? await Task.sleep(for:.milliseconds(80))
        }
        let activeImage = card.content.state.picture
        row.phase = .finished
        row.progress = 1
        row.saved = true
        let start = Date()
        subject.changed(row, rows: [row])
        var observed = false
        var changedImage = false
        for _ in 0..<100 {
            let value = card.content.state
            if value.phase == .complete && value.ended && value.percent == 100 &&
                (value.removeAt?.timeIntervalSince(start) ?? 0) > 890 && card.activityState == .active {
                observed = true
                if let activeImage, let image = value.picture, image != activeImage, value.overview == fixture.info {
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
    }
}
#endif
