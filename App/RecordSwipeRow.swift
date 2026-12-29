import SwiftUI
import UIKit

/// Listen only to horizontal pans. The list retains its own vertical scrolling,
/// pull-to-refresh and navigation gestures.
private struct RecordPan: UIGestureRecognizerRepresentable {
    var action: (UIPanGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let speed = pan.velocity(in: pan.view)
            return abs(speed.x) > abs(speed.y) * 1.35
        }
    }
    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }
    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        action(recognizer)
    }
}

struct RecordAction {
    let title: String
    let icon: String
    let color: Color
    let perform: () -> Void
    init(_ title: String, _ icon: String, color: Color = .tide, perform: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.color = color
        self.perform = perform
    }
}

struct RecordSwipeRow<Content: View>: View {
    let key: String
    @Binding var state: RecordSwipeState
    var leading: RecordAction? = nil
    var secondary: RecordAction? = nil
    let hint: String
    let remove: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @Environment(\.scenePhase) private var scene
    @ScaledMetric(relativeTo: .body) private var buttonSize: CGFloat = 50
    @State private var drag: CGFloat?
    @State private var origin: CGFloat = 0
    @AccessibilityFocusState private var confirmationFocused: Bool

    private var mode: RecordSwipeState.Mode { state.mode(for: key) }
    private var sign: CGFloat { direction == .rightToLeft ? -1 : 1 }
    private var diameter: CGFloat { min(58, max(46, buttonSize)) }
    private var leadingWidth: CGFloat { leading == nil ? 0 : diameter + 12 }
    private var actionsWidth: CGFloat { diameter * 2 + 24 }
    private var resting: CGFloat {
        switch mode {
        case .closed: return 0
        case .leading: return leadingWidth
        case .actions, .confirm: return -actionsWidth
        }
    }
    private var offset: CGFloat { drag ?? resting }
    private var motion: Animation {
        reduceMotion ? .easeOut(duration: 0.10) : .snappy(duration: 0.30, extraBounce: 0.04)
    }

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .allowsHitTesting(mode == .closed && drag == nil)
            .accessibilityHidden(mode != .closed)
            .offset(x: sign * offset)
            .overlay {
                if mode != .closed {
                    Color.clear.contentShape(.rect).onTapGesture { close() }
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .leading) {
                if offset > 0, let leading {
                    actionButton(leading)
                        .frame(width: leadingWidth)
                        .frame(width: offset, alignment: .leading).clipped()
                }
            }
            .overlay(alignment: .trailing) {
                if offset < 0 {
                    trailing.frame(width: -offset, alignment: .trailing).clipped()
                }
            }
            .clipped()
            .contentShape(.rect)
            .gesture(RecordPan(action: pan))
            .animation(motion, value: mode)
            .accessibilityAction(named: Text("删除")) { arm() }
            .accessibilityActions {
                if let leading { Button(leading.title, action: leading.perform) }
                if let secondary, secondary.title != leading?.title { Button(secondary.title, action: secondary.perform) }
            }
            .accessibilityAction(.escape) { close() }
            .onChange(of: mode) { _, next in confirmationFocused = next == .confirm }
            .onChange(of: scene) { _, next in if next != .active { reset() } }
            .onDisappear { reset() }
    }

    private var trailing: some View {
        let armed = mode == .confirm
        return ZStack(alignment: .trailing) {
            if let secondary, !armed {
                actionButton(secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: reduceMotion ? .identity : .scale(scale: 0.65, anchor: .trailing)))
            }
            Button {
                if armed {
                    guard state.confirm(key) else { return }
                    remove()
                } else {
                    arm()
                }
            } label: {
                ZStack {
                    Capsule().fill(armed ? Color.red : Color.red.opacity(0.16))
                    if armed {
                        Label("确认删除", systemImage: "trash.fill")
                            .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7)
                            .padding(.horizontal, 8).foregroundStyle(.white)
                            .transition(.opacity)
                    } else {
                        Image(systemName: "trash.fill").font(.title3).foregroundStyle(.red)
                            .transition(.opacity)
                    }
                }
                .frame(width: armed ? actionsWidth - 8 : diameter, height: diameter)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(armed ? tr("确认删除") : tr("删除"))
            .accessibilityHint(hint)
            .accessibilityFocused($confirmationFocused)
            .accessibilityIdentifier(armed ? "record.confirmDelete" : "record.delete")
            .padding(.bottom, armed ? 0 : 20)
            .overlay(alignment: .bottom) {
                if !armed {
                    Text("删除").font(.caption).foregroundStyle(.secondary)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .frame(width: actionsWidth - 8, alignment: secondary == nil ? .center : .trailing)
        .padding(.horizontal, 4)
        .allowsHitTesting(drag == nil)
        .sensoryFeedback(.selection, trigger: armed) { _, value in value }
    }

    private func actionButton(_ action: RecordAction) -> some View {
        Button {
            close()
            action.perform()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: action.icon)
                    .font(.title3).foregroundStyle(action.color)
                    .frame(width: diameter, height: diameter)
                    .background(action.color.opacity(0.16), in: Circle())
                Text(action.title).font(.caption).lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(.secondary)
            }.frame(width: diameter).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.title)
        .allowsHitTesting(drag == nil)
    }

    private func pan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            origin = resting
            if state.owner != key { state.close() }
            drag = origin
        case .changed:
            let x = origin + recognizer.translation(in: recognizer.view).x * sign
            drag = max(-actionsWidth, min(leadingWidth, x))
        case .ended:
            let value = offset
            let velocity = recognizer.velocity(in: recognizer.view).x * sign
            withAnimation(motion) {
                drag = nil
                state.settle(key, offset: value, velocity: velocity, leadingWidth: leadingWidth, actionsWidth: actionsWidth)
            }
        default: withAnimation(motion) { drag = nil }
        }
    }
    private func arm() { withAnimation(motion) { state.arm(key) } }
    private func close() { withAnimation(motion) { reset() } }
    private func reset() {
        drag = nil
        state.close(key)
    }
}
