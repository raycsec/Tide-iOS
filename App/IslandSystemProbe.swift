#if DEBUG && targetEnvironment(simulator)
import ActivityKit
import SwiftUI
import UIKit

/// A deterministic on-device ActivityKit request for the simulator UI test.
/// No network transfers, persisted download records or notification requests.
struct IslandSystemProbe: View {
    @State private var card: Activity<TransferAttributes>?
    @State private var status = "waiting"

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
        .task {
            guard status == "waiting" else { return }
            do {
                let (attributes, state) = try await ActivityProbe.systemFixture()
                guard state.current != nil, state.picture != nil, !state.ended else {
                    status = "invalid"
                    return
                }
                for _ in 0..<30 {
                    if UIApplication.shared.applicationState == .active { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                card = try Activity<TransferAttributes>.request(attributes: attributes,
                                            content: ActivityContent(state: state, staleDate: nil),
                                            pushType: nil)
                status = "ready"
            } catch {
                status = "unavailable"
                print("System Island probe: \(error)")
            }
        }
    }
}
#endif
