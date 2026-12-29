import Foundation

@main enum RecordSwipeTest {
    static func main() {
        var state = RecordSwipeState()
        precondition(state.request(for: "one") == nil)
        state.arm("one", now: 10)
        let first = state.request(for: "one")!
        precondition(state.request(for: "two") == nil)
        precondition(!state.confirm(first, for: "one", now: 10.1))
        precondition(!state.confirm(first, for: "two", now: 11))
        state.close("two")
        precondition(state.confirm(first, for: "one", now: 11))
        precondition(!state.confirm(first, for: "one", now: 12))
        state.arm("one", now: 12)
        let cancelled = state.request(for: "one")!
        state.close()
        precondition(!state.confirm(cancelled, for: "one", now: 13))
        state.arm("one", now: 12)
        let reopened = state.request(for: "one")!
        precondition(!state.confirm(cancelled, for: "one", now: 14))
        state.arm("two", now: 14)
        let second = state.request(for: "two")!
        precondition(!state.confirm(reopened, for: "one", now: 15))
        state.close("one")
        precondition(state.confirm(second, for: "two", now: 15))
        precondition(state.request(for: "two") == nil)
        print("PASS: explicit delete, shared tap/swipe confirmation, double tap, cancel, reuse and stale callbacks")
    }
}
