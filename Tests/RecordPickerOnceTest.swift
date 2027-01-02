@main enum RecordPickerOnceTest {
    // Exercise the same typed routing table as the real UIDocumentPicker
    // presenter. No UIKit call or actual provider grant is simulated here.
    static func main() {
        var calls: [String] = []
        var request = RecordPickerOnce<Int, (String) -> Void>()
        let file: (String) -> Void = { calls.append("file/" + $0) }
        let folder: (String) -> Void = { calls.append("folder/" + $0) }
        precondition(request.take(17) == nil)
        precondition(request.begin(17, completion: file))
        precondition(!request.begin(18, completion: folder))
        precondition(request.take(18) == nil)
        request.take(17)?("read")
        precondition(request.take(17) == nil) // late cancel after a selection
        precondition(request.begin(18, completion: file))
        request.clear() // superseded silent dismissal
        precondition(request.begin(19, completion: folder))
        precondition(request.take(18) == nil) // old URL cannot finish folder request
        request.take(19)?("list")
        precondition(request.take(19) == nil)
        precondition(request.begin(20, completion: folder))
        request.take(20)?("cancel")
        precondition(request.take(20) == nil)
        precondition(request.begin(21, completion: file))
        request.take(21)?("cancel")
        precondition(calls == ["file/read", "folder/list", "folder/cancel", "file/cancel"])
        print("PASS one-shot document + folder delivery, cancel, overlapping, stale and duplicate callbacks")
    }
}
