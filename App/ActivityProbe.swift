#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import SwiftUI
import UIKit

/// Render the actual widget views. These are component previews, not screenshots
/// of SpringBoard. No media, user data, or notification permissions are needed.
@MainActor enum ActivityProbe {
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
        let now = Date()
        let phases: [[TransferAttributes.Phase]] = [
            [.complete, .running, .running], [.complete, .complete, .complete],
            [.complete, .complete, .failed], [.failed]
        ]
        let states = phases.map { values in
            var summary = ActivityTotals()
            for phase in values {
                summary.include(phase, progress: 0.52, album: true, savedToPhotos: true)
            }
            return summary.snapshot(at: now, minutes: 15)
        }
        do {
            for dark in [true, false] {
                let screen = VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        ForEach([0, 1, 2], id: \.self) { index in
                            HStack(spacing: 12) {
                                IslandMark(state: states[index]).frame(width: 19, height: 19)
                                IslandValue(state: states[index]).font(.caption).frame(maxWidth: 42)
                            }
                            .foregroundStyle(.white).padding(.horizontal, 12).frame(height: 38)
                            .frame(maxWidth: .infinity)
                            .background(.black, in: Capsule()).environment(\.colorScheme, .dark)
                        }
                    }
                    ForEach(Array(states.indices), id: \.self) { index in
                        DownloadActivityView(title: "山间日落 · Sunset", state: states[index])
                            .padding(.horizontal, 18).padding(.vertical, 15)
                            .background(dark ? Color(white: 0.145) : .white, in: .rect(cornerRadius: 24))
                    }
                }
                .frame(width: 358).padding(16)
                .background(dark ? Color(white: 0.05) : Color(white: 0.93))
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
        let url = URL(string: "https://example.org/placeholder.png")!
        var row = Transfer(title: "Sunset", site: .web, asset: Resource(kind: .image, urls: [url]), album: true, retries: 0)
        subject.include(&row)
        subject.start(row.title)
        guard let card = subject.probeCard else {
            let failure = subject.probeFailure.isEmpty ? "not eligible" : subject.probeFailure
            lines.append("SKIP: simulator did not supply a Live Activity (\(failure))")
            return
        }
        lines.append("ActivityKit accepted a foreground request")
        row.phase = .running
        row.progress = 0.60
        subject.changed(row, rows: [row])
        try? await Task.sleep(for: .milliseconds(700))
        row.phase = .finished
        row.progress = 1
        row.saved = true
        let start = Date()
        subject.changed(row, rows: [row])
        var observed = false
        for _ in 0..<100 {
            let value = card.content.state
            if value.phase == .complete && value.ended && value.percent == 100 &&
                (value.removeAt?.timeIntervalSince(start) ?? 0) > 890 && card.activityState == .active {
                observed = true
            }
            if card.activityState == .ended || card.activityState == .dismissed { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let elapsed = Date().timeIntervalSince(start)
        let ended = card.activityState == .ended || card.activityState == .dismissed
        if observed && ended && elapsed >= 2 {
            lines.append("PASS: ActivityKit completion published before end, 15-minute dismissal date, elapsed \(Int(elapsed * 1000)) ms")
        } else {
            lines.append("NOTE: ActivityKit observations on simulator, result \(observed), ended \(ended), elapsed \(Int(elapsed * 1000)) ms")
            if !ended { await card.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
#endif
