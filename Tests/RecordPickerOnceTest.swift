@main enum RecordPickerOnceTest {
    static func main() {
        var request = RecordPickerOnce<Int>()
        precondition(!request.consume(17))
        precondition(request.begin(17))
        precondition(!request.begin(18))
        precondition(!request.consume(18))
        precondition(request.consume(17))
        precondition(!request.consume(17))     // late cancel after selection
        precondition(request.begin(18))
        request.clear()                       // screen went away
        precondition(request.begin(19))
        precondition(!request.consume(18))     // stale provider URL
        precondition(request.consume(19))
        precondition(request.begin(20))
        precondition(request.consume(20))      // cancellation
        precondition(!request.consume(20))
        print("PASS chooser requests: one terminal event, retry, stale callback, teardown and cancellation")
    }
}
