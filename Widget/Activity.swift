import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TransferWidget: Widget {
    private let downloads = URL(string: "tide://downloads")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferAttributes.self) { context in
            DownloadActivityView(title: context.attributes.title, state: context.state)
                .padding(.horizontal, 18).padding(.vertical, 15)
                .activityBackgroundTint(nil)
                .widgetURL(downloads)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    IslandHeaderLeading(state: state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    IslandHeaderTrailing(state: state)
                }
                DynamicIslandExpandedRegion(.center) {
                    IslandHeaderCenter(state: state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DownloadActivityView(title: context.attributes.title, state: state, expanded: true)
                        .padding(.horizontal, 6).padding(.top, 4)
                }
            } compactLeading: {
                IslandMark(state: state)
            } compactTrailing: {
                IslandValue(state: state)
            } minimal: {
                IslandMark(state: state, minimal: true)
            }
            .widgetURL(downloads)
            .keylineTint(state.phase.tint.opacity(0.6))
        }
    }
}
