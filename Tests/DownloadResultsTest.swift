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
        precondition(Notice.batchID(for: mixed.identifier) == group)
        precondition(Notice.batchID(for: "app.raysec.tide.share." + group.uuidString) == nil)
        precondition(Notice.batchID(for: "app.raysec.tide.result.not-a-uuid") == nil)
        precondition(Notice.batchID(for: "x" + mixed.identifier) == nil)
        precondition(Notice.batchID(for: mixed.identifier + "x") == nil)

        // Stopping is silent unless an earlier error is waiting to be reported.
        for action in [DownloadResults.Outcome.cancelled, .paused] {
            queue.begin(a, in: group)
            precondition(queue.finish(a, in: group, as: action) == nil && queue.isEmpty)
            queue.begin(a, in: group)
            queue.begin(b, in: group)
            precondition(queue.finish(a, in: group, as: .saved) == nil)
            precondition(queue.finish(b, in: group, as: action) == nil && queue.isEmpty)
            for error in [DownloadResults.Outcome.failed, .albumFailed] {
                queue.begin(a, in: group)
                queue.begin(b, in: group)
                precondition(queue.finish(a, in: group, as: error) == nil)
                let notice = queue.finish(b, in: group, as: action)!
                let detail = error == .failed ? fmt("失败 %ld 项", 1) : fmt("%ld 项未存入相册", 1)
                precondition(notice.body.contains(detail) && queue.isEmpty)
                precondition(queue.finish(b, in: group, as: action) == nil)
            }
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

        // A user can clear a completed row, reload, then finish a sibling.
        queue.begin(a, in: group)
        queue.begin(b, in: group)
        precondition(queue.finish(a, in: group, as: .saved) == nil)
        var reloaded = DownloadResults()
        reloaded.begin(b, in: group)
        reloaded.retainRemoved(from: queue) { $0 == b }
        precondition(reloaded.finish(b, in: group, as: .saved)?.body == fmt("已存入相册 %ld 项", 2))
        precondition(reloaded.isEmpty)

        // A failed row retried into another live batch must not poison the
        // original result. The same applies to a pause followed by resume.
        for action in [DownloadResults.Outcome.failed, .paused] {
            queue = DownloadResults()
            queue.begin(a, in: group)
            queue.begin(b, in: group)
            precondition(queue.finish(a, in: group, as: action) == nil)
            queue.begin(a, in: other, replacing: group)
            precondition(queue.finish(b, in: group, as: .saved)?.body == tr("已存入相册"))
            precondition(queue.finish(a, in: other, as: .local)?.body == tr("已保存在下载中"))
            precondition(queue.isEmpty)
        }

        // Share work can keep an Island visible while a completed main-app
        // result is still being scheduled. A new synchronous error needs its
        // own identifier, both immediately and after disk reconstruction.
        let firstBatch = queue.prepare(a, activity: group)
        let shareBatch = queue.prepare(b, activity: other)
        let firstNotice = queue.finish(a, in: firstBatch, as: .saved)!
        let secondBatch = queue.prepare(c, activity: group)
        precondition(secondBatch != firstBatch && firstBatch != shareBatch)
        var cold = DownloadResults()
        cold.begin(c, in: secondBatch, activity: group)
        cold.begin(b, in: shareBatch, activity: other)
        cold.restore(a, in: firstBatch, as: .saved)
        let error = queue.finish(c, in: secondBatch, as: .failed)!
        precondition(error.identifier != firstNotice.identifier && error.title == tr("下载失败"))
        precondition(queue.finish(b, in: shareBatch, as: .local) != nil && queue.isEmpty)
        let d = UUID()
        precondition(cold.prepare(d, activity: group) == secondBatch)
        precondition(cold.finish(d, in: secondBatch, as: .failed) == nil)
        let coldError = cold.finish(c, in: secondBatch, as: .failed)!
        precondition(coldError.identifier == error.identifier && coldError.title == tr("下载失败"))
        precondition(coldError.body == fmt("失败 %ld 项", 2))
        precondition(cold.finish(b, in: shareBatch, as: .local) != nil && cold.isEmpty)

        // Old versions persisted only the Activity ID. It can be rejoined
        // until it settles, including a silent cancellation, then it rotates.
        queue.begin(a, in: group, activity: group)
        precondition(queue.prepare(b, activity: group) == group)
        precondition(queue.finish(a, in: group, as: .local) == nil)
        precondition(queue.finish(b, in: group, as: .cancelled) == nil && queue.isEmpty)
        let nextBatch = queue.prepare(c, activity: group)
        precondition(nextBatch != group && queue.finish(c, in: nextBatch, as: .saved) != nil)
        precondition(queue.isEmpty)

        let large = (0..<10_000).map { _ in UUID() }
        for id in large { queue.begin(id, in: group) }
        for id in large.dropLast() { precondition(queue.finish(id, in: group, as: .local) == nil) }
        precondition(queue.finish(large.last!, in: group, as: .local)?.body == fmt("%ld 项已保存在下载中", large.count))
        precondition(queue.isEmpty)
        print("PASS: terminal-only results, mixed outcomes, duplicate callbacks, retry, restoration and 10000-item batch")
        print("PASS: fresh result IDs for reused Islands, overlapping share sessions and legacy restoration")
    }
}
