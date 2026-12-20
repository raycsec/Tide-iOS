#if TIDE_ACTIVITY || (MAIN_APP && DEBUG && targetEnvironment(simulator))
import SwiftUI
import Symbols

extension TransferAttributes.Phase {
    var tint: Color {
        switch self {
        case .running: return Color(red: 0.50, green: 0.81, blue: 0.99)
        case .complete: return .green
        case .partial: return .orange
        case .failed: return .red
        case .paused, .cancelled: return .secondary
        }
    }
}

/// Use a single SF Symbol view so WidgetKit can replace it across snapshots.
struct IslandMark: View {
    let state: TransferAttributes.ContentState
    var minimal = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let quiet = reduceMotion || dimmed
        let phase = state.phase
        let tint = scheme == .light && phase == .running ? Color.blue : phase.tint
        ZStack {
            if minimal && !state.ended {
                Circle().stroke(tint.opacity(0.28), lineWidth: 2)
                Circle().trim(from: 0, to: CGFloat(max(0.025, state.progress)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(quiet ? nil : .smooth(duration: 0.32), value: state.percent)
            }
            Image(systemName: minimal && !state.ended ? "arrow.down" : phase.symbol)
                .resizable().scaledToFit()
                .fontWeight(.bold)
                .foregroundStyle(tint)
                .padding(minimal && !state.ended ? 4 : 0)
                .contentTransition(quiet ? .identity : .symbolEffect(.replace))
        }
        .animation(quiet ? nil : .smooth(duration: 0.45), value: phase)
        .accessibilityElement(children: .ignore)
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
                .lineLimit(1).minimumScaleFactor(0.58)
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

/// The expanded Island and Lock Screen share exactly the same summary.
/// A download can succeed even when the Photos write did not.
struct DownloadActivityView: View {
    let title: String
    let state: TransferAttributes.ContentState
    var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let quiet = reduceMotion || dimmed
        HStack(spacing: 14) {
            if !expanded {
                IslandMark(state: state).frame(width: 36, height: 36).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: state.ended && !expanded ? state.phase.label : title)
                        .font(.headline).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    if !expanded {
                        if let date = state.finishedAt {
                            Text(date, style: .time).font(.caption).foregroundStyle(.secondary).fixedSize()
                        } else {
                            IslandValue(state: state).font(.subheadline)
                        }
                    }
                }
                if state.ended {
                    if !expanded && !title.isEmpty {
                        Text(verbatim: title).font(.subheadline).lineLimit(1)
                    }
                } else {
                    ProgressView(value: state.progress)
                        .tint(scheme == .dark ? state.phase.tint : Color.blue)
                }
                Text(verbatim: state.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .animation(quiet ? nil : .smooth(duration: 0.35), value: state.phase)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
