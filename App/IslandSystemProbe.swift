#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import Combine
import SwiftUI
import UIKit

/// This scene is accessible only to simulator UI tests. An explicit tap arms
/// the request once the app is foregrounded, after any launch transitions.
struct IslandSystemProbe: View {
    @State private var card: Activity<TransferAttributes>?
    @State private var status = "waiting"
    @State private var next: TransferAttributes.ContentState?

    private var log: URL { URL.documentsDirectory.appendingPathComponent("island-system.txt") }

    var body: some View {
        VStack(spacing: 24) {
            Text(verbatim: status).accessibilityIdentifier("island.status").id(status)
            Button("Start fixture") {
                guard status == "waiting" else { return }
                record("preparing")
                Task { @MainActor in await start() }
            }
            .accessibilityIdentifier("island.start")
            .disabled(status != "waiting")
            Button("End fixture") {
                Task { @MainActor in
                    await card?.end(nil, dismissalPolicy: .immediate)
                    card = nil
                    record("ended")
                }
            }.accessibilityIdentifier("island.end")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            guard let card, let next, status == "ready" else { return }
            record("updating")
            Task { @MainActor in
                await card.update(ActivityContent(state: next, staleDate: nil))
                guard self.card?.id == card.id else { return }
                record("updated", "submitted total=\(next.percent) current=\(next.current?.percent ?? -1)")
            }
        }
    }

    private func record(_ phase: String, _ detail: String = "") {
        status = phase
        let previous = phase == "preparing" ? "" : ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
        let message = "System Island: \(phase) \(detail)"
        print(message)
        try? (previous + message + "\n").write(to: log, atomically: true, encoding: .utf8)
    }

    private func start() async {
        let input: ActivityProbe.SystemFixture
        do {
            input = try await ActivityProbe.systemFixture()
        } catch {
            record("invalid", error.localizedDescription)
            return
        }
        let state = input.state
        guard let item = state.current, let data = state.picture, UIImage(data: data) != nil,
              !state.ended, item.percent == 37, state.percent == 79, state.completed == 2 else {
            record("invalid", "total=\(state.percent) current=\(state.current?.percent ?? -1) bytes=\(state.picture?.count ?? 0)")
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            record("invalid", "no active application after start tap")
            return
        }
        // Only a successful post-Home update can display 79% and 37%.
        var initial = state
        initial.progress = 0.70
        initial.received = 1_200_000
        initial.current = .init(id: item.id, name: item.name, index: item.index, media: item.media,
                                progress: 0.10, received: initial.received, stage: item.stage,
                                expected: item.expected, step: item.step)
        next = state
        do {
            card = try Activity<TransferAttributes>.request(attributes: input.attributes,
                content: ActivityContent(state: initial, staleDate: nil), pushType: nil)
            record("ready", "initial total=\(initial.percent) current=10 bytes=\(data.count)")
        } catch {
            record("unavailable", "\(error)")
        }
    }
}
#endif
