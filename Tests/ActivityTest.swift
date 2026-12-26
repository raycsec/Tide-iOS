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
        precondition(old.phase == .complete && old.completed == nil && old.current == nil)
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
        try checkCurrentFile(now: now)
        print("PASS: Live Activity phases, retention, Photos fallback, large batch, payload and legacy decoding")
        print("PASS: current file vs. batch progress, unknown sizes, bounded thumbnail and display strings")
    }

    private static func checkCurrentFile(now: Date) throws {
        typealias Attributes = TransferAttributes
        typealias State = Attributes.ContentState
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let id = UUID()
        let filename = "海边散步 · 第三张照片"
        let attributes = Attributes(title: "海岸", batchID: UUID())
        func current(_ fraction: Double?, name: String = filename, bytes: Int64 = 375_000) -> Attributes.Current {
            .init(id: id, name: name, index: 3, media: .photo,
                  progress: fraction, received: bytes, stage: tr("正在下载"))
        }

        var counts = ActivityTotals()
        counts.include(.complete, received: 2_000_000, kind: .photo)
        counts.include(.complete, received: 1_000_000, kind: .video)
        counts.include(.running, progress: 0.375, received: 375_000, kind: .photo)
        var batch = counts.snapshot(at: now, minutes: 15)
        batch.current = current(0.375)
        precondition(batch.percent == 79 && batch.completed == 2 && batch.total == 3)
        precondition(batch.current?.percent == 37 && batch.current?.received == 375_000)
        precondition(batch.current?.media == .photo && batch.media == .mixed && batch.received == 3_375_000)

        precondition(batch.mediaSymbol == "photo" && batch.compact == "79%")
        let picture = Data(repeating: 0, count: State.thumbnailLimit)
        let card = batch.withThumbnail(picture, attributes: attributes)
        let wire = try encoder.encode(card)
        let restored = try decoder.decode(State.self, from: wire)
        let overhead = try encoder.encode(attributes).count
        precondition(restored == card && restored.picture == picture && wire.count + overhead <= State.budget)
        precondition(restored.current?.name == filename && restored.current?.id == id && restored.current?.index == 3)
        // Replacing a stale image with missing, malformed-size or JSON-expensive
        // bytes must never leave the last file on the new transfer.
        for invalid in [nil, Data(), Data(count: State.thumbnailLimit + 1)] {
            let replaced = card.withThumbnail(invalid, attributes: attributes)
            precondition(replaced.picture == nil && replaced.current == batch.current)
        }
        let expensive = Data(repeating: 0xff, count: State.thumbnailLimit)
        let bounded = card.withThumbnail(expensive, attributes: attributes)
        let cost = try encoder.encode(bounded).count + overhead
        precondition(cost <= State.budget && (bounded.picture == nil || bounded.picture == expensive))

        // Ancillary post metadata must yield to a real file thumbnail.
        var verbose = batch
        verbose.overview = .init(platform: "Tide", contents: String(repeating: "图", count: 600))
        let lean = verbose.withThumbnail(picture, attributes: attributes)
        precondition(lean.overview == nil && lean.current == batch.current && lean.picture == picture)

        let unknown = current(nil)
        precondition(unknown.percent == nil && unknown.byteLabel != nil)
        precondition(current(nil, bytes: -1).byteLabel == nil)
        var single = ActivityTotals()
        single.include(.running, received: 375_000)
        var stream = single.snapshot(at: now, minutes: nil)
        stream.current = unknown
        precondition(stream.compact == unknown.byteLabel)
        let hidden = "https://private.invalid/file?token=private"
        precondition(current(0.5, name: "海边散步 " + hidden).name == "海边散步")
        precondition(current(0.5, name: hidden).name == Attributes.Media.photo.label)
        let emoji = Attributes.short("海🌊", maxBytes: 6)
        precondition(emoji == "海" && !emoji.contains("�"))
        for fraction in [Double.nan, .infinity, -.infinity, -1, 0, 1, .greatestFiniteMagnitude] {
            let value = current(fraction)
            let encoded = try encoder.encode(value)
            let roundTrip = try decoder.decode(Attributes.Current.self, from: encoded)
            precondition(value == roundTrip && (value.percent.map { (0..<100).contains($0) } ?? true))
        }
        let messy = current(0.5, name: "月光\r\n影集\u{0} 🤿" + String(repeating: "\u{0300}", count: 8000))
        precondition(!messy.name.isEmpty && messy.name.utf8.count < 300)
        precondition(messy.name.rangeOfCharacter(from: .controlCharacters) == nil)
    }
}
