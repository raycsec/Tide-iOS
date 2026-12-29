import SwiftUI

struct RecordAction {
    let title: String
    let icon: String
    let color: Color
    let perform: () -> Void

    init(_ title: String, _ icon: String, color: Color = .action, perform: @escaping () -> Void) {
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
    @ScaledMetric(relativeTo: .body) private var preferredWidth: CGFloat = 136
    @AccessibilityFocusState private var confirmationFocused: Bool

    private var width: CGFloat { min(180, max(124, preferredWidth)) }
    private var motion: Animation {
        reduceMotion ? .easeOut(duration: 0.10) : .snappy(duration: 0.28, extraBounce: 0.03)
    }

    var body: some View {
        let request = state.request(for: key)
        let armed = request != nil
        // Preserve the row's measured height and the trailing action space
        // while iOS retracts the two native buttons after the first tap.
        let shift = (direction == .rightToLeft ? 1 : -1) * (width + 12)
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .allowsHitTesting(!armed)
            .accessibilityHidden(armed)
            .offset(x: armed ? shift : 0)
            .clipped()
            .overlay {
                if let request {
                    confirmation(request)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.55, anchor: .trailing).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : motion, value: armed)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if let request {
                    Button("确认删除", systemImage: "trash.fill") { commit(request) }
                        .tint(.red)
                        .accessibilityHint(hint)
                } else if let leading {
                    nativeButton(leading)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !armed {
                    // A destructive role here would let List optimistically
                    // animate removal before the user has confirmed.
                    Button("删除", systemImage: "trash") { state.arm(key) }
                        .tint(.red)
                        .accessibilityIdentifier("record.delete")
                    if let secondary { nativeButton(secondary) }
                }
            }
            .sensoryFeedback(.selection, trigger: armed) { _, value in value }
            .onChange(of: scene) { _, next in if next != .active, armed { state.close(key) } }
            .onChange(of: key) { previous, _ in
                if state.request(for: previous) != nil { state.close(previous) }
            }
            .onDisappear { if state.request(for: key) != nil { state.close(key) } }
    }

    private func nativeButton(_ action: RecordAction) -> some View {
        Button(action.title, systemImage: action.icon) {
            state.close()
            action.perform()
        }.tint(action.color)
    }

    private func confirmation(_ request: RecordSwipeState.Request) -> some View {
        HStack(spacing: 0) {
            Button { state.close(key) } label: { Color.clear.contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityLabel("取消")
                .accessibilityIdentifier("record.cancelDelete")
            Button { commit(request) } label: {
                Label("确认删除", systemImage: "trash.fill")
                    .font(.subheadline.bold())
                    .lineLimit(1).minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .foregroundStyle(.white)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.red)
            .frame(width: width)
            .accessibilityHint(hint)
            .accessibilityIdentifier("record.confirmDelete")
            .accessibilityFocused($confirmationFocused)
            .accessibilityAction(.escape) { state.close(key) }
            .onAppear { confirmationFocused = true }
        }
    }

    private func commit(_ request: RecordSwipeState.Request) {
        guard state.confirm(request, for: key) else { return }
        withAnimation(reduceMotion ? nil : motion) { remove() }
    }
}
