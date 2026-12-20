import Foundation

@main
enum ActivityTest {
    static func main() throws {
        typealias Phase = TransferAttributes.Phase
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func snapshot(_ values: [Phase], minutes: Int? = nil) -> TransferAttributes.ContentState {
            var counts = ActivityTotals()
            for item in values {
                counts.include(item, progress: 0.8, album: true, savedToPhotos: true)
            }
            return counts.snapshot(at: now, minutes: minutes)
        }

        let partial = snapshot([.complete, .failed, .complete])
        precondition(partial.phase == .partial && partial.completed == 2 && partial.compact == "2/3")
        precondition(partial.percent < 100 && partial.finishedAt == now && partial.ended)
        precondition(partial.removeAt == now.addingTimeInterval(900))
        let running = snapshot([.complete, .failed, .running])
        precondition(running.phase == .running && !running.ended && running.removeAt == nil)
        precondition(running.percent < 100 && running.finishedAt == nil)
        let done = snapshot([.complete, .complete])
        precondition(done.phase == .complete && done.percent == 100 && done.progress == 1 && done.completed == 2)
        precondition(done.phase.symbol == "checkmark" && partial.phase.symbol == "circle.lefthalf.filled")
        var media = ActivityTotals()
        media.include(.complete, kind: .photo)
        precondition(media.snapshot(at: now, minutes: 0).mediaSymbol == "photo")
        media.include(.complete, kind: .photo)
        precondition(media.snapshot(at: now, minutes: 0).mediaSymbol == "photo.stack")
        media.include(.running, received: 1000, kind: .video)
        let combined = media.snapshot(at: now, minutes: 0)
        precondition(combined.mediaSymbol == "rectangle.stack" && combined.received == 1000)
        var unknownLength = ActivityTotals()
        unknownLength.include(.running, received: 54321, kind: .live)
        let live = unknownLength.snapshot(at: now, minutes: nil)
        precondition(live.mediaSymbol == "livephoto" && live.compact != "0%")
        precondition(TransferAttributes.Media.video.symbol(count: 1) == "play.rectangle")
        for (input, expected) in [([Phase.paused], Phase.paused), ([.cancelled], .cancelled),
                                 ([.failed], .failed), ([.cancelled, .paused], .paused),
                                 ([.complete, .paused], .partial), ([.failed, .paused], .failed)] {
            let result = snapshot(input)
            precondition(result.phase == expected && result.phase.symbol != done.phase.symbol)
            precondition(result.ended && result.percent != 100)
            precondition((result.removeAt != nil) == expected.retain)
        }
        for choice in ActivityTiming.minutes {
            let finished = snapshot([.complete], minutes: choice)
            precondition(finished.removeAt == (choice == 0 ? nil : now.addingTimeInterval(Double(choice * 60))))
        }
        precondition(ActivityTiming.retention(241) == 15 && ActivityTiming.retention(-1) == 15)
        precondition(ActivityTiming.island > .seconds(2) && ActivityTiming.island <= .seconds(3))

        var local = ActivityTotals()
        local.include(.complete, album: true, savedToPhotos: false)
        let localResult = local.snapshot(at: now, minutes: 1)
        precondition(localResult.detail == tr("已下载，未存入相册"))
        var uncertain = ActivityTotals()
        uncertain.include(.running, progress: .nan, received: .max)
        uncertain.include(.running, progress: .infinity, received: .max)
        let unknown = uncertain.snapshot(at: now, minutes: 15)
        precondition(unknown.percent == 0 && unknown.progress.isFinite && !unknown.detail.isEmpty)
        let legacy = Data(#"{"progress":1,"detail":"done","total":1,"ended":true}"#.utf8)
        let old = try JSONDecoder().decode(TransferAttributes.ContentState.self, from: legacy)
        precondition(old.phase == .complete && old.completed == nil)
        let encoded = try JSONEncoder().encode(partial)
        let decoded = try JSONDecoder().decode(TransferAttributes.ContentState.self, from: encoded)
        precondition(decoded == partial)
        let long = String(repeating: "\u{0300}", count: 8000)
        let attr = TransferAttributes(title: TransferAttributes.short("x" + long), batchID: UUID())
        let data = try JSONEncoder().encode(attr)
        precondition(data.count + encoded.count < 4096)
        var many = ActivityTotals()
        for _ in 0..<10000 { many.include(.complete) }
        many.include(.running, progress: 0.99)
        let last = many.snapshot(at: now, minutes: 60)
        precondition(last.total == 10001 && last.completed == 10000 && last.phase == .running && last.percent < 100)
        print("PASS: Live Activity phases, retention, Photos fallback, large batch, payload and legacy decoding")
    }
}
