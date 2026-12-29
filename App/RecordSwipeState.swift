import Foundation

/// One open row per list. A horizontal swipe can reveal actions but can
/// never confirm deletion. Confirmation is scoped to one stable identifier.
struct RecordSwipeState: Equatable {
    enum Mode { case closed, leading, actions, confirm }
    private(set) var owner: String?
    private(set) var mode: Mode = .closed
    private var armedAt: TimeInterval = 0

    func mode(for key: String) -> Mode { owner == key ? mode : .closed }

    mutating func close(_ key: String? = nil) {
        if let key, key != owner { return }
        self = Self()
    }

    mutating func settle(_ key: String, offset: CGFloat, velocity: CGFloat,
                         leadingWidth: CGFloat, actionsWidth: CGFloat) {
        let distance = offset + max(-80, min(80, velocity * 0.12))
        if actionsWidth > 0 && distance < -min(60, actionsWidth * 0.46) {
            owner = key
            mode = .actions
        } else if leadingWidth > 0 && distance > leadingWidth * 0.46 {
            owner = key
            mode = .leading
        } else { close() }
    }

    mutating func arm(_ key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        owner = key
        mode = .confirm
        armedAt = now
    }

    mutating func confirm(_ key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard mode(for: key) == .confirm, now - armedAt >= 0.24 else { return false }
        close()
        return true
    }
}
