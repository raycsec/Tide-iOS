#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import Combine
import SwiftUI
import UIKit

/// A deterministic on-device ActivityKit request for the simulator UI test.
/// No network transfers, persisted download records or notification requests.
struct IslandSystemProbe: View {
    @State private var card: Activity<TransferAttributes>?
    @State private var status = "waiting"
    @State private var next: TransferAttributes.ContentState?

    var body: some View {
        VStack {
            Text(verbatim: status).accessibilityIdentifier("island." + status)
            Button("End fixture") {
                Task {
                    await card?.end(nil, dismissalPolicy: .immediate)
                    card = nil
                    status = "ended"
                }
            }.accessibilityIdentifier("island.end")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            guard let card, let next, status == "ready" else { return }
            status = "updating"
            Task { @MainActor in
                await card.update(ActivityContent(state: next, staleDate: nil))
                guard self.card?.id == card.id else { return }
                status = "updated"
            }
        }
        .task {
            guard status == "waiting" else { return }
            guard let (attributes, state) = try? await ActivityProbe.systemFixture(),
                  let item = state.current, state.picture != nil, !state.ended else {
                status = "invalid"
                return
            }
            do {
                for _ in 0..<30 {
                    if UIApplication.shared.applicationState == .active { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                // The 79% / 37% combination must arrive after pressing Home.
                // A stale screenshot would instead display 70% / 10%.
                var initial = state
                initial.progress = 0.70
                initial.received = 1_200_000
                initial.current = .init(id: item.id, name: item.name, index: item.index,
                    media: item.media, progress: 0.10, received: initial.received, stage: item.stage)
                next = state
                card = try Activity<TransferAttributes>.request(attributes: attributes,
                    content: ActivityContent(state: initial, staleDate: nil), pushType: nil)
                status = "ready"
            } catch {
                status = "unavailable"
                print("System Island probe: \(error)")
            }
        }
    }
}
#endif
