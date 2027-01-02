// A delegate can finish after its controller starts disappearing. Keep its
// identity and terminal callback together; an older controller must not
// consume or redirect a newer file or directory selection.
struct RecordPickerOnce<ID: Equatable, Completion> {
    private var current: (id: ID, completion: Completion)?
    mutating func begin(_ id: ID, completion: Completion) -> Bool {
        guard current == nil else { return false }
        current = (id, completion)
        return true
    }
    mutating func take(_ id: ID) -> Completion? {
        guard let active = current, active.id == id else { return nil }
        current = nil
        return active.completion
    }
    mutating func clear() { current = nil }
}
