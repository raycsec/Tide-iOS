import Foundation

@main
enum DownloadResultsTest {
    static func main() {
        typealias Notice = DownloadResults.Notice
        let group = UUID(), a = UUID(), b = UUID(), c = UUID()
        var queue = DownloadResults()
        queue.begin(a, in: group)
        queue.begin(b, in: group)
        queue.begin(c, in: group)
        precondition(queue.finish(a, in: group, as: .saved) == nil)
        precondition(queue.finish(a, in: group, as: .saved) == nil)
        precondition(queue.finish(b, in: group, as: .albumFailed) == nil)
        let mixed = queue.finish(c, in: group, as: .failed)!
        precondition(queue.isEmpty && mixed.title == tr("部分完成"))
        precondition(mixed.body.contains(fmt("完成 %ld 项", 2)))
        precondition(mixed.body.contains(fmt("失败 %ld 项", 1)))
        precondition(mixed.body.contains(fmt("%ld 项未存入相册", 1)))
        precondition(queue.finish(c, in: group, as: .failed) == nil)
        precondition(Notice.recognizes(mixed.identifier))
        precondition(!Notice.recognizes("app.raysec.tide.share." + group.uuidString))
        precondition(!Notice.recognizes("app.raysec.tide.result.not-a-uuid"))
        precondition(!Notice.recognizes("x" + mixed.identifier))

        // A cancelled/paused final action is never a new alert. Retrying can
        // produce a fresh result; a second Photos export does not resend it.
        for action in [DownloadResults.Outcome.cancelled, .paused] {
            queue.begin(a, in: group)
            queue.begin(b, in: group)
            precondition(queue.finish(a, in: group, as: .saved) == nil)
            precondition(queue.finish(b, in: group, as: action) == nil && queue.isEmpty)
        }
        queue.begin(a, in: group)
        precondition(queue.finish(a, in: group, as: .albumFailed)?.body == tr("已下载，未存入相册"))
        precondition(queue.finish(a, in: group, as: .saved) == nil)

        // Rebuilding after a handoff includes prior siblings but never sends
        // historical results. Two simultaneous sessions finish independently.
        let other = UUID()
        queue.restore(a, in: group, as: .saved)
        precondition(queue.isEmpty)
        queue.begin(b, in: group)
        queue.begin(c, in: other)
        queue.restore(a, in: group, as: .saved)
        let failed = queue.finish(c, in: other, as: .failed)!
        precondition(failed.title == tr("下载失败") && failed.identifier != mixed.identifier)
        let recovered = queue.finish(b, in: group, as: .local)!
        precondition(recovered.body == fmt("%ld 项已下载 · %ld 项已存入相册", 2, 1))
        precondition(queue.isEmpty)

        // A rejoined member supersedes its earlier failed attempt.
        queue.begin(a, in: group)
        queue.begin(b, in: group)
        precondition(queue.finish(a, in: group, as: .failed) == nil)
        queue.begin(a, in: group)
        precondition(queue.finish(b, in: group, as: .albumFailed) == nil)
        precondition(queue.finish(b, in: group, as: .saved) == nil)
        let success = queue.finish(a, in: group, as: .saved)!
        precondition(success.title == tr("下载完成") && success.body == fmt("已存入相册 %ld 项", 2))
        precondition(queue.isEmpty)

        let large = (0..<10_000).map { _ in UUID() }
        for id in large { queue.begin(id, in: group) }
        for id in large.dropLast() { precondition(queue.finish(id, in: group, as: .local) == nil) }
        precondition(queue.finish(large.last!, in: group, as: .local)?.body == fmt("%ld 项已保存在下载中", large.count))
        precondition(queue.isEmpty)
        print("PASS: terminal-only results, mixed outcomes, duplicate callbacks, retry, restoration and 10000-item batch")
    }
}
