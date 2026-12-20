import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TransferWidget: Widget {
    private let accent=Color(red:0.10,green:0.76,blue:0.69)
    var body: some WidgetConfiguration {
        ActivityConfiguration(for:TransferAttributes.self) { ctx in
            HStack(spacing:14) {
                Image(systemName:ctx.state.ended ? "checkmark.circle.fill":"arrow.down.circle.fill").font(.largeTitle).foregroundStyle(accent)
                VStack(alignment:.leading,spacing:6) {
                    Text(ctx.attributes.title).font(.headline).lineLimit(1)
                    ProgressView(value:ctx.state.progress).tint(accent)
                    Text(ctx.state.detail).font(.caption).foregroundStyle(.secondary)
                }
                percent(ctx.state.progress).font(.headline)
            }.padding().widgetURL(URL(string:"tide://downloads"))
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading){Label("拾流",systemImage:"arrow.down.circle.fill").foregroundStyle(accent)}
                DynamicIslandExpandedRegion(.trailing){percent(ctx.state.progress)}
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment:.leading) {
                        Text(ctx.attributes.title).lineLimit(1).font(.headline)
                        ProgressView(value:ctx.state.progress).tint(accent)
                        Text(ctx.state.detail).font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal,6)
                }
            } compactLeading:{
                Image(systemName:"arrow.down.circle.fill").foregroundStyle(accent)
            } compactTrailing:{
                percent(ctx.state.progress).font(.caption)
            } minimal:{
                ProgressView(value:ctx.state.progress).progressViewStyle(.circular).tint(accent)
            }.widgetURL(URL(string:"tide://downloads")).keylineTint(accent)
        }
    }
    func percent(_ value:Double)->some View {Text("\(Int(value*100))%").monospacedDigit()}
}
