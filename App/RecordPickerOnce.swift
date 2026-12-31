// A delegate may finish after UIKit starts dismissing its UI. Accept each
// request once, and never let an old controller complete a newer request.
// No SwiftUI onDismiss/animation or timer participates in data delivery.
struct RecordPickerOnce<ID: Equatable> {
    private var current: ID?
    mutating func begin(_ id: ID) -> Bool {
        guard current == nil else { return false }
        current = id
        return true
    }
    mutating func consume(_ id: ID) -> Bool {
        guard current == id else { return false }
        current = nil
        return true
    }
    mutating func clear() { current = nil }
}
