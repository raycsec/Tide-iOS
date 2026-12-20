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
                    HStack(spacing: 4) {
                        IslandMark(state: state).frame(width: 20, height: 20)
                        Text(verbatim: state.ended ? state.phase.label : tr("拾流"))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1).minimumScaleFactor(0.72)
                    }.foregroundStyle(state.phase.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let date = state.finishedAt {
                        Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                    } else {
                        IslandValue(state: state).font(.headline)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DownloadActivityView(title: context.attributes.title, state: state, expanded: true)
                        .padding(.horizontal, 6).padding(.top, 3)
                }
            } compactLeading: {
                IslandMark(state: state).frame(width: 19, height: 19)
            } compactTrailing: {
                IslandValue(state: state).font(.caption).frame(maxWidth: 42)
            } minimal: {
                IslandMark(state: state, minimal: true).frame(width: 20, height: 20)
            }
            .widgetURL(downloads)
            .keylineTint(Color.tide.opacity(0.6))
        }
    }
}
