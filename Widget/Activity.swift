import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TransferWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferAttributes.self) { context in
            DownloadActivityView(title: context.attributes.title, state: context.state,
                                 stale: context.isStale && !context.state.ended)
                .padding(.horizontal, 18).padding(.vertical, 15)
                .activityBackgroundTint(nil)
                .widgetURL(context.attributes.downloadURL(for: context.state))
        } dynamicIsland: { context in
            let state = context.state
            let stale = context.isStale && !state.ended
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    IslandHeaderLeading(state: state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    IslandHeaderTrailing(state: state, stale: stale)
                }
                DynamicIslandExpandedRegion(.center) {
                    IslandHeaderCenter(state: state, stale: stale)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DownloadActivityView(title: context.attributes.title, state: state, expanded: true, stale: stale)
                        .padding(.horizontal, 6).padding(.top, 4)
                }
            } compactLeading: {
                IslandMark(state: state)
            } compactTrailing: {
                IslandValue(state: state, stale: stale)
            } minimal: {
                IslandMark(state: state, minimal: true, stale: stale)
            }
            .widgetURL(context.attributes.downloadURL(for: state))
            .keylineTint(state.statusTint.opacity(0.6))
        }
    }
}
