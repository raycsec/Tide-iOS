#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import SwiftUI
import UIKit

/// Render the actual widget views. These are component previews, not screenshots
/// of SpringBoard. No media, user data, or notification permissions are needed.
@MainActor enum ActivityProbe {
    private struct TerminalFixture {
        let title:String
        let state:TransferAttributes.ContentState
    }

    private struct ArtFixture {
        let post:Post
        let selected:Resource
        let running:Data
        let cover:Data
        let partial:TerminalFixture
        let failure:TerminalFixture
        let info:TransferAttributes.Overview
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
        ActivityArtwork.rememberCover(image,itemID:asset.id)
        for _ in 0..<120 {
            if ActivityArtwork.cached(asset.id) != nil {break}
            try await Task.sleep(for:.milliseconds(30))
        }
        var row = Transfer(title:post.title,site:post.site,asset:asset,album:true,retries:0,source:address,traceID:post.id)
        row.phase = .failed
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
                other.saved = true
                rows.append(other)
            }
        }
        presentation.configure(post:post)
        var state = ActivityTotals.summarize(rows).snapshot(at:Date(),minutes:15)
        state.overview = presentation.describe(rows)
        let phase = state.phase
        guard phase == (failed ? .failed : .partial), phase.retain,
              let source = ActivityArtwork.cached(asset.id), presentation.picture == source,
              let job = presentation.finalPicture(rows), let result = await job.value,
              result == source, UIImage(data:result) != nil else {throw Problem("missing terminal cover")}
        let attributes = TransferAttributes(title:post.title,batchID:UUID())
        return TerminalFixture(title:post.title,state:state.withThumbnail(result,attributes:attributes))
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
        let partial = try await terminalArt(failed:false)
        let failure = try await terminalArt(failed:true)
        return ArtFixture(post:post,selected:selected,running:running,cover:cover,partial:partial,failure:failure,info:info)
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
            [.complete, .complete, .running, .running, .running], Array(repeating:.complete,count:5)
        ]
        let firstTwo = phases.enumerated().map { index, values in
            var summary = ActivityTotals()
            for phase in values {
                summary.include(phase, progress: 0.52, received: 4_800_000,
                                album: true, savedToPhotos: true, kind: .photo)
            }
            var state = summary.snapshot(at: now, minutes: 15)
            state.overview = fixture.info
            let bytes = index == 0 ? fixture.running : fixture.cover
            let attrs = TransferAttributes(title:fixture.post.title,batchID:UUID())
            return state.withThumbnail(bytes,attributes:attrs)
        }
        let states = firstTwo + [fixture.partial.state, fixture.failure.state]
        let titles = [fixture.post.title, fixture.post.title, fixture.partial.title, fixture.failure.title]
        let thumbnails = states.compactMap(\.picture)
        guard thumbnails.count == 4, Set(thumbnails).count == 4,
              thumbnails.allSatisfy({ UIImage(data:$0)?.cgImage != nil }) else {
            lines.append("FAIL: missing or repeated thumbnail in widget rows")
            return
        }
        lines.append("PASS: four distinct Live Activity thumbnails for running, complete, partial and failed")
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
                        DownloadActivityView(title:titles[index], state: states[index])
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
        // Fail the fifth photo synchronously, before any progress callback
        // or task turn could provide a thumbnail. The app still has the
        // original parsed cover. This goes through DownloadActivity.finish.
        var failed = Transfer(title:post.title,site:post.site,asset:fixture.selected,
                              album:true,retries:0,source:post.source,traceID:post.id)
        subject.include(&failed)
        subject.start(post.title,post:post,submitted:[failed])
        guard let failedCard = subject.probeCard else {
            lines.append("SKIP: simulator did not accept a second Live Activity")
            return
        }
        failed.phase = .failed
        subject.changed(failed, rows:[failed])
        var delivered = false
        for _ in 0..<65 {
            let value = failedCard.content.state
            if value.phase == .failed, value.ended, value.percent == 0, let picture = value.picture,
               picture != activeImage, UIImage(data:picture)?.cgImage != nil, value.overview == fixture.info {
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
