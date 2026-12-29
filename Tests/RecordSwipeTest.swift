import Foundation

@main enum RecordSwipeTest {
    static func main() {
        var state = RecordSwipeState()
        state.settle("one", offset: -300, velocity: -1_200, leadingWidth: 56, actionsWidth: 126)
        precondition(state.mode == .actions && !state.confirm("one"))
        state.arm("one", now: 10)
        precondition(!state.confirm("one", now: 10.1))
        precondition(!state.confirm("two", now: 11))
        state.close("two")
        precondition(state.confirm("one", now: 11))
        precondition(!state.confirm("one", now: 12))
        state.arm("one", now: 12)
        state.settle("two", offset: 80, velocity: 60, leadingWidth: 56, actionsWidth: 126)
        precondition(state.mode(for: "two") == .leading && !state.confirm("one", now: 14))
        state.settle("two", offset: 20, velocity: 0, leadingWidth: 0, actionsWidth: 126)
        precondition(state.mode == .closed)
        print("PASS swipe, arm, cancel, fast double tap and stale record guards")
    }
}
