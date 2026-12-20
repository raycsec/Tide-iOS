#if TIDE_ACTIVITY || (MAIN_APP && DEBUG && targetEnvironment(simulator))
import SwiftUI
import Symbols

extension TransferAttributes.Phase {
    var tint: Color {
        switch self {
        case .running, .partial: return .tide
        case .complete: return .downloadComplete
        case .failed: return .downloadIssue
        case .paused, .cancelled: return .secondary
        }
    }
}

/// No drawn symbols or extra rounded tiles. The Island supplies its own surface.
struct IslandMark: View {
    let state: TransferAttributes.ContentState
    var minimal = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed
        let phase = state.phase
        Image(systemName: phase.symbol)
            .font(.system(size: minimal ? 16 : 17, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(phase.tint)
            .contentTransition(quiet ? .identity : .symbolEffect(.replace))
            .animation(quiet ? nil : .smooth(duration: 0.45), value: phase)
            .accessibilityLabel(Text(phase.label))
            .accessibilityValue(Text(state.ended ? state.detail : state.compact))
    }
}

struct IslandValue: View {
    let state: TransferAttributes.ContentState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed
        HStack(spacing: 0) {
            Text(verbatim: state.compact)
                .monospacedDigit().fontWeight(.semibold)
                .lineLimit(1).minimumScaleFactor(0.60)
                .contentTransition(quiet || state.ended ? .identity : .numericText(value: Double(state.percent)))
                .id(state.phase)
                .transition(quiet ? .identity : .push(from: .bottom))
        }
        .clipped()
        .animation(quiet ? nil : .easeOut(duration: 0.36), value: state.phase)
        .animation(quiet ? nil : .smooth(duration: 0.28), value: state.percent)
        .accessibilityLabel(Text(state.ended ? state.phase.label : state.compact))
    }
}

/// Keep the title and the media type in place across the final state change.
/// The inline badge shares typography, colors and spacing with History.
struct DownloadActivityView: View {
    let title: String
    let state: TransferAttributes.ContentState
    var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.dynamicTypeSize) private var type

    private var status: some View {
        DownloadStatusBadge(symbol: state.phase.symbol, title: state.phase.label, ink: state.phase.tint)
    }
    private var detail: some View {
        Text(verbatim: state.detail).font(.caption).foregroundStyle(.secondary)
            .monospacedDigit().lineLimit(2).fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder private var subtitle: some View {
        if state.ended && !expanded {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { status; detail }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) { status; detail }
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                detail
                if !state.ended, state.percent > 0, let amount = state.byteLabel {
                    Text(verbatim: "· " + amount)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
    var body: some View {
        let quiet = reduceMotion || dimmed
        HStack(spacing: 13) {
            if !expanded && !type.isAccessibilitySize {
                Image(systemName: state.mediaSymbol)
                    .font(.system(size: 24, weight: .regular))
                    .symbolRenderingMode(.monochrome).foregroundStyle(Color.tide)
                    .frame(width: 32)
                    .contentTransition(quiet ? .identity : .symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: title)
                        .font(.headline).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    if !expanded {
                        if let date = state.finishedAt {
                            Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                                .monospacedDigit().lineLimit(1).layoutPriority(1)
                        } else {
                            IslandValue(state: state).font(.subheadline)
                                .foregroundStyle(Color.tide).layoutPriority(1)
                        }
                    }
                }
                if !state.ended {
                    ProgressView(value: state.progress).progressViewStyle(.linear)
                        .controlSize(.small).tint(Color.tide)
                }
                subtitle
            }
            .animation(quiet ? nil : .smooth(duration: 0.35), value: state.phase)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
